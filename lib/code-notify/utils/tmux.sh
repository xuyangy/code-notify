#!/bin/bash

# tmux click-to-focus support for Code-Notify (macOS).
#
# When a notification originates from a process running inside a tmux pane
# (Claude Code, Codex, Gemini CLI hooks inherit TMUX/TMUX_PANE), these
# helpers build a shell command that jumps back to that exact pane when the
# user clicks the notification.
#
# The generated command runs from the notifier app's context (/bin/sh -c,
# minimal PATH, no attached tmux client), so it embeds the absolute tmux
# path, the server socket, and performs an explicit client lookup.

# shellcheck source=lib/code-notify/utils/lock.sh
source "${BASH_SOURCE[0]%/*}/lock.sh"

# Quote a value for safe single-quoted embedding in a shell command,
# escaping embedded single quotes: a'b -> 'a'\''b'
tmux_focus_shell_quote() {
    local value="$1"
    printf "'%s'" "${value//\'/\'\\\'\'}"
}

# Escape a string for embedding inside a tmux double-quoted command argument
# and return it wrapped in those double quotes. When a hook fires, tmux
# re-parses the stored command and, inside "...", processes \, " and $ itself —
# so shell-quoting the inner values (which only protects the innermost
# /bin/sh) is not enough: a ", \ or $ in an embedded path would break tmux's
# parse before /bin/sh ever sees the safely-quoted value. Escape backslashes
# first so the escapes we add are not re-escaped. run-shell additionally
# format-expands its argument when it executes, so # must be doubled too —
# otherwise a #{...} or #( in an embedded path is rewritten by format
# expansion before /bin/sh sees it.
tmux_focus_cmd_quote() {
    local value="$1"
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    value="${value//\$/\\\$}"
    value="${value//\#/##}"
    printf '"%s"' "$value"
}

# Whether the current process is running inside a usable tmux pane.
tmux_focus_available() {
    [[ -n "${TMUX:-}" ]] && [[ -n "${TMUX_PANE:-}" ]] && command -v tmux &> /dev/null
}

# Print "session_id window_id pane_id" for the current pane.
# Uses stable tmux IDs ($N @N %N) that survive window renumbering.
tmux_focus_capture_target() {
    if ! tmux_focus_available; then
        return 1
    fi
    tmux display-message -p -t "$TMUX_PANE" '#{session_id} #{window_id} #{pane_id}' 2>/dev/null
}

# Build the command a notifier should run on click to focus the originating
# tmux session/window/pane. Takes an optional macOS bundle ID to activate.
# Prints nothing and returns 1 when not running inside tmux.
tmux_focus_build_command() {
    local bundle_id="${1:-}"
    local target session_id window_id pane_id tmux_bin socket_path

    target=$(tmux_focus_capture_target) || return 1
    read -r session_id window_id pane_id <<< "$target"

    # Only stable tmux IDs get embedded in the command; reject anything else.
    # Patterns live in variables so the \$ escape survives both bash and zsh.
    local session_re='^\$[0-9]+$' window_re='^@[0-9]+$' pane_re='^%[0-9]+$'
    if [[ ! "$session_id" =~ $session_re ]] ||
        [[ ! "$window_id" =~ $window_re ]] ||
        [[ ! "$pane_id" =~ $pane_re ]]; then
        return 1
    fi

    tmux_bin=$(command -v tmux)
    socket_path="${TMUX%%,*}"
    if [[ -z "$tmux_bin" ]] || [[ -z "$socket_path" ]]; then
        return 1
    fi

    local q_tmux q_socket q_session q_window q_pane q_bundle
    q_tmux=$(tmux_focus_shell_quote "$tmux_bin")
    q_socket=$(tmux_focus_shell_quote "$socket_path")
    q_session=$(tmux_focus_shell_quote "$session_id")
    q_window=$(tmux_focus_shell_quote "$window_id")
    q_pane=$(tmux_focus_shell_quote "$pane_id")

    # t() wraps tmux with the captured socket. The client lookup prefers the
    # most recently active client attached to the target session, then falls
    # back to the most recently active client overall and switches it over.
    # Append system dirs so head/sort/cut/open resolve even under the
    # notifier app's minimal PATH; appending keeps any existing PATH first.
    local cmd
    cmd="PATH=\"\${PATH:-}:/usr/bin:/bin\"; export PATH; "
    cmd+="t() { $q_tmux -S $q_socket \"\$@\" 2>/dev/null; }; "
    cmd+="t select-window -t $q_window; "
    cmd+="t select-pane -t $q_pane; "
    cmd+="c=\$(t list-clients -t $q_session -F \"#{client_activity} #{client_name}\" | sort -rn | head -n 1 | cut -d \" \" -f 2-); "
    cmd+="if [ -z \"\$c\" ]; then c=\$(t list-clients -F \"#{client_activity} #{client_name}\" | sort -rn | head -n 1 | cut -d \" \" -f 2-); fi; "
    cmd+="if [ -n \"\$c\" ]; then t switch-client -c \"\$c\" -t $q_session; fi"

    if [[ -n "$bundle_id" ]]; then
        q_bundle=$(tmux_focus_shell_quote "$bundle_id")
        cmd+="; open -b $q_bundle"
    fi

    printf '%s' "$cmd"
}

# --- tmux window badging ---------------------------------------------------
#
# When a notification fires, the originating tmux window's name gets the event
# icon prepended ("🟢 zsh"), so pending work is visible in the status line
# from anywhere in the session. Badge state lives in tmux window options
# (@code_notify_orig_name, @code_notify_autorename, @code_notify_badged_name,
# @code_notify_clear_mode) so it survives across hook processes and clears from
# any of them. How a badge clears depends on its saved clear mode ("glance" or
# "engage" — see tmux_badge_set); the glance paths are:
#   - visiting the window: a server hook (session-window-changed /
#     client-session-changed, installed lazily when the first badge is set)
#     sweeps the moment the window becomes active — whether the user switched
#     manually, clicked the notification, or used terminal-notifier -focusLast
#     (all run select-window / switch-client, which fire the hook)
#   - the next notification also sweeps, so badges converge even on a tmux
#     server that predates the hook install
#   - clicking the notification additionally rides the notifier's own click
#     handler (macOS -execute); Linux notify-send has no click hook
#
# The hook is retired the moment the last badge clears, so idle window
# switching (no badge pending — the common case) spawns nothing; the next badge
# re-arms it. Cost is therefore paid only while a badge is actually outstanding.
#
# rename-window implicitly turns off automatic-rename for the window, so the
# original setting is saved alongside the name and restored on clear.
#
# A third clear mode, "running", marks a window whose agent is still working
# (set on UserPromptSubmit, replaced by the event badge when the agent stops).
# Unlike event badges it is applied even to the visible window — the user just
# submitted a prompt there and wants the marker in place before switching away
# — and it never clears on glance: only the terminating event, the next
# prompt-submit, or staleness (older than TMUX_RUNNING_TTL, the safety net for
# runs that end without any hook, e.g. an Escape-interrupt) clears it. The
# start epoch lives in @code_notify_running. See the running-indicator section
# below for the opt-in spinner variant, which animates in the status line
# without renaming at all.
#
# A manual rename while badged always wins: badge-set adopts the new name as
# the original, and clear keeps it (leaving automatic-rename off, as a manual
# rename implies) instead of restoring the stale saved name. Rename detection
# compares against the exact badged name saved at badge time
# (@code_notify_badged_name) — a suffix match alone would mistake a rename
# like "zsh" -> "api zsh" for a badged form of "zsh". Badges written by older
# versions lack the option, so a "<something> <original>" suffix match remains
# as the fallback for them only.
#
# The adopted name is stripped of our own icon prefix first: tmux's rename
# prompt prefills the live (badged) name, so an edit usually carries the icon
# along ("🟢 zsh" -> "🟢 zsh work"). Adopting that verbatim would bake the icon
# into the original and stack a second one on the next badge
# ("🟢 🟢 zsh work"). Clear strips it for the same reason — a kept manual
# rename must not leave a badge icon behind for the next badge to build on.
#
# Stripping happens only where @code_notify_badged_name proves we wrote that
# exact prefix onto this window; a name we have no such record for is the
# user's, icon or not, and is adopted verbatim. The one accepted false
# positive is a user who types our current icon into their own rename while
# the badge is live — indistinguishable from the prefill, and it costs a
# leading emoji on the next clear. The reverse mistake is worse: a badge icon
# baked into the saved original stacks on every later badge.

TMUX_BADGE_DISABLED_FILE="$HOME/.claude/notifications/tmux-badge-disabled"
TMUX_BADGE_VISIBLE_ENABLED_FILE="$HOME/.claude/notifications/tmux-badge-visible-enabled"

# Absolute path to this library, so the tmux focus hook can re-invoke it as a
# script (bash <this> badge-sweep). Resolved at source time.
TMUX_BADGE_LIB_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)/$(basename "${BASH_SOURCE[0]}")"

# Fixed array index for our server hooks: reusing one index means re-setting on
# every badge overwrites in place (no stacking) while leaving the user's own
# hooks at other indices untouched. Overridable only for tests.
TMUX_BADGE_HOOK_INDEX="${CODE_NOTIFY_TMUX_HOOK_INDEX:-8471}"

tmux_badge_enabled() {
    [[ "${CODE_NOTIFY_TMUX_BADGE:-}" != "false" ]] && [[ ! -f "$TMUX_BADGE_DISABLED_FILE" ]]
}

# Whether event badges should land even on the window the user is currently
# looking at (`cn badge-visible on`). Off by default: waiting-type events skip
# the visible window so an idle reminder can't wipe or restack a badge the
# user has not engaged away yet. The env var (when set) wins over the flag
# file, so a single session can force the behavior on or off without touching
# persistent state.
tmux_badge_visible_enabled() {
    if [[ -n "${CODE_NOTIFY_TMUX_BADGE_VISIBLE:-}" ]]; then
        [[ "$CODE_NOTIFY_TMUX_BADGE_VISIBLE" == "true" ]]
        return
    fi
    [[ -f "$TMUX_BADGE_VISIBLE_ENABLED_FILE" ]]
}

# Install the server hook that clears a window's badge the instant it becomes
# active, so a manually switched-to (or focus-jumped) window sheds its badge
# without waiting for the next notification. Idempotent: the fixed index makes
# a repeat set overwrite rather than stack. session-window-changed covers
# switching windows within a session; client-session-changed covers switching
# between attached sessions; client-attached covers reattaching to a session
# whose active window was badged while detached (badge-set only skips the
# active window of an *attached* session). run-shell -b keeps tmux responsive.
#
# The hook embeds an absolute lib path that can outlive the install (uninstall
# while a badge is pending), and a dangling hook would then error on every
# window switch forever — the sweep that retires it can no longer run. So the
# hook guards itself: if the lib is gone, it unsets both hooks and exits
# silently. The tmux binary and socket are embedded for that self-retire
# because run-shell's environment guarantees neither PATH nor $TMUX. The whole
# run-shell argument is tmux-quoted (tmux_focus_cmd_quote) on top of the inner
# shell-quoting, so an embedded path containing ", \ or $ survives tmux's
# re-parse of the hook when it fires.
tmux_badge_install_focus_hook() {
    [[ -n "$TMUX_BADGE_LIB_PATH" ]] && [[ -f "$TMUX_BADGE_LIB_PATH" ]] || return 0
    local tmux_bin socket_path q_lib q_tmux q_socket idx retire inner hook_cmd
    tmux_bin=$(command -v tmux) || return 0
    socket_path="${TMUX%%,*}"
    [[ -n "$socket_path" ]] || return 0
    q_lib=$(tmux_focus_shell_quote "$TMUX_BADGE_LIB_PATH")
    q_tmux=$(tmux_focus_shell_quote "$tmux_bin")
    q_socket=$(tmux_focus_shell_quote "$socket_path")
    idx="$TMUX_BADGE_HOOK_INDEX"
    retire="$q_tmux -S $q_socket set-hook -gu 'session-window-changed[$idx]'; "
    retire+="$q_tmux -S $q_socket set-hook -gu 'client-session-changed[$idx]'; "
    retire+="$q_tmux -S $q_socket set-hook -gu 'client-attached[$idx]'"
    inner="if [ -f $q_lib ]; then bash $q_lib badge-sweep; else $retire; fi"
    hook_cmd="run-shell -b $(tmux_focus_cmd_quote "$inner")"
    tmux set-hook -g "session-window-changed[$idx]" "$hook_cmd" 2>/dev/null
    tmux set-hook -g "client-session-changed[$idx]" "$hook_cmd" 2>/dev/null
    tmux set-hook -g "client-attached[$idx]" "$hook_cmd" 2>/dev/null
}

# Retire the focus hook. Called when the last badge clears, so idle window
# switching (the common case — no badge pending) costs nothing until the next
# badge re-arms it.
tmux_badge_uninstall_focus_hook() {
    tmux set-hook -gu "session-window-changed[$TMUX_BADGE_HOOK_INDEX]" 2>/dev/null
    tmux set-hook -gu "client-session-changed[$TMUX_BADGE_HOOK_INDEX]" 2>/dev/null
    tmux set-hook -gu "client-attached[$TMUX_BADGE_HOOK_INDEX]" 2>/dev/null
}

# Whether a live window name is a badged form of the saved original: exactly
# the name written at badge time, or — for badges from versions predating
# @code_notify_badged_name — anything ending in " <original>".
tmux_badge_name_is_badged() {
    local name="$1" orig_name="$2" badged_name="$3"
    if [[ -n "$badged_name" ]]; then
        [[ "$name" == "$badged_name" ]]
    else
        [[ "$name" == *" $orig_name" ]]
    fi
}

# Drop leading "<icon> " runs from a name the user renamed by hand. Callers
# must pass only icons this window is *known to have carried*, i.e. the one
# saved in @code_notify_badged_name — proof that this exact prefix was written
# onto this exact window by us, and that a rename prompt opened since would
# have prefilled it. A leading emoji with no such proof is the user's own name
# and must never be passed here. Repeats of the proven prefix are stripped so
# an already-stacked name heals instead of growing.
tmux_badge_strip_icons() {
    local name="$1"
    shift
    local icon
    local -a prefixes=()
    for icon in "$@"; do
        [[ -n "$icon" ]] && prefixes+=("$icon ")
    done
    if [[ "${#prefixes[@]}" -gt 0 ]]; then
        local stripped=1 prefix rest
        while [[ "$stripped" == 1 ]]; do
            stripped=0
            for prefix in "${prefixes[@]}"; do
                [[ "$name" == "$prefix"* ]] || continue
                rest="${name#"$prefix"}"
                # Never strip down to nothing: a window named just "🟢" is the
                # user's name, not a bare badge.
                [[ -n "$rest" ]] || continue
                name="$rest"
                stripped=1
            done
        done
    fi
    printf '%s' "$name"
}

# Prepend an icon to the originating window's name. Idempotent: a repeat
# notification swaps the icon instead of stacking a second one. Windows the
# user is currently looking at (active window of an attached session) are
# skipped — the badge would be noise there.
#
# The optional second argument records how this badge clears (stored in
# @code_notify_clear_mode so the sweep, which runs agent-blind, can honour it):
#   - "glance" (default): cleared by the sweep/focus hook the moment the user
#     visits the window
#   - "engage": only an owning-agent work signal clears it (prompt-submit for
#     Claude/Codex, first PreToolUse for Antigravity); the sweep skips it and no
#     focus hook is armed, so it survives glances — even glances triggered by
#     another agent's badge activity on the same server
#   - "running": the agent-is-working marker (see tmux_running_start). Set
#     even on the visible window — the user just submitted a prompt there and
#     the marker should be in place before they switch away. Cleared by the
#     terminating event (tmux_running_stop), the next prompt-submit, or the
#     sweep once stale; never by a mere glance.
# tmux_badge_apply is the badge state machine on an already-resolved window;
# tmux_badge_set below wraps it with target capture and the visibility gate
# for callers that haven't queried the window yet.
tmux_badge_apply() {
    local window_id="$1" autorename="$2" name="$3" icon="$4" clear_mode="$5"
    local orig_name badged_name current_mode
    orig_name=$(tmux show-options -wqv -t "$window_id" @code_notify_orig_name 2>/dev/null)
    badged_name=$(tmux show-options -wqv -t "$window_id" @code_notify_badged_name 2>/dev/null)
    if [[ -n "$orig_name" ]] && [[ "$name" == "$icon $orig_name" ]] &&
        [[ "$badged_name" == "$name" ]]; then
        current_mode=$(tmux show-options -wqv -t "$window_id" @code_notify_clear_mode 2>/dev/null)
        if [[ "$current_mode" == "$clear_mode" ]]; then
            # A burst of identical subagent events already has exactly the
            # requested state. The first writer completed tracking/hook setup
            # before releasing this same lock, so later writers need no tmux
            # mutations at all.
            return 0
        fi
    fi
    if [[ -z "$orig_name" ]]; then
        # No badge state: nothing on this window is known to be ours, so the
        # name is taken verbatim even when it opens with an icon we also use.
        # A window the user named "🟢 deploy" keeps that name — restoring
        # "deploy" on the next clear would silently eat a character they
        # typed. The cost is that a stack left by a pre-fix version keeps its
        # extra icon (it stays at that width rather than growing, since the
        # badged-name comparison recognises the result from here on).
        orig_name="$name"
        tmux set-option -w -t "$window_id" @code_notify_orig_name "$orig_name" 2>/dev/null || return 1
        tmux set-option -w -t "$window_id" @code_notify_autorename "${autorename:-off}" 2>/dev/null
    elif [[ "$name" != "$orig_name" ]] &&
        ! tmux_badge_name_is_badged "$name" "$orig_name" "$badged_name"; then
        # Badged, but the current name is neither the saved original nor the
        # badged form of it: the user renamed the window while it was badged.
        # Their name becomes the new original — minus the icon prefix this
        # window is known to have been carrying, which the rename prompt
        # prefilled into their edit — and automatic-rename is pinned off,
        # since restoring the pre-badge "on" would rename right past their
        # choice. Only the badged icon is stripped: it is the one we
        # demonstrably wrote here, unlike the icon merely being applied now.
        orig_name=$(tmux_badge_strip_icons "$name" "${badged_name%% *}")
        tmux set-option -w -t "$window_id" @code_notify_orig_name "$orig_name" 2>/dev/null || return 1
        tmux set-option -w -t "$window_id" @code_notify_autorename off 2>/dev/null
    fi
    tmux_badge_trace "$window_id" apply-before "icon=$icon mode=$clear_mode"
    tmux rename-window -t "$window_id" "$icon $orig_name" 2>/dev/null || return 1
    tmux set-option -w -t "$window_id" @code_notify_badged_name "$icon $orig_name" 2>/dev/null
    tmux set-option -w -t "$window_id" @code_notify_clear_mode "$clear_mode" 2>/dev/null
    tmux_badge_trace "$window_id" apply-after
    tmux_agent_exit_track "$window_id"
    # A glance badge now exists, so arm the focus hook that clears it on the
    # next visit. Cheap and idempotent, so setting it per badge is fine. Engage
    # and running badges don't arm it — engage clears on prompt-submit, running
    # on the terminating event, and the sweep skips both anyway.
    # CODE_NOTIFY_TMUX_FOCUS_HOOK=false suppresses arming entirely.
    if [[ "$clear_mode" == "glance" ]] && [[ "${CODE_NOTIFY_TMUX_FOCUS_HOOK:-}" != "false" ]]; then
        tmux_badge_install_focus_hook
    fi
    return 0
}

# Resolve the caller's target once before locking. The original target is kept
# for the state capture under the lock: a pane target retains tmux's session
# context for linked windows, while the resolved window id provides a stable
# per-window lock key.
tmux_badge_resolve_target() {
    local target="${1:-}"
    if [[ -z "$target" ]]; then
        tmux_focus_available || return 1
        target="$TMUX_PANE"
    else
        { [[ -n "${TMUX:-}" ]] && command -v tmux &> /dev/null; } || return 1
    fi
    local window_id
    window_id=$(tmux display-message -p -t "$target" '#{window_id}' 2>/dev/null) || return 1
    [[ "$window_id" =~ ^@[0-9]+$ ]] || return 1
    TMUX_BADGE_TARGET="$target"
    TMUX_BADGE_WINDOW_ID="$window_id"
    return 0
}

# Badge a resolved target while the caller holds its transition lock. Keeping
# the decorated-name capture inside the lock prevents a concurrent clear from
# turning a stale "💬 name" capture into the next saved original.
tmux_badge_set_locked() {
    local icon="$1"
    local clear_mode="${2:-glance}"
    local target="$3"
    local visible_action="${4:-skip}"
    local expected_window_id="${5:-}"

    # window_name goes last so embedded "|" cannot shift the other fields.
    local info window_id autorename visible name
    info=$(tmux display-message -p -t "$target" \
        '#{window_id}|#{automatic-rename}|#{&&:#{window_active},#{session_attached}}|#{window_name}' 2>/dev/null) || return 1
    IFS='|' read -r window_id autorename visible name <<< "$info"

    local window_re='^@[0-9]+$'
    [[ "$window_id" =~ $window_re ]] || return 1
    if [[ -n "$expected_window_id" ]] && [[ "$window_id" != "$expected_window_id" ]]; then
        return 1
    fi
    # Running markers land even on the visible window (the user just submitted
    # a prompt there). What an event badge does there depends on
    # visible_action ($4):
    #   - "skip" (default): don't touch the window. Waiting-type events (idle
    #     prompt, permission, mid-run subagent/task events) would be noise
    #     where the user is already looking, and must leave any existing badge
    #     alone — an idle reminder firing while the user reads the output must
    #     not wipe or restack a "done" badge they have not engaged away yet.
    #   - "apply": badge it like any hidden window. Terminal events (stop,
    #     error) use this so completion is glanceable even on the focused
    #     window, and the apply inherently replaces a stale waiting badge
    #     whose turn the user just watched end (an approval answered inline
    #     leaves one — no new prompt, so no engage-clear).
    if [[ "$visible" == "1" ]] && [[ "$clear_mode" != "running" ]] &&
        [[ "$visible_action" != "apply" ]]; then
        return 0
    fi

    tmux_badge_apply "$window_id" "$autorename" "$name" "$icon" "$clear_mode"
}

# Resolve a target and badge it. The optional third argument targets a
# specific window (or pane) instead of the caller's own pane, for callers
# that iterate windows without running in them (e.g. the spinner-off fallback
# re-badging every running window). Badge mutations share the running-state
# transition lock so concurrent Claude team hooks cannot interleave a clear
# and apply or turn a decorated name into the next saved original.
tmux_badge_set() {
    local icon="$1"
    local clear_mode="${2:-glance}"
    local target="${3:-}"
    local visible_action="${4:-skip}"
    [[ -n "$icon" ]] || return 1
    tmux_badge_enabled || return 1
    tmux_badge_resolve_target "$target" || return 1
    target="$TMUX_BADGE_TARGET"
    local window_id="$TMUX_BADGE_WINDOW_ID" transition_lock transition_token status
    tmux_running_transition_lock_acquire "$window_id" || return 1
    transition_lock="$TMUX_RUNNING_TRANSITION_LOCKDIR"
    transition_token="$TMUX_RUNNING_TRANSITION_LOCKTOKEN"
    if tmux_badge_set_locked "$icon" "$clear_mode" "$target" "$visible_action" "$window_id"; then
        status=0
    else
        status=$?
    fi
    tmux_running_transition_lock_release "$transition_lock" "$transition_token"
    return "$status"
}

# Apply a terminal badge only while the originating window is still stopped.
# tmux_running_stop releases the transition lock before the notifier performs
# delivery, so a queued successor can begin in that gap even when Stop won the
# earlier race and consumed no hint. Re-taking the same per-window lock makes
# the final check and badge application atomic with prompt submission: either
# completion lands first and the prompt replaces it, or the fresh running
# marker lands first and completion leaves it alone. With "unclaimed" as the
# fifth argument, a window with a badge or a parked pause is left alone as
# well: badging it would hand its agent-exit tracking to the caller, whose exit
# would then clear a pause that belongs to another pane.
tmux_badge_set_unless_running() {
    local icon="$1"
    local clear_mode="${2:-glance}"
    local target="${3:-}"
    local visible_action="${4:-skip}"
    local only="${5:-}"
    [[ -n "$icon" ]] || return 1
    tmux_badge_enabled || return 1
    tmux_badge_resolve_target "$target" || return 1
    target="$TMUX_BADGE_TARGET"
    local window_id="$TMUX_BADGE_WINDOW_ID" transition_lock transition_token since now status
    tmux_running_transition_lock_acquire "$window_id" || return 1
    transition_lock="$TMUX_RUNNING_TRANSITION_LOCKDIR"
    transition_token="$TMUX_RUNNING_TRANSITION_LOCKTOKEN"
    since=$(tmux show-options -wqv -t "$window_id" @code_notify_running 2>/dev/null)
    now=$(date +%s)
    if [[ "$since" =~ ^[0-9]+$ ]] && (( now - since < TMUX_RUNNING_TTL )); then
        tmux_running_transition_lock_release "$transition_lock" "$transition_token"
        return 0
    fi
    if [[ "$only" == "unclaimed" ]] && [[ "$(tmux display-message -p -t "$window_id" \
        '#{@code_notify_resume_pending}|#{@code_notify_orig_name}' 2>/dev/null)" != "|" ]]; then
        tmux_running_transition_lock_release "$transition_lock" "$transition_token"
        return 0
    fi
    if tmux_badge_set_locked "$icon" "$clear_mode" "$target" "$visible_action" "$window_id"; then
        status=0
    else
        status=$?
    fi
    tmux_running_transition_lock_release "$transition_lock" "$transition_token"
    return "$status"
}

# Restore a badged window: original name back, automatic-rename re-enabled if
# it was on, badge options removed. No-op when the window carries no badge.
# If the user renamed the window while badged, their name wins: keep it (and
# leave automatic-rename off, as a manual rename implies) and only drop the
# badge state.
# Clear badge state while the caller holds the window transition lock.
tmux_badge_clear_locked() {
    local window_id="$1"
    local preserve_monitor="${2:-}"
    local orig_name autorename badged_name current
    orig_name=$(tmux show-options -wqv -t "$window_id" @code_notify_orig_name 2>/dev/null)
    [[ -n "$orig_name" ]] || return 0
    autorename=$(tmux show-options -wqv -t "$window_id" @code_notify_autorename 2>/dev/null)
    badged_name=$(tmux show-options -wqv -t "$window_id" @code_notify_badged_name 2>/dev/null)
    current=$(tmux display-message -p -t "$window_id" '#{window_name}' 2>/dev/null)
    tmux_badge_trace "$window_id" clear-before
    # Restore when the window still looks badged (the exact name written at
    # badge time) or already carries the original name; an empty result means
    # the name query failed, where restoring is the safer default.
    if [[ -z "$current" ]] || [[ "$current" == "$orig_name" ]] ||
        tmux_badge_name_is_badged "$current" "$orig_name" "$badged_name"; then
        tmux rename-window -t "$window_id" "$orig_name" 2>/dev/null
        if [[ "$autorename" == "on" ]]; then
            tmux set-option -w -t "$window_id" automatic-rename on 2>/dev/null
        fi
    else
        # A manual rename the user keeps — but the rename prompt prefills the
        # badged name, so it usually still carries our icon. Leaving it there
        # would make the icon part of their name forever, with the next badge
        # stacking a second one on top.
        local kept
        kept=$(tmux_badge_strip_icons "$current" "${badged_name%% *}")
        if [[ "$kept" != "$current" ]]; then
            tmux rename-window -t "$window_id" "$kept" 2>/dev/null
        fi
    fi
    tmux set-option -wu -t "$window_id" @code_notify_orig_name 2>/dev/null
    tmux set-option -wu -t "$window_id" @code_notify_autorename 2>/dev/null
    tmux set-option -wu -t "$window_id" @code_notify_badged_name 2>/dev/null
    tmux set-option -wu -t "$window_id" @code_notify_clear_mode 2>/dev/null
    tmux_badge_trace "$window_id" clear-after
    # Some state transitions clear the rendering while deliberately keeping a
    # non-rendering watch alive. In that case the existing PID (when one was
    # resolved by the hook process) still belongs to the watch and must not be
    # discarded with the badge metadata.
    if [[ "$preserve_monitor" != "preserve-monitor" ]]; then
        tmux_agent_exit_untrack "$window_id"
    fi
    # A cleared badge means the user acknowledged this window (glance-clear
    # visit, notification click, or the cleanup paths), so a pending
    # post-completion idle nudge is moot.
    tmux set-option -wu -t "$window_id" @code_notify_idle_watch 2>/dev/null
}

tmux_badge_clear() {
    local window_id="$1"
    [[ "$window_id" =~ ^@[0-9]+$ ]] || return 0
    local transition_lock transition_token
    tmux_running_transition_lock_acquire "$window_id" || return 0
    transition_lock="$TMUX_RUNNING_TRANSITION_LOCKDIR"
    transition_token="$TMUX_RUNNING_TRANSITION_LOCKTOKEN"
    # A direct clear is an acknowledgement even if another hook already
    # removed the visible badge; always cancel its pending idle nudge.
    tmux set-option -wu -t "$window_id" @code_notify_idle_watch 2>/dev/null
    tmux_badge_clear_locked "$window_id"
    tmux_running_transition_lock_release "$transition_lock" "$transition_token"
}

# Clear badges the user has implicitly acknowledged: any badged window that is
# now the active window of an attached session was visited without clicking
# the notification. Runs on every notification, so stale badges converge even
# though no daemon watches window focus. Intentionally not gated on
# tmux_badge_enabled — badges left over from before the feature was disabled
# should still be cleaned up.
#
# Engage-clear badges (@code_notify_clear_mode=engage) are skipped entirely:
# they clear on the owning agent's next work signal, and sweeping them here would
# reintroduce glance-clearing through another agent's badge activity. They are
# also not counted toward keeping the focus hook alive — the hook only serves
# glance badges. Badges with no saved mode (written by older versions) are
# treated as glance so they still converge.
tmux_badge_sweep() {
    # Only needs to be inside a tmux server with a tmux binary; unlike badge-set
    # it never touches the current pane, so it must not require TMUX_PANE (the
    # focus hook's run-shell context may not set it).
    { [[ -n "${TMUX:-}" ]] && command -v tmux &> /dev/null; } || return 0
    local window_id visible mode orig remaining=0
    while IFS='|' read -r window_id visible mode orig; do
        [[ -n "$orig" ]] || continue
        # Engage badges clear on the owning agent's next work signal; running
        # markers clear on the terminating event (or staleness, handled by the
        # running sweep below). Neither may clear on a mere glance, and neither
        # counts toward keeping the focus hook alive — it only serves glance badges.
        if [[ "$mode" == "engage" ]] || [[ "$mode" == "running" ]]; then continue; fi
        if [[ "$visible" == "1" ]]; then
            tmux_badge_clear "$window_id"   # clear always drops the orig-name option
        else
            remaining=$((remaining + 1))    # badged but still hidden
        fi
    done < <(tmux list-windows -a -F \
        '#{window_id}|#{&&:#{window_active},#{session_attached}}|#{@code_notify_clear_mode}|#{@code_notify_orig_name}' 2>/dev/null)
    # With no badge left anywhere, retire the focus hook so it stops spawning a
    # sweep on every window switch until the next badge re-arms it. Kept as an
    # explicit if (not `&& ...`) so the function still returns 0 when a badge
    # remains — a trailing false would trip callers running under `set -e`.
    if [[ "$remaining" -eq 0 ]]; then
        tmux_badge_uninstall_focus_hook
    fi
    # Piggyback stale-running convergence on every sweep: a run that died
    # without a hook sheds its marker (and the spinner's 1s redraw interval)
    # the next time any badge activity happens on this server.
    tmux_running_sweep_stale
}

# Clear the badge on the window the caller is running in. This is the
# "engage-clear" path: an agent that emits a prompt-submit signal (Claude's
# UserPromptSubmit) runs this to drop the badge the moment the user hands the
# window more work — unlike the sweep/focus hook, which clear merely on glance.
# Pane-local (needs TMUX_PANE), so it resolves the current window and clears
# just that one.
tmux_badge_clear_current() {
    tmux_focus_available || return 0
    local target session_id window_id pane_id
    target=$(tmux_focus_capture_target) || return 0
    read -r session_id window_id pane_id <<< "$target"
    local window_re='^@[0-9]+$'
    [[ "$window_id" =~ $window_re ]] || return 0
    tmux_badge_clear "$window_id"
}

# --- running indicator -------------------------------------------------------
#
# UserPromptSubmit marks the originating window as "agent working"
# (tmux_running_start); the terminating event — stop, input needed, error —
# unmarks it (tmux_running_stop). The start epoch lives in the window option
# @code_notify_running, which doubles as the staleness guard: an agent that
# ends without any hook firing (Escape-interrupt, crash, cn off mid-run)
# leaves the epoch behind, and tmux_running_sweep_stale — run from every badge
# sweep and from a one-shot timer parked on the tmux server while markers are
# outstanding (tmux_running_schedule_sweep) — retires markers older than
# TMUX_RUNNING_TTL. The prompt path only arms that timer; it never sweeps
# itself, because it runs synchronously on every prompt submission.
#
# Two renderings:
#   - default: a static icon (TMUX_RUNNING_ICON) prepended to the window name
#     via the badge machinery, clear mode "running". Costs two renames per
#     agent turn and nothing in between.
#   - opt-in spinner (cn spinner on / CODE_NOTIFY_TMUX_SPINNER=true): no
#     rename at all. A format snippet prepended to window-status-format (and
#     -current-format) picks a moon frame from wall-clock seconds —
#     #{T:@code_notify_clock} is now-as-%s, mod 8 indexes the frames — so tmux
#     animates it during its own status redraw with no external process. The
#     snippet renders only while the window's @code_notify_running epoch is
#     fresher than the TTL, so a stale marker disappears from the status line
#     by itself even before a sweep drops the option. status-interval is
#     lowered to 1 while armed (a frame per second) and the user's value is
#     restored when the last running window clears, so the idle cost is zero.

# Safety net for runs that end without a hook. Seconds; default 4 hours.
TMUX_RUNNING_TTL="${CODE_NOTIFY_TMUX_RUNNING_TTL:-14400}"
TMUX_RUNNING_ICON="${CODE_NOTIFY_TMUX_RUNNING_ICON:-🌕}"
TMUX_SPINNER_ENABLED_FILE="$HOME/.claude/notifications/tmux-spinner-enabled"
TMUX_DELEGATED_SPINNER_DISABLED_FILE="$HOME/.claude/notifications/tmux-delegated-spinner-disabled"
TMUX_SESSIONS_LINE_ENABLED_FILE="$HOME/.claude/notifications/tmux-sessions-line-enabled"
TMUX_SESSIONS_LINE_VIEW_FILE="$HOME/.claude/notifications/tmux-sessions-line-view"
TMUX_SESSIONS_LINE_SHOW_CURRENT_FILE="$HOME/.claude/notifications/tmux-sessions-line-show-current"
TMUX_SESSIONS_LINE_AUTO_OFF_FILE="$HOME/.claude/notifications/tmux-sessions-line-auto-off"
TMUX_SESSIONS_LINE_ALIGN_FILE="$HOME/.claude/notifications/tmux-sessions-line-align"
# The condition of our MouseDown1Status wrapper: the click landed on one of
# the line's ranges (range=user|cn<session_id>[:<window_id>]). Also how a
# binding is recognized as ours.
TMUX_SESSIONS_LINE_CLICK_COND='#{m:cn$*,#{mouse_status_range}}'
TMUX_SESSIONS_LINE_HOOK_INDEX="${CODE_NOTIFY_TMUX_LINE_HOOK_INDEX:-8472}"
# How long installing or removing the auto-mode monitors waits for another
# run to finish. Longer than the per-window lock budget: these runs are rare
# and a removal that gave up would leave monitors behind.
TMUX_SESSIONS_LINE_LOCK_TIMEOUT_MS="${CODE_NOTIFY_TMUX_LINE_LOCK_TIMEOUT_MS:-10000}"
# Badge icons the priority view lists first: the window waits on the user
# (input or approval, a question, an error, a rate limit, an unclassified
# notification). 🥱 idle is left out: it is a finished turn, like 🟢, not a
# request. Must match the BADGE_ICON values in notifier.sh.
TMUX_SESSIONS_LINE_ATTENTION_ICONS='💬|🙋|🧨|⏳|📢'
# Badge icons of a finished turn. A session whose agent windows all carry one
# (no other badge, nothing running) has its name drawn between
# TMUX_SESSIONS_LINE_DONE_ON and _OFF on the sessions line: amber,
# foreground only so it reads on any status bar colour. tmux draws the hex
# colour exactly on an RGB-capable terminal and the nearest of 256 elsewhere. One attribute per
# #[...]: a comma would split the #{?...} the name is drawn in. 🐚 is left out:
# the turn ended, but a background shell still runs.
TMUX_SESSIONS_LINE_DONE_ICONS='🟢|🥱'
TMUX_SESSIONS_LINE_DONE_ON='#[fg=#ffbf00]'
TMUX_SESSIONS_LINE_DONE_OFF='#[fg=default]'
# A window that waits on the user is drawn between these: orange-red.
TMUX_SESSIONS_LINE_ATTENTION_ON='#[fg=#ff4500]'
TMUX_SESSIONS_LINE_ATTENTION_OFF='#[fg=default]'
# Opt-in trace of window badge and running-marker transitions, for diagnosing
# a window whose name and badge state disagree. Off unless the flag file
# exists; when off it costs one stat per transition. Once the log passes
# TMUX_BADGE_TRACE_MAX_BYTES it is renamed to "<log>.1" (replacing the older
# one), so the two files together hold at most about twice that.
TMUX_BADGE_TRACE_FLAG="$HOME/.claude/notifications/tmux-badge-trace-enabled"
TMUX_BADGE_TRACE_LOG="$HOME/.claude/logs/tmux-badge-trace.log"
TMUX_BADGE_TRACE_MAX_BYTES=524288

# Rotate the trace log. Every writer appends with its own open, so the rename
# itself drops no line: one written while it happens lands in either file.
# Older lines are still dropped on purpose when a later rotation replaces
# "<log>.1". The mkdir lock keeps two writers that both saw an oversized log
# from rotating twice, which would push the just-rotated file out; the size is
# re-checked under the lock for that reason. A lock left by a killed writer is
# removed once it is over a minute old. Two writers can both find the same
# stale lock, and the later one's rmdir can then remove a lock a third writer
# has just taken. The worst result is one extra rotation, which drops older
# lines from "<log>.1" early: acceptable for an opt-in debug log.
tmux_badge_trace_rotate() {
    local log="$TMUX_BADGE_TRACE_LOG" lock="$TMUX_BADGE_TRACE_LOG.rotating" size
    if ! lock_mkdir "$lock"; then
        if [[ -n "$(find "$lock" -maxdepth 0 -mmin +1 2>/dev/null)" ]]; then
            rmdir "$lock" 2>/dev/null
        fi
        return 0
    fi
    if size=$(wc -c 2>/dev/null < "$log") &&
        (( size > TMUX_BADGE_TRACE_MAX_BYTES )); then
        /bin/mv -f "$log" "$log.1" 2>/dev/null
    fi
    rmdir "$lock" 2>/dev/null
    return 0
}

# Append one line: time, pid, hook, agent, window, action, the window name at
# this moment, the saved badge state, and the calling function chain.
tmux_badge_trace() {
    [[ -f "$TMUX_BADGE_TRACE_FLAG" ]] || return 0
    local window_id="$1" action="$2" detail="${3:-}"
    local name orig badged running size
    name=$(tmux display-message -p -t "$window_id" '#{window_name}' 2>/dev/null)
    orig=$(tmux show-options -wqv -t "$window_id" @code_notify_orig_name 2>/dev/null)
    badged=$(tmux show-options -wqv -t "$window_id" @code_notify_badged_name 2>/dev/null)
    running=$(tmux show-options -wqv -t "$window_id" @code_notify_running 2>/dev/null)
    mkdir -p "${TMUX_BADGE_TRACE_LOG%/*}" 2>/dev/null || return 0
    if size=$(wc -c 2>/dev/null < "$TMUX_BADGE_TRACE_LOG") &&
        (( size > TMUX_BADGE_TRACE_MAX_BYTES )); then
        tmux_badge_trace_rotate
    fi
    printf '[%s] pid=%s hook=%s agent=%s win=%s %s%s name=[%s] orig=[%s] badged=[%s] run=[%s] via=%s\n' \
        "$(date '+%F %T')" "$$" "${HOOK_TYPE:-${RAW_ARG1:-?}}" \
        "${CODE_NOTIFY_TMUX_AGENT_NAME:-?}" "$window_id" "$action" \
        "${detail:+ $detail}" "$name" "$orig" "$badged" "$running" \
        "$(IFS=,; printf '%s' "${FUNCNAME[*]:1}")" \
        >> "$TMUX_BADGE_TRACE_LOG" 2>/dev/null
    return 0
}
# Seconds between exit checks while an agent owns a running marker or event
# badge. Set to 0 to rely on the TTL safety net only.
TMUX_AGENT_EXIT_POLL_SECONDS="${CODE_NOTIFY_TMUX_AGENT_EXIT_POLL_SECONDS:-5}"
# Seconds between #{window_activity} checks while a window is paused for an
# input/approval request. Claude Code fires no hook when the user answers an
# approval dialog — the earliest one is the approved tool's PostToolUse,
# minutes away for a long command — but answering repaints the agent's TUI,
# which bumps the window's activity clock past the pause epoch. Set to 0 to
# disable and rely on the tool lifecycle hooks alone.
TMUX_RESUME_POLL_SECONDS="${CODE_NOTIFY_TMUX_RESUME_POLL_SECONDS:-2}"
# How long an unanswered request keeps the poll alive. A dialog left open
# overnight should not tick a timer every 2 seconds forever; past this age the
# chain stops and the lifecycle hooks remain the resume path.
TMUX_RESUME_POLL_TTL="${CODE_NOTIFY_TMUX_RESUME_POLL_TTL:-900}"
# Detects an on-screen approval/input dialog in the watched pane's captured
# content. Content fingerprints alone cannot tell an unanswered dialog from an
# answered one when something else in the pane animates — a backgrounded shell
# command's flashing dot or ticking timer repaints the pane on every poll even
# though the user has not approved anything. While the dialog is detected the
# poll never resumes; when the detection clears, the fingerprint heuristic
# takes over (the dialog vanishing is not itself an answer — Ctrl+O hides it
# behind the transcript view).
#
# Detection requires BOTH grep -E patterns to match somewhere in the capture:
# the question prompt (TMUX_DIALOG_MARKERS) AND a numbered Yes/No selector row
# (TMUX_DIALOG_OPTIONS). The question line alone is not enough — ordinary model
# output or transcript can open a line with "Do you want …", including behind a
# bullet or box border, and the question pattern is line-anchored only past
# leading non-letters, so it would match that too. Pairing it with the Yes/No
# option row (which a real permission dialog always renders and prose almost
# never places alongside the question) is what keeps casual "Do you want …"
# text from freezing the badge. This trades a small false-negative risk (if a
# future Claude Code changes the option wording the dialog stops being
# detected and the fingerprint heuristic resumes early) for far fewer false
# positives; that direction is deliberate — an early spinner self-corrects on
# the next hook, whereas a frozen "waiting" badge is the bug this whole path
# exists to prevent.
#
# The default question pattern covers a tool approval ("Do you want to
# …?"), plan-mode approval ("Would you like to proceed?"), Antigravity's
# file-write approval ("Allow creation of this file?" — anchored like the
# others but requiring the question mark, since prose opens lines with
# "Allow" far more often than with "Do you want"), Antigravity's shell-command
# approval ("Run this command?" — same anchoring and question mark), and
# Antigravity's subagent approval ("research needs approval for Read" —
# unanchored, the subagent's name precedes it); the selector requirement is
# what lets the marker set stay this permissive without re-admitting prose
# false positives. The selector set pairs the numbered Yes/No row with
# Antigravity's keybinding row ("ctrl+k approve · alt+j manage"), which its
# subagent dialogs render instead of numbered options. AskUserQuestion
# needs no coverage here: it pauses via PreToolUse without the watch flag,
# so it resumes through the tool lifecycle hooks and never reaches this
# poll.
#
# These patterns serve two consumers: the resume poll below (is the pause
# still unanswered?) and the approval-dialog watch (see
# TMUX_DIALOG_WATCH_AGENTS), which detects pauses that no hook announced.
#
# A residual false positive remains: prose that places a "Do you want …?" line
# and a "N. Yes"/"N. No" list item in the same visible pane. Its cost is
# bounded and mild — the approved tool's PostToolUse hook still resumes the
# indicator (the poll TTL does NOT resume anything; it only stops polling), so
# the worst case is the indicator staying in the waiting state until the
# pending tool completes, not "stuck forever".
#
# Either pattern set empty disables its half (an empty TMUX_DIALOG_MARKERS
# turns detection off entirely; an empty TMUX_DIALOG_OPTIONS falls back to
# question-only matching). The `-` (not `:-`) expansion makes an explicit
# empty value stick instead of reverting to the default.
TMUX_DIALOG_MARKERS="${CODE_NOTIFY_TMUX_DIALOG_MARKERS-^[^A-Za-z]*(Do you want|Would you like|Allow .*\?|Run this command\?)|needs approval for}"
TMUX_DIALOG_OPTIONS="${CODE_NOTIFY_TMUX_DIALOG_OPTIONS-^[^0-9A-Za-z]*[0-9]+\.[[:space:]]+(Yes|No)([[:space:],.]|$)|ctrl\+k[[:space:]]+approve}"
# Antigravity emits no lifecycle hook when a user rejects a tool permission.
# Its TUI does leave this explicit terminal line, however, so the resume poll
# can distinguish rejection from approval: approval restores the running
# indicator, while rejection clears the waiting badge and retires the pause.
# Anchor past box-drawing/bullet chrome so ordinary prose mentioning a decline
# mid-line is not mistaken for the TUI status. An explicit empty override
# disables the detection.
TMUX_DIALOG_CANCEL_MARKERS="${CODE_NOTIFY_TMUX_DIALOG_CANCEL_MARKERS-^[^A-Za-z0-9]*User declined the tool call([[:space:].]|$)}"
# Only Antigravity renders the rejection row above. Keeping this allowlist
# separate from the dialog-watch agents lets decline detection stay enabled
# when the synthetic dialog watch is disabled, without making every other
# agent capture retained history on each resume-poll tick.
TMUX_DIALOG_CANCEL_AGENTS="${CODE_NOTIFY_TMUX_DIALOG_CANCEL_AGENTS:-antigravity}"
# Agents whose running marker additionally gets a settle watch
# (pipe-separated names as passed by the hooks). Codex finishes /review
# without emitting any turn-end hook, so its marker would otherwise stand
# until the 4-hour TTL; while a watched agent's marker is up, the agent-exit
# sweep compares the pane's rendered content across ticks and takes the
# marker down once it has held still for TMUX_SETTLE_SECONDS. Safe for
# agents whose working TUI repaints at least once per settle window (Codex
# ticks an elapsed-time counter every second); an agent that can look
# static while working must not be listed.
TMUX_SETTLE_AGENTS="${CODE_NOTIFY_TMUX_SETTLE_AGENTS:-codex}"
TMUX_SETTLE_SECONDS="${CODE_NOTIFY_TMUX_SETTLE_SECONDS:-15}"
# Seconds of proven stillness before the BADGE-ONLY variant of that watch
# reconciles — the queued-prompt preserve armed by tmux_running_stop, which
# asks a strictly weaker question than the allowlist watch above: not "did
# this turn end without a hook" but "did the successor the hint promised
# actually start". Repainting is what answers that, and a live Codex turn
# repaints in every phase it has — the ticking "Working (Ns • esc to
# interrupt)" counter, the answer streaming in (no working row is drawn at
# all there, but the text grows every frame), and exec output — so a single
# poll tick with no repaint is enough, where the 15s window above is sized
# for deciding a turn's END from stillness alone. Kept as its own knob
# because the failure directions differ: firing early here shows a completion
# badge on a live turn, which that turn's own Stop replaces, while firing
# early above invents a completion notification. Clamped to the settle
# window; a non-numeric or larger value falls back to it.
TMUX_PRESERVE_SETTLE_SECONDS="${CODE_NOTIFY_TMUX_PRESERVE_SETTLE_SECONDS:-4}"
# Agents with no native idle reminder (pipe-separated). Claude nudges by
# itself once it has been waiting for input for a while (its idle_prompt
# notification); Codex, Antigravity and opencode never do, so their windows can
# sit in "complete" state indefinitely with no follow-up. For agents listed here a
# turn end arms an idle watch: once the pane's rendered content has held
# still for TMUX_IDLE_SECONDS after the completion — the user never came
# back — one synthetic idle_prompt notification fires through the notifier.
# This is a tmux-derived approximation of the reminder, not native idle
# support: final UI repaints are absorbed until the pane settles, then any
# later repaint disarms the watch. Outside tmux nothing is watched at all. The
# watch rides the agent-exit sweep, so
# CODE_NOTIFY_TMUX_AGENT_EXIT_POLL_SECONDS=0 disables it as well.
TMUX_IDLE_AGENTS="${CODE_NOTIFY_TMUX_IDLE_AGENTS:-codex|antigravity|opencode}"
# Seconds of post-completion stillness before the nudge. 0 disables.
TMUX_IDLE_SECONDS="${CODE_NOTIFY_TMUX_IDLE_SECONDS:-60}"
# Agents whose running marker additionally gets an approval-dialog watch
# (pipe-separated names as passed by the hooks). Claude Code announces every
# permission prompt through its Notification hook, but Antigravity's hooks
# carry no "this call will pause" signal beyond what the PreToolUse banner
# reconstructs from its permission lists — and that covers run_command and
# MCP calls only. A file-write approval ("Allow creation of this file?") or
# a subagent's tool approval ("research needs approval for Read") pauses the
# turn with no event at all: no toast, and a running indicator that lies.
# For agents listed here, while the running marker is fresh the agent-exit
# sweep also captures the recorded pane; once the content has shown an
# approval dialog (TMUX_DIALOG_MARKERS/TMUX_DIALOG_OPTIONS) across
# consecutive ticks spanning TMUX_DIALOG_NOTIFY_SECONDS, one synthetic
# permission_prompt fires through the notifier — the same pipeline a
# predicted approval banner uses (badge, toast, input pause + resume poll).
# Claude must not be listed: its native Notification hook already covers
# every dialog, and a second toast would duplicate it.
TMUX_DIALOG_WATCH_AGENTS="${CODE_NOTIFY_TMUX_DIALOG_WATCH_AGENTS:-antigravity}"
# Seconds an unanswered dialog must stay on screen before the synthetic
# approval alert fires. The check rides the agent-exit poll, so the
# effective latency is the first tick past this age; an answer landing
# before that resets the watch silently — the user was already there.
# 0 disables the watch.
TMUX_DIALOG_NOTIFY_SECONDS="${CODE_NOTIFY_TMUX_DIALOG_NOTIFY_SECONDS:-5}"
# Fast confirmation poll for a PREDICTED approval (see
# tmux_dialog_fast_poll_start). The notifier reconstructs "this call will
# prompt" from the agent's permission lists, but a call no rule covers is only
# a guess: Antigravity's auto mode runs it in the sandbox or clears it through
# a model review, and no hook reports which. Rather than alert on the guess,
# the hook leaves the running indicator up and a detached poll captures the
# pane every TMUX_DIALOG_FAST_POLL_INTERVAL seconds (fractions allowed; passed
# to sleep) for up to TMUX_DIALOG_FAST_POLL_SECONDS, delivering the approval
# alert the moment the dialog is actually rendered. A prompt that surfaces
# after the window closes — a slow review that ends in a question — is left to
# the sweep's watch above. TMUX_DIALOG_FAST_POLL_SECONDS=0 disables the poll,
# which restores the immediate alert for every predicted approval.
TMUX_DIALOG_FAST_POLL_SECONDS="${CODE_NOTIFY_TMUX_DIALOG_FAST_POLL_SECONDS:-3}"
TMUX_DIALOG_FAST_POLL_INTERVAL="${CODE_NOTIFY_TMUX_DIALOG_FAST_POLL_INTERVAL:-0.5}"
# Agents whose running marker additionally gets an interrupt watch
# (pipe-separated names as passed by the hooks). This covers agents without
# an interrupt hook and Codex sessions where the hook is missing or untrusted.
#
# For agents listed here, while the running marker is fresh the agent-exit
# sweep captures the recorded pane and looks for the agent's own interrupt line
# (TMUX_INTERRUPT_MARKERS). Once it has stayed on screen with the pane holding
# still across ticks spanning TMUX_INTERRUPT_SECONDS, the marker comes down
# silently — no toast, sound or voice. That silence is the point: the user
# pressed Escape, so they are at the keyboard and an alert would only be noise.
# This is why an interrupt is not simply folded into TMUX_SETTLE_AGENTS, whose
# stop synthesizes a full completion notification.
#
# The match deliberately spans the whole visible pane rather than its tail.
# Claude Code pins its input box to the bottom row but leaves the transcript
# where it ended, so in a short session the interrupt line sits near the TOP
# with dozens of blank rows below it — a tail window misses it entirely.
#
# Stillness, not position, is what keeps the scrollback from lying. The
# interrupt line stays rendered after the user submits the next prompt, but a
# working agent normally repaints its elapsed counter every second, so the
# fingerprint does not hold still. Normally, but not always — a working line has
# been observed frozen mid-turn (see TMUX_INTERRUPT_QUIET_SECONDS), and a still
# pane is then indistinguishable from an ended one. Stillness is therefore a
# necessary condition and not a sufficient one: TMUX_BUSY_MARKERS vetoes this
# path outright when the capture shows a turn in flight. A turn that ends
# normally has its marker taken down by the real Stop hook, leaving nothing for
# this watch to act on, and a turn paused for approval drops the marker too.
# Codex is listed even though its settle watch (TMUX_SETTLE_AGENTS) already
# retires an interrupted marker: settle synthesizes a full completion, so an
# Escape used to arrive as "Codex is done" plus, a minute later, an idle nudge.
# This watch runs earlier in the sweep and on a shorter threshold, so it
# pre-empts settle for a genuine interrupt and the turn ends silently. An
# interrupt-free stall still settles normally with its completion intact.
TMUX_INTERRUPT_WATCH_AGENTS="${CODE_NOTIFY_TMUX_INTERRUPT_WATCH_AGENTS:-claude|codex|antigravity}"
# Claude renders "⎿  Interrupted · What should Claude do instead?" for a
# cancelled turn and "Interrupted by user" for a cancelled tool call.
# Antigravity is a Claude Code fork and renders the same line with its own
# name. Codex instead renders "■ Conversation interrupted - tell the model
# what to do differently." — a different wording, hence the alternation.
# Anchored past the leading box-drawing decoration like TMUX_DIALOG_MARKERS, so
# prose mentioning an interruption mid-line does not match. Digits are excluded
# from that leading run even though no real interrupt line starts with one: the
# agent's own tool output renders line-numbered file content ("1779      "  ⎿
# Interrupted · …"; do" from a Read, an edit hunk or grep -n), and a leading run
# that allowed digits made every such row read as a cancelled turn. That
# false positive is the dangerous direction — see the veto below. The `-` (not
# `:-`) expansion makes an explicit empty value stick, which disables the watch.
TMUX_INTERRUPT_MARKERS="${CODE_NOTIFY_TMUX_INTERRUPT_MARKERS-^[^A-Za-z0-9]*(Interrupted|Conversation interrupted)([[:space:]]|$)}"
# Seconds the interrupt line must stay on a still pane before the marker is
# retired. The check rides the agent-exit poll, so the effective latency is the
# first tick past this age. 0 disables the watch.
TMUX_INTERRUPT_SECONDS="${CODE_NOTIFY_TMUX_INTERRUPT_SECONDS:-5}"
# Seconds a still pane with NO interrupt line must hold before the marker is
# retired anyway. Not every cancelled turn leaves text behind, so the marker
# pattern above is a fast path, not the whole watch:
#
#   - Escape pressed at a permission prompt rejects the tool AND ends the turn,
#     and the only record is "[Request interrupted by user for tool use]" — an
#     API-side marker Claude Code renders as nothing at all.
#   - Claude Code folds finished steps into an activity summary ("Made 1
#     scratchpad edit +26, ran 1 shell command"), which hides the tool-level
#     "Interrupted by user" line the pattern would otherwise have caught.
#
# In both cases the turn is over, no hook fires, and the pane holds still
# forever, so text matching alone leaves the spinner running until the 4-hour
# TTL.
#
# Stillness alone cannot stand in for the missing text, because a working
# agent's pane does not reliably keep moving: Claude Code's "✶ Choreographing…
# (5m 14s · ↓ 15.0k tokens)" line has been observed to stop repainting while the
# turn is very much still running. A frozen working line and an ended turn look
# identical to a fingerprint. So this path needs the pane to be still AND to
# carry no evidence of a live turn — TMUX_BUSY_MARKERS for the working line
# (frozen or not, its presence is what counts) and the dialog patterns for an
# approval prompt, which is a pause the notification hooks own rather than an
# ended turn. What is left is a pane showing a finished transcript and an empty
# input box, which is exactly what an unrecorded cancel leaves behind.
#
# The threshold is still deliberately far longer than TMUX_INTERRUPT_SECONDS:
# the interrupt line is proof, absence of a working line is inference, and the
# margin buys time for a turn that is between renders to put its working line
# back up. 0 disables, leaving the marker-text fast path as the whole watch.
#
# This is a sub-path of the interrupt watch, not a watch of its own:
# TMUX_INTERRUPT_SECONDS of 0 has always meant "no interrupt watch at all" and
# still does, so it switches this off too. Someone who turned the watch off must
# not have it quietly turned back on by an upgrade.
TMUX_INTERRUPT_QUIET_SECONDS="${CODE_NOTIFY_TMUX_INTERRUPT_QUIET_SECONDS:-20}"
# Detects a live turn's working line in a captured pane, used only to veto the
# quiet path above (never the marker-text path, which is evidence in its own
# right). Deliberately generous: a false match merely leaves the indicator up
# until the next prompt — today's behaviour — whereas a miss retires a working
# agent's spinner, so the pattern errs toward seeing a turn in flight.
#
# Nothing here may key on the wording: Claude Code picks the verb at random from
# a large pool, and the same pool feeds both states — "✢ Precipitating…",
# "✶ Choreographing…" while working, "✻ Churned for 14s", "✻ Cogitated for
# 1m 43s", "✻ Sautéed for 1m 8s" once done. Enumerating verbs would rot on the
# next release. What separates the two states is punctuation, and that has held:
# a turn in flight trails an ellipsis, a finished one reads "<verb> for
# <duration>" with none.
#
# Every alternative matches a whole rendered row, anchored at both ends where the
# row has a known shape — never a fragment that could land mid-sentence. That is
# not tidiness. This veto is persistent: an alternative that fires on ordinary
# transcript prose does not over-match once, it pins the veto on for as long as
# that line stays on screen, which is precisely the stuck indicator this path
# exists to clear, and it does so invisibly. A veto must be refutable by the next
# repaint; prose never is.
#
# That asymmetry decides the whole trade, and it runs the opposite way to the
# usual instinct. Matching too little costs a spinner cleared early — bounded by
# the turn, and the Stop hook still delivers the completion. Matching too much
# costs the feature, silently and without bound. So the rule is: anchor the rows
# this codebase has actually captured, and widen only when someone captures a
# real rendering that the pattern misses. Speculative tolerance for row shapes
# nobody has seen buys nothing — an agent whose working row goes unrecognised
# still has the marker-text path above and, for Codex, the settle watch — while
# every loosened anchor is another sentence that can freeze the indicator.
#
# Hence four alternatives, three for the working line and one for not being able
# to see it:
#   - a spinner frame opening the line, then a word, then an ellipsis somewhere
#     after it: "✢ Precipitating…", "· Precipitating… (8m 0s · ↓ 18.0k tokens)".
#     Both the Unicode ellipsis and three ASCII dots count, since a terminal
#     without the glyph renders the latter. The frames are spelled as an
#     alternation rather than a bracket expression so the match stays exact
#     under a non-UTF-8 locale, where a multibyte bracket expression degrades
#     into a set of individual bytes.
#   - the same ellipsis-then-elapsed shape on a tool row, which carries no
#     spinner frame of its own: "⎿  Running… (12s)". Anchored on the row's ⎿
#     prefix. Without that anchor it matched any transcript line of the form
#     "Retrying… (30s)" — model output, a quoted log, a paragraph of this very
#     file — and vetoed teardown until it scrolled off.
#   - a bullet-led working row whose counter group ends the line:
#     "• Working (12s • Esc to interrupt)". Claude Code's own hint is already
#     covered by the frame alternative above, so this one exists for the other
#     watched agents — and its bullet has NOT been captured from a real pane, it
#     is a guess. Kept strict precisely because of that: anchored to a leading
#     bullet and a trailing "…interrupt)" at end of line, a wrong guess simply
#     never fires, which costs no more than omitting it. Loosening it to "any
#     paren holding a counter and the word interrupt" was tried and reverted —
#     it matched "The task waits (30s; Esc to interrupt) before retrying", a
#     sentence that would then freeze the indicator for as long as it stayed on
#     screen. Replace the bullet when a real capture lands; do not widen it to
#     cover shapes nobody has seen.
# The last covers a pane where the working line cannot be seen at all rather
# than one where it is absent: Claude Code's Ctrl+O transcript view replaces the
# whole bottom region, footer and all, so a live turn shows no working line
# there. Matched on the footer as a whole row — opener, the word transcript, then
# " · ctrl+o to toggle" and either the end of the line or more " · " hints
# ("Showing detailed transcript · ctrl+o to toggle · ↑↓ scroll · …"). Every part
# is load-bearing, and the looser forms were each tried and reverted: the opener
# alone matches "Showing the full transcript below", and dropping the separator
# structure matches "Showing the menu; use ctrl+o to toggle details". Both are
# sentences an agent might write about its own output, and both would freeze the
# indicator for as long as they stayed on screen. The one prefix allowed ahead
# of the opener is Claude Code's own "dialog waiting · ", which it prepends to
# this row while an approval prompt is pending. That is the single element the
# TUI can put there, it is a fixed literal, and it is exactly the case that must
# not be missed: a permission prompt raised while the user reads the transcript
# would otherwise fail the anchor and retire a live turn's indicator on the
# quiet path. "I cannot see it" must veto exactly like "I can see it" — the
# alternative is retiring a working agent's spinner because the user happened to
# be reading the transcript. A cancelled turn parked in that view keeps its
# indicator until the view is closed or the next prompt lands, which is the
# pre-watch behaviour and the safe side of the trade.
#
# The same "I cannot see it" case arrives a second way: scrolling the
# transcript up INSIDE Claude Code. That is not tmux copy-mode — the pane is
# live and #{pane_in_mode} is 0, so tmux_pane_in_copy_mode does not guard it —
# yet the working line is scrolled off the bottom exactly as in the Ctrl+O
# view, and a still, scrolled pane then reads as an ended turn and loses a live
# turn's spinner on the quiet path. What the TUI puts on screen instead is its
# own floating hint pill, drawn only while the view is scrolled away from the
# tail. Its label is "Jump to bottom", or "3 new messages" once rows have
# landed below the viewport — the shape a scrolled-away LIVE turn actually
# renders. A scroll hint follows the label, chosen by platform, mouse mode,
# whether a mouse event has been seen, the scroll:bottom and scroll:pageDown
# key bindings, and pane width (Claude Code 2.1.326, read from its source):
#   - macOS, default scroll:bottom, mouse seen:  "<label> (click) ↓"
#   - macOS, default scroll:bottom, otherwise:   "<label> · fn+↓ to scroll"
#     (or the rebound pageDown key, e.g. "· PageDown to scroll")
#   - any other bound scroll:bottom key:          "<label> (<key>) ↓", which is
#     "(ctrl+End) ↓" by default on Linux and WSL, and "(ctrl+↓) ↓" for a user
#     who bound Ctrl+Down
#   - no binding, or too narrow for the above:     "<label> ↓", then "<label>"
# The askBelow label, "Waiting for your answer", is left out: Claude Code shows
# it only while a dialog is pending, and tmux_running_pause_for_input has
# already stopped the run by then, so there is no spinner to protect and only
# prose surface to add.
#
# This is the one alternative that cannot be anchored to the row: the pill is
# painted OVER a transcript row, not on a row of its own, so a capture reads
# "…tr 0 x turn Jump to bottom (click) ↓ g the zero-padding…" whenever the row
# beneath is long, with transcript text on both sides; a row-anchored match
# misses it. The pill is matched as a token instead, on its structure rather
# than on key names: its own padding space (or the row edge) on each side, the
# literal label, and a hint shape prose does not produce — a parenthesised key
# then the ↓ glyph, "· <key> to scroll", or a bare ↓ — or "(ctrl+↓)" or
# "(click)" ending the row. "Press Jump to bottom (ctrl+↓) to return" still
# fails, on the word after the paren. The key in "· <key> to scroll" is matched
# with `.+` rather than a negated bracket, because under a C locale a bracket
# holding the multibyte "·" degrades to a byte set and rejects any key whose
# UTF-8 shares those bytes. The label is a fixed TUI literal, not a random verb,
# and a repaint takes the pill back the moment the user returns to the bottom.
# Same trade as the transcript footer: a cancelled turn parked in a scrolled
# view keeps its indicator until the view comes back or the next prompt lands.
#
# The completion line deliberately matches none of them, whatever verb it drew —
# it has no ellipsis — so a finished turn does not veto its own teardown.
#
# Left out on purpose: the in-progress activity summary ("⏺ Thinking for 5s,
# running 3 shell commands…"). It opens with the ordinary assistant bullet, so
# matching it would also match any assistant paragraph that happens to trail an
# ellipsis — and that line sits in the transcript for good, which would veto the
# quiet path for the rest of the session rather than just once. The working line
# accompanies it anyway.
#
# Matched against the whole visible pane rather than the rows above the input
# box, where the working line actually lives, because that distance depends on
# how tall the user's input box and status lines are and guessing it wrong means
# missing a live turn. The structural anchors above are what make a whole-pane
# search affordable: they keep the match to lines the TUI draws, which a repaint
# can take back, rather than to transcript text, which it cannot. One residual
# case survives on purpose — a pane whose transcript QUOTES a working line or a
# hint pill verbatim (reviewing this file, say) vetoes its own teardown until
# that text scrolls off.
#
# The `-` (not `:-`) expansion makes an explicit empty value stick, which drops
# the veto.
TMUX_BUSY_MARKERS="${CODE_NOTIFY_TMUX_BUSY_MARKERS-^[[:space:]]*(✻|✽|✶|✳|✢|∗|·|\*)[[:space:]]+[A-Za-z].*(…|\.\.\.)|^[[:space:]]*⎿.*…[[:space:]]*\([0-9]+[hms]|^[[:space:]]*•[[:space:]]+[A-Za-z].*\([0-9]+[hms][^)]*[Ee]sc to interrupt[^)]*\)[[:space:]]*$|^[[:space:]]*(dialog waiting[[:space:]]+·[[:space:]]+)?Showing .*transcript[[:space:]]+·[[:space:]]+ctrl\+o to toggle([[:space:]]+·.*)?$|(^|[[:space:]])(Jump to bottom|[0-9]+ new messages?)[[:space:]]+(\([^()]+\)[[:space:]]+↓|·[[:space:]]+.+ to scroll|↓)([[:space:]]|$)|(^|[[:space:]])(Jump to bottom|[0-9]+ new messages?)[[:space:]]+\((ctrl\+↓|click)\)[[:space:]]*$}"

tmux_running_enabled() {
    [[ "${CODE_NOTIFY_TMUX_RUNNING:-}" != "false" ]] && tmux_badge_enabled
}

# Hooks are normally launched through a short-lived shell, so $PPID is not
# necessarily the agent itself. Walk its ancestors and retain the process that
# actually owns the configured agent command. Once that process exits, the
# tmux marker is no longer meaningful even if the agent did not emit Stop
# (for example /exit, Ctrl-C, or a terminal close).
#
# A Codex match must also belong to the hook's own pane (see
# tmux_agent_pid_in_pane): Codex can run hooks from its shared app-server
# daemon, whose command line names codex but which belongs to no pane.
# Returns 2 when a Codex process was found and shown to be outside the pane,
# and 1 when no agent process was found or ownership could not be checked.
tmux_agent_exit_resolve_pid() {
    local agent="$1" pid="$2" info parent tty executable command hops=0
    [[ "$agent" =~ ^(claude|codex|gemini|antigravity|agy|opencode)$ ]] || return 1
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    while [[ "$pid" =~ ^[0-9]+$ ]] && (( hops < 12 )); do
        # ppid+tty+comm come from one call, comm last (a space-embedding
        # comm — an app bundle path — would otherwise shift the fields);
        # command gets its own call so its embedded spaces cannot collide
        # either.
        info=$(ps -o ppid= -o tty= -o comm= -p "$pid" 2>/dev/null) || return 1
        read -r parent tty executable <<< "$info"
        executable="${executable%% *}"
        command=$(ps -o command= -p "$pid" 2>/dev/null) || return 1
        # A hook command is commonly run as `sh -c ... codex`; its command
        # line mentions the agent even though that shell vanishes immediately.
        # Never track an interpreter wrapper — keep walking to the real agent.
        case "${executable##*/}" in
            sh|bash|zsh|dash|fish) command="" ;;
        esac
        case "$agent" in
            claude) [[ "$command" == *claude* || "$command" == *Claude* ]] && { printf '%s' "$pid"; return 0; } ;;
            codex)
                if [[ "$command" == *codex* || "$command" == *Codex* ]]; then
                    tmux_agent_pid_in_pane "$pid" "$tty" || return $?
                    printf '%s' "$pid"
                    return 0
                fi
                ;;
            gemini) [[ "$command" == *gemini* || "$command" == *Gemini* ]] && { printf '%s' "$pid"; return 0; } ;;
            antigravity|agy) [[ "$command" == *antigravity* || "$command" == *Antigravity* || "$command" == *agy* ]] && { printf '%s' "$pid"; return 0; } ;;
            # The notifier is spawned by the plugin, which runs inside the
            # opencode process itself, so the walk finds it on the first hop
            # in the usual single-process case.
            opencode) [[ "$command" == *opencode* || "$command" == *OpenCode* ]] && { printf '%s' "$pid"; return 0; } ;;
        esac
        [[ "$parent" =~ ^[0-9]+$ ]] && [[ "$parent" != "$pid" ]] || return 1
        pid="$parent"
        hops=$((hops + 1))
    done
    return 1
}

# Whether agent process $1, whose terminal ps reported as $2, runs in the
# hook's pane ($TMUX_PANE). It does when its terminal is the pane's tty, or
# when it descends from the pane's root process. A process outside the pane
# (a daemon, or a process in another pane) is rejected: its exit says nothing
# about this window. Its ancestors are outside the pane too, so the caller
# stops walking. Returns 2 when the process is shown to be outside the pane,
# and 1 when a lookup fails and ownership is unknown.
tmux_agent_pid_in_pane() {
    local pid="$1" tty="$2" info pane_pid pane_tty parent hops=0
    local pane_re='^%[0-9]+$'
    [[ "${TMUX_PANE:-}" =~ $pane_re ]] || return 1
    info=$(tmux display-message -p -t "$TMUX_PANE" '#{pane_pid} #{pane_tty}' 2>/dev/null) || return 1
    read -r pane_pid pane_tty <<< "$info"
    [[ "$pane_pid" =~ ^[1-9][0-9]*$ ]] || return 1
    # ps prints ?? (macOS) or ? (Linux) for a process with no terminal.
    if [[ -n "$pane_tty" && -n "$tty" && "$tty" != "?" && "$tty" != "??" &&
        "${pane_tty#/dev/}" == "${tty#/dev/}" ]]; then
        return 0
    fi
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    while (( hops < 32 )); do
        [[ "$pid" == "$pane_pid" ]] && return 0
        # Reached the root without passing the pane: shown outside.
        (( pid <= 1 )) && return 2
        parent=$(ps -o ppid= -p "$pid" 2>/dev/null) || return 1
        parent="${parent//[[:space:]]/}"
        [[ "$parent" =~ ^[0-9]+$ && "$parent" != "$pid" ]] || return 1
        pid="$parent"
        hops=$((hops + 1))
    done
    # Running out of hops proves nothing.
    return 1
}

tmux_agent_exit_untrack() {
    local window_id="$1"
    tmux set-option -wu -t "$window_id" @code_notify_agent_pid 2>/dev/null
}

# Record the owning agent's PID for the current window. CODE_NOTIFY_TMUX_AGENT_NAME
# is set by notifier.sh; direct tmux utility callers intentionally do not start
# a monitor because they have no reliable agent process to associate with it.
tmux_agent_exit_track() {
    local window_id="$1" pid
    [[ "${TMUX_AGENT_EXIT_POLL_SECONDS:-0}" =~ ^[0-9]+$ ]] || return 0
    (( TMUX_AGENT_EXIT_POLL_SECONDS > 0 )) || return 0
    # Containerized agents (pi, omp) are not ancestors of the process running
    # this hook — the relay that delivers their events is a sibling of the
    # container, not a child of the agent — so the ancestor walk below cannot
    # find them. The relay supplies the launcher PID instead: when the launcher
    # is gone the session is over, which is all this tracking means.
    #
    # Zero is excluded, not merely non-numeric input: the sweep tests this with
    # `kill -0`, and `kill -0 0` addresses the caller's whole process group, so
    # a 0 would read as an agent that never exits and strand the badge and
    # spinner the sweep exists to clear. The relay validates before exporting;
    # this guard does not rely on that, because it is the shared path.
    if [[ "${CODE_NOTIFY_TMUX_AGENT_PID:-}" =~ ^[1-9][0-9]*$ ]]; then
        pid="$CODE_NOTIFY_TMUX_AGENT_PID"
    else
        pid=$(tmux_agent_exit_resolve_pid "${CODE_NOTIFY_TMUX_AGENT_NAME:-}" "${PPID:-}") || {
            # Status 2: the hook came from a Codex process outside this pane
            # (its shared daemon, say). A PID recorded earlier may belong to
            # a different agent in this window, whose exit cleanup would then
            # wipe this event's badge: drop it. Other failures keep it, as
            # synthetic runs and failed lookups rely on the recorded owner.
            (( $? == 2 )) && tmux set-option -wu -t "$window_id" @code_notify_agent_pid 2>/dev/null
            return 0
        }
    fi
    tmux set-option -w -t "$window_id" @code_notify_agent_pid "$pid" 2>/dev/null || return 0
    tmux_agent_exit_schedule_sweep
}

# Arm the settle watch on a window whose agent (per TMUX_SETTLE_AGENTS) may
# end a turn without any hook. Stores the pane to observe; the snapshot
# bookkeeping (@code_notify_settle_fp/_since) is reset so a fresh turn never
# inherits the previous turn's settle countdown.
#
# Pass "force" as $3 to arm regardless of TMUX_SETTLE_AGENTS. The queued-prompt
# preserve (tmux_running_stop) uses it to verify a consumed hint really had a
# successor turn — that check must cover any agent, including ones with real
# Stop hooks, not just the no-stop agents the allowlist targets. A force arm
# also marks the watch badge-only: the preserving Stop already delivered its
# completion toast/sound/voice (only the terminal badge was withheld with the
# marker), so the reconcile must not notify again — unlike the allowlist case,
# where the turn ended with no hook and the synthetic run is the only alert.
tmux_running_settle_arm() {
    local window_id="$1" pane_id="$2" force="${3:-}"
    local agent="${CODE_NOTIFY_TMUX_AGENT_NAME:-}"
    [[ -n "$agent" ]] || return 0
    [[ "$force" == "force" ]] || [[ "|$TMUX_SETTLE_AGENTS|" == *"|$agent|"* ]] || return 0
    local pane_re='^%[0-9]+$'
    [[ "$pane_id" =~ $pane_re ]] || return 0
    local -a badge_only_op=(set-option -wu -t "$window_id" @code_notify_settle_badge_only)
    if [[ "$force" == "force" ]]; then
        badge_only_op=(set-option -w -t "$window_id" @code_notify_settle_badge_only 1)
    fi
    # The settle stop synthesizes the missing completion through the notifier,
    # which also arms the post-completion idle watch. Both paths need an agent
    # and project the sweep process cannot reconstruct — record them now, while
    # the prompt hook still has that context.
    # Project is best-effort: hooks run with the agent's working directory
    # as cwd. Agent first, project last, so embedded spaces survive the
    # positional parse.
    #
    # The settle fingerprint and countdown are cleared in the same tmux call
    # (one round trip, run in order, on the prompt hook's path).
    #
    # Cleared on a force arm too, so a preserve's first sweep tick can only
    # baseline and its reconcile lands on the second. Seeding the fingerprint
    # from the pane here instead was tried and reverted: this arm runs INSIDE
    # the Stop hook, and the agent repaints the moment that hook returns —
    # Codex draws a "Running Stop hook: …" row for exactly the hook's
    # lifetime — so the seeded capture never matched the pane a tick later. It
    # bought nothing and cost a capture-pane on the hook's own path. Landing on
    # the first tick is not reachable from this function in any case: the sweep
    # chain's phase is independent of the Stop, so a preserve that wants a
    # deterministic reconcile needs a one-shot timer of its own.
    tmux set-option -w -t "$window_id" @code_notify_settle_pane "$pane_id" \; \
        "${badge_only_op[@]}" \; \
        set-option -w -t "$window_id" @code_notify_settle_ctx "$agent $(basename "$PWD")" \; \
        set-option -wu -t "$window_id" @code_notify_settle_fp \; \
        set-option -wu -t "$window_id" @code_notify_settle_since 2>/dev/null
    # The settle check rides the agent-exit sweep; make sure it is ticking
    # even when PID resolution failed and nothing else armed it.
    tmux_agent_exit_schedule_sweep
    return 0
}

tmux_running_settle_disarm() {
    local window_id="$1"
    tmux set-option -wu -t "$window_id" @code_notify_settle_pane 2>/dev/null
    tmux set-option -wu -t "$window_id" @code_notify_settle_ctx 2>/dev/null
    tmux set-option -wu -t "$window_id" @code_notify_settle_fp 2>/dev/null
    tmux set-option -wu -t "$window_id" @code_notify_settle_since 2>/dev/null
    tmux set-option -wu -t "$window_id" @code_notify_settle_badge_only 2>/dev/null
}

# True when permission_prompt alerts are enabled — same notify-types file and
# default (idle_prompt only, so approval alerts off) as the notifier's own
# check. The approval-dialog watch bypasses hook installation, so like the
# idle nudge it must consult the alert types itself: at arm time to avoid
# pointless pane captures, and again at delivery so disabling the alert
# mid-watch still silences an already-armed notification.
tmux_permission_prompt_enabled() {
    local types_file="$HOME/.claude/notifications/notify-types"
    local current="idle_prompt"
    [[ -f "$types_file" ]] && current="$(cat "$types_file" 2>/dev/null)"
    [[ "$current" == *permission_prompt* ]]
}

# Arm (or clear) the approval-dialog watch on a window whose turn just
# started (see TMUX_DIALOG_WATCH_AGENTS). Records the pane to observe plus
# the agent/project identity the eventual synthetic notification needs —
# none of which the sweep process can reconstruct. Project is best-effort
# the same way the settle context is: hooks run with the agent's working
# directory as cwd. Agent first, project last, so embedded spaces survive
# the positional parse.
#
# Deliberately not disarmed by stop/pause: the context is only acted on
# while the running marker is fresh, so it stays armed across an approval
# pause and its poll-driven resume — Antigravity skips tmux_running_start
# for the rest of the turn (see agy_maybe_start_running), so a stop-time
# disarm would blind the watch to every approval after the first — and it
# simply goes inert when the turn ends. A non-watched agent claiming the
# window clears the leftover context here, so its dialogs are never watched
# under a stale identity; the agent-exit cleanup drops it with the rest of
# the window state.
tmux_running_dialog_arm() {
    local window_id="$1" pane_id="$2"
    local agent="${CODE_NOTIFY_TMUX_AGENT_NAME:-}"
    local pane_re='^%[0-9]+$'
    # A fresh turn never inherits the previous turn's sighting epoch. Those
    # two clears go out in the same tmux call as the context write below.
    local -a clear_epochs=(set-option -wu -t "$window_id" @code_notify_dialog_since \;
        set-option -wu -t "$window_id" @code_notify_dialog_grace)
    if [[ -z "$agent" ]] || [[ "|$TMUX_DIALOG_WATCH_AGENTS|" != *"|$agent|"* ]] ||
        [[ ! "${TMUX_DIALOG_NOTIFY_SECONDS:-0}" =~ ^[0-9]+$ ]] ||
        (( TMUX_DIALOG_NOTIFY_SECONDS <= 0 )) ||
        [[ ! "$pane_id" =~ $pane_re ]] ||
        ! tmux_permission_prompt_enabled; then
        tmux "${clear_epochs[@]}" \; set-option -wu -t "$window_id" @code_notify_dialog_ctx 2>/dev/null
        return 0
    fi
    # The agent-exit sweep reads this option as one field of a "|"-separated
    # row, so a "|" in the directory name would shift every later field and
    # the dialog countdown would never mature. Only this stored copy is
    # changed; the project itself keeps its name everywhere else.
    local project
    project="$(basename "$PWD")"
    tmux "${clear_epochs[@]}" \; set-option -w -t "$window_id" @code_notify_dialog_ctx \
        "$pane_id $agent ${project//|/_}" 2>/dev/null
    # The watch rides the agent-exit sweep; make sure it is ticking even
    # when PID resolution failed and nothing else armed it.
    tmux_agent_exit_schedule_sweep
    return 0
}

tmux_running_dialog_disarm() {
    local window_id="$1"
    tmux set-option -wu -t "$window_id" @code_notify_dialog_ctx 2>/dev/null
    tmux set-option -wu -t "$window_id" @code_notify_dialog_since 2>/dev/null
    tmux set-option -wu -t "$window_id" @code_notify_dialog_grace 2>/dev/null
}

# Arm the interrupt watch on a window whose agent (per
# TMUX_INTERRUPT_WATCH_AGENTS) can end a turn with Escape and no hook. The pane
# is what gets observed; unlike the settle and dialog watches this one notifies
# nothing, so it needs no agent/project context to reconstruct an event from.
#
# CODE_NOTIFY_TMUX_RUNNING_MARKERFILE (optional) is a caller-side "indicator is
# already lit" cache that must die with the indicator. Antigravity sets it: it
# has no UserPromptSubmit, so its PreInvocation is the only thing that lights
# the marker, and it skips the tmux call whenever that file looks fresh. This
# watch retires an indicator far sooner than the TTL those files were sized
# for, so the teardown unlinks the file and the next turn re-arms normally.
tmux_running_interrupt_arm() {
    local window_id="$1" pane_id="$2"
    local agent="${CODE_NOTIFY_TMUX_AGENT_NAME:-}"
    local markerfile="${CODE_NOTIFY_TMUX_RUNNING_MARKERFILE:-}"
    local pane_re='^%[0-9]+$'
    # A fresh turn never inherits the previous turn's stillness countdown.
    # Batch the native interrupt identity with the pane watch updates. It
    # survives input pauses and is replaced on every fresh turn.
    local -a ops=(set-option -wu -t "$window_id" @code_notify_interrupt_fp \;
        set-option -wu -t "$window_id" @code_notify_interrupt_since \;)
    if [[ "$agent" == codex && -n "${3:-}" ]]; then
        ops+=(set-option -w -t "$window_id" @code_notify_codex_turn "$pane_id:$3" \;)
    elif [[ "$agent" != codex || "${4:-}" != resume ]]; then
        # A hook resume re-arms the watch within the same Codex turn.
        # Fresh starts without a key must discard any previous owner.
        ops+=(set-option -wu -t "$window_id" @code_notify_codex_turn \;)
    fi
    if [[ -n "$markerfile" ]]; then
        ops+=(set-option -w -t "$window_id" @code_notify_interrupt_markerfile "$markerfile" \;)
    else
        ops+=(set-option -wu -t "$window_id" @code_notify_interrupt_markerfile \;)
    fi
    if [[ -z "$agent" ]] || [[ "|$TMUX_INTERRUPT_WATCH_AGENTS|" != *"|$agent|"* ]] ||
        [[ -z "$TMUX_INTERRUPT_MARKERS" ]] ||
        [[ ! "${TMUX_INTERRUPT_SECONDS:-0}" =~ ^[0-9]+$ ]] ||
        (( TMUX_INTERRUPT_SECONDS <= 0 )) ||
        [[ ! "$pane_id" =~ $pane_re ]]; then
        tmux "${ops[@]}" set-option -wu -t "$window_id" @code_notify_interrupt_pane 2>/dev/null
        return 0
    fi
    tmux "${ops[@]}" set-option -w -t "$window_id" @code_notify_interrupt_pane "$pane_id" 2>/dev/null
    # The watch rides the agent-exit sweep; make sure it is ticking even when
    # PID resolution failed and nothing else armed it.
    tmux_agent_exit_schedule_sweep
    return 0
}

tmux_running_interrupt_disarm() {
    local window_id="$1"
    tmux set-option -wu -t "$window_id" @code_notify_interrupt_pane 2>/dev/null
    tmux set-option -wu -t "$window_id" @code_notify_interrupt_fp 2>/dev/null
    tmux set-option -wu -t "$window_id" @code_notify_interrupt_since 2>/dev/null
    tmux set-option -wu -t "$window_id" @code_notify_interrupt_markerfile 2>/dev/null
}

# Drop the caller-side "already lit" cache recorded at arm time, so the agent's
# next turn lights the indicator again instead of trusting a file that outlived
# the marker it described. Constrained to the notification state directory: the
# path comes from a tmux option, and a teardown has no business unlinking
# anything outside it.
tmux_running_interrupt_markerfile_clear() {
    local window_id="$1" markerfile
    markerfile=$(tmux show-options -wqv -t "$window_id" @code_notify_interrupt_markerfile 2>/dev/null)
    [[ -n "$markerfile" ]] || return 0
    [[ "$markerfile" == "$HOME/.claude/notifications/"*.running ]] || return 0
    [[ "$markerfile" != *..* ]] || return 0
    rm -f "$markerfile" 2>/dev/null || true
    return 0
}

# "1" when a captured pane carries the agent's interrupt line.
tmux_interrupt_flag() {
    local content="$1"
    # -e guards patterns that begin with "-" (a user-supplied override) from
    # being parsed as grep options.
    if [[ -n "$TMUX_INTERRUPT_MARKERS" ]] &&
        printf '%s\n' "$content" | grep -qE -e "$TMUX_INTERRUPT_MARKERS" 2>/dev/null; then
        printf '1'
        return
    fi
    printf '0'
}

# "1" when a captured pane still shows a live turn's working line (see
# TMUX_BUSY_MARKERS). Unlike the interrupt and dialog flags this is a veto, not
# a trigger, so an empty pattern set answers 0 — no pattern means no veto.
tmux_busy_flag() {
    local content="$1"
    # -e guards patterns that begin with "-" (a user-supplied override) from
    # being parsed as grep options.
    if [[ -n "$TMUX_BUSY_MARKERS" ]] &&
        printf '%s\n' "$content" | grep -qE -e "$TMUX_BUSY_MARKERS" 2>/dev/null; then
        printf '1'
        return
    fi
    printf '0'
}

# True when idle_prompt alerts are enabled — same notify-types file config.sh
# writes (normalized, pipe-separated; an absent file means the default, which
# is idle_prompt only). The synthetic idle nudge bypasses hook installation,
# so unlike Claude's native reminder it must consult the alert types itself:
# checked at arm time to avoid pointless watches, and again at delivery so
# removing idle_prompt mid-watch still silences an already-armed nudge.
tmux_idle_prompt_enabled() {
    local types_file="$HOME/.claude/notifications/notify-types"
    local current="idle_prompt"
    [[ -f "$types_file" ]] && current="$(cat "$types_file" 2>/dev/null)"
    [[ "$current" == *idle_prompt* ]]
}

# Arm the post-completion idle watch (see TMUX_IDLE_AGENTS) on a window whose
# turn just ended. Records everything the eventual synthetic notification
# needs — none of which the sweep process can reconstruct on its own: the
# pane to observe, the settle epoch, the content snapshot, and the agent/project
# identity. cksum emits two whitespace-separated fields (sum and size), so
# the packed layout is "pane epoch sum size state agent project", project last
# so embedded whitespace survives the positional parse. The initial settling
# state absorbs the final repaint that Codex performs after its Stop hook exits;
# once two snapshots match, the watch becomes stable and later repaints cancel
# it. An uncapturable pane
# simply never arms — with the turn over there is no recovery path worth
# keeping open.
tmux_idle_watch_arm() {
    local agent="$1" project="$2" window_id="$3" pane_id="$4" fp
    [[ "${TMUX_IDLE_SECONDS:-0}" =~ ^[0-9]+$ ]] || return 0
    (( TMUX_IDLE_SECONDS > 0 )) || return 0
    [[ -n "$agent" ]] || return 0
    [[ "|$TMUX_IDLE_AGENTS|" == *"|$agent|"* ]] || return 0
    tmux_idle_prompt_enabled || return 0
    local pane_re='^%[0-9]+$'
    [[ "$pane_id" =~ $pane_re ]] || return 0
    fp=$(tmux_resume_poll_fingerprint "$pane_id") || return 0
    [[ -n "$fp" ]] || return 0
    # "|" separates the sweep's fields (see tmux_running_dialog_arm), so it
    # is replaced in this stored copy of the project name.
    tmux set-option -w -t "$window_id" @code_notify_idle_watch \
        "$pane_id $(date +%s) $fp settling $agent ${project//|/_}" 2>/dev/null
    # Rides the agent-exit sweep; make sure it is ticking even though the
    # stop that led here just retired the turn's PID tracking.
    tmux_agent_exit_schedule_sweep
    return 0
}

# Notifier-facing entry: resolve the calling hook's window/pane, then arm.
tmux_idle_watch_arm_current() {
    local agent="$1" project="$2"
    tmux_focus_available || return 0
    local target session_id window_id pane_id
    target=$(tmux_focus_capture_target) || return 0
    read -r session_id window_id pane_id <<< "$target"
    [[ "$window_id" =~ ^@[0-9]+$ ]] || return 0
    tmux_idle_watch_arm "$agent" "$project" "$window_id" "$pane_id"
}

# The settle sweep has already removed the old run before it invokes the
# notifier's synthetic completion. Arm that completion's idle watch only if a
# new prompt has not claimed the window in the meantime. The check and write
# share the transition lock with prompt-submit, so either the watch lands
# first and the new prompt clears it, or the prompt lands first and this skips.
tmux_idle_watch_arm_current_unless_running() {
    local agent="$1" project="$2"
    tmux_focus_available || return 0
    local target session_id window_id pane_id
    target=$(tmux_focus_capture_target) || return 0
    read -r session_id window_id pane_id <<< "$target"
    [[ "$window_id" =~ ^@[0-9]+$ ]] || return 0

    tmux_running_transition_lock_acquire "$window_id" || return 0
    local transition_lock="$TMUX_RUNNING_TRANSITION_LOCKDIR"
    local transition_token="$TMUX_RUNNING_TRANSITION_LOCKTOKEN"
    local since now
    since=$(tmux show-options -wqv -t "$window_id" @code_notify_running 2>/dev/null)
    now=$(date +%s)
    if [[ ! "$since" =~ ^[0-9]+$ ]] || (( now - since >= TMUX_RUNNING_TTL )); then
        tmux_idle_watch_arm "$agent" "$project" "$window_id" "$pane_id"
    fi
    tmux_running_transition_lock_release "$transition_lock" "$transition_token"
    return 0
}

tmux_idle_watch_disarm() {
    tmux set-option -wu -t "$1" @code_notify_idle_watch 2>/dev/null
}

# Gate a detached synthetic notifier run on the state its scheduler validated.
# The sweep checks a window, forks a notifier and disowns it — but a fork is
# not a delivery: a bash startup plus this library's sourcing is easily tens of
# milliseconds, and in that gap the user can answer the dialog and the resume
# poll can light a fresh turn. The child would then drive the full pipeline
# against a run it never observed: its input pause takes the new indicator back
# down and a "needs your approval" toast fires for a dialog already dealt with.
# So the scheduler hands the child what it saw and the child re-checks it here,
# before any state change or delivery.
#
# CODE_NOTIFY_TMUX_GUARD_RUN carries the running epoch, GUARD_GEN the run
# generation beside it (the epoch alone cannot survive two turns in one second,
# which is exactly the interval these hooks fire in). An empty GUARD_RUN means
# the scheduler saw a window with no live run — the post-completion idle nudge,
# whose only requirement is that no turn has claimed the window since. Absent
# GUARD_WINDOW there is no guard: an ordinary hook-driven run always proceeds.
# GUARD_DIALOG_GRACE additionally pins a post-rejection queued-dialog watch to
# the exact grace generation the sweep observed.
tmux_synthetic_guard_ok() {
    local window_id="${CODE_NOTIFY_TMUX_GUARD_WINDOW:-}"
    [[ -n "$window_id" ]] || return 0
    { [[ -n "${TMUX:-}" ]] && command -v tmux &> /dev/null; } || return 0
    [[ "$window_id" =~ ^@[0-9]+$ ]] || return 0
    local want_run="${CODE_NOTIFY_TMUX_GUARD_RUN:-}" run gen now
    local want_dialog_grace="${CODE_NOTIFY_TMUX_GUARD_DIALOG_GRACE:-}" dialog_grace grace_expiry
    if [[ -n "$want_dialog_grace" ]]; then
        dialog_grace=$(tmux show-options -wqv -t "$window_id" \
            @code_notify_dialog_grace 2>/dev/null)
        [[ "$dialog_grace" == "$want_dialog_grace" ]] || return 1
        grace_expiry="${dialog_grace%%,*}"
        now=$(date +%s)
        [[ "$grace_expiry" =~ ^[0-9]+$ ]] && (( now < grace_expiry )) || return 1
    fi
    run=$(tmux show-options -wqv -t "$window_id" @code_notify_running 2>/dev/null)
    if [[ -z "$want_run" ]]; then
        now=$(date +%s)
        [[ "$run" =~ ^[0-9]+$ ]] && (( now - run < TMUX_RUNNING_TTL )) && return 1
        return 0
    fi
    [[ "$run" == "$want_run" ]] || return 1
    gen=$(tmux show-options -wqv -t "$window_id" @code_notify_run_gen 2>/dev/null)
    [[ "$gen" == "${CODE_NOTIFY_TMUX_GUARD_GEN:-}" ]]
}

# The same comparison, made while the caller holds the window's transition
# lock. The start-up call above is only a filter: a whole notifier run —
# config, snooze, rate limiting, sound resolution — happens between it and the
# state change it is meant to protect, and the user can answer the dialog in
# any of those milliseconds. Re-asking here is what makes it a check-and-act
# pair: nothing can move between this answer and the mutation that follows.
#
# Only meaningful BEFORE the guarded run is consumed. Once the stop has cleared
# the marker the guard necessarily fails, so paths that continue past their own
# teardown (the pause metadata below) must fall back to the ordinary
# "did someone else claim this window" test instead of re-asking this.
tmux_running_guard_admits_locked() {
    local window_id="$1"
    [[ -n "${CODE_NOTIFY_TMUX_GUARD_WINDOW:-}" ]] || return 0
    # The pane this child inherited now lives in a different window than the
    # sweep validated, so nothing here is the run it was scheduled against.
    # Fail closed: a dropped synthetic alert beats one aimed at a stranger.
    [[ "$CODE_NOTIFY_TMUX_GUARD_WINDOW" == "$window_id" ]] || return 1
    tmux_synthetic_guard_ok
}

# Deliver the synthetic idle reminder through the real notifier so it
# inherits the whole idle_prompt pipeline — the 🥱 title and badge, sounds,
# per-subtype rate limiting, snooze, and the kill switch. Unlike a native
# waiting event, this watch has already proved the pane remained untouched for
# the full idle window, so force the badge to apply even if that tmux window is
# still marked visible: 🥱 must replace the earlier 🟢. TMUX_PANE targets the
# watched pane; detached delivery keeps a persistent alert from blocking the
# sweep tick. CODE_NOTIFY_NOTIFIER_PATH exists for tests to substitute a stub.
# $4 (the watched window) arms the overtake guard in the detached child: the
# turn is over, so any run claiming the window between this fork and delivery
# means the user is back and the nudge is moot.
tmux_idle_watch_notify() {
    local pane_id="$1" agent="$2" project="$3" window_id="${4:-}" notifier
    tmux_idle_prompt_enabled || return 0
    notifier="${CODE_NOTIFY_NOTIFIER_PATH:-${TMUX_BADGE_LIB_PATH%/*}/../core/notifier.sh}"
    [[ -f "$notifier" ]] || return 0
    # CLAUDE_HOOK_TYPE='' : an inherited hook type (Antigravity exports one)
    # would override this child's argv in the notifier. Empty reads as unset
    # there, without the extra fork of `env -u`. Same at every synthetic
    # notifier launch below.
    ( printf '%s' '{"type":"idle_prompt"}' \
        | CLAUDE_HOOK_TYPE='' CODE_NOTIFY_TMUX_BADGE_VISIBLE=true TMUX_PANE="$pane_id" \
          CODE_NOTIFY_TMUX_GUARD_WINDOW="$window_id" \
          bash "$notifier" notification "$agent" "$project" ) >/dev/null 2>&1 &
    disown 2>/dev/null || true
    return 0
}

# Deliver the synthetic approval alert through the real notifier so it
# inherits the whole permission_prompt pipeline — the waiting badge, sounds,
# snooze, the kill switch, and the input pause with its resume poll (which
# shares the dialog patterns that detected this prompt, so the running
# indicator comes back once the user answers and the agent repaints).
# TMUX_PANE targets the watched pane; detached delivery keeps a persistent
# alert from blocking the sweep tick. CODE_NOTIFY_NOTIFIER_PATH exists for
# tests to substitute a stub.
# $4-$7 (window, running epoch, run generation, optional post-cancel dialog
# grace token) arm the overtake guard in the detached child: answering the
# dialog resumes the turn through the poll, and that resumed run must not be
# torn down by an alert for the dialog it just retired. The grace token covers
# a queued Antigravity ask that appears after the preceding ask was rejected,
# when there is deliberately no running epoch to validate.
tmux_dialog_watch_notify() {
    local pane_id="$1" agent="$2" project="$3" notifier
    local window_id="${4:-}" run="${5:-}" gen="${6:-}" dialog_grace="${7:-}"
    tmux_permission_prompt_enabled || return 0
    notifier="${CODE_NOTIFY_NOTIFIER_PATH:-${TMUX_BADGE_LIB_PATH%/*}/../core/notifier.sh}"
    [[ -f "$notifier" ]] || return 0
    ( printf '%s' '{"type":"permission_prompt"}' \
        | CLAUDE_HOOK_TYPE='' TMUX_PANE="$pane_id" CODE_NOTIFY_TMUX_GUARD_WINDOW="$window_id" \
          CODE_NOTIFY_TMUX_GUARD_RUN="$run" CODE_NOTIFY_TMUX_GUARD_GEN="$gen" \
          CODE_NOTIFY_TMUX_GUARD_DIALOG_GRACE="$dialog_grace" \
          bash "$notifier" notification "$agent" "$project" ) >/dev/null 2>&1 &
    disown 2>/dev/null || true
    return 0
}

# Whether a predicted approval may be confirmed on the pane instead of alerted
# at once (see TMUX_DIALOG_FAST_POLL_SECONDS). Deferring is only safe while
# the sweep's dialog watch stands behind the poll, so every condition that
# watch needs to arm and tick is required here: inside tmux, the running
# indicator enabled (its start is what arms the watch), the agent listed in
# TMUX_DIALOG_WATCH_AGENTS, and a non-zero watch threshold and sweep interval.
# No tmux round trip — this runs in the hook before anything is decided.
tmux_dialog_fast_poll_eligible() {
    local agent="${CODE_NOTIFY_TMUX_AGENT_NAME:-}"
    tmux_focus_available || return 1
    tmux_running_enabled || return 1
    [[ "${TMUX_DIALOG_FAST_POLL_SECONDS:-0}" =~ ^[0-9]+$ ]] || return 1
    (( TMUX_DIALOG_FAST_POLL_SECONDS > 0 )) || return 1
    [[ "${TMUX_DIALOG_FAST_POLL_INTERVAL:-}" =~ ^([0-9]+|[0-9]*\.[0-9]+)$ ]] || return 1
    [[ -n "$agent" ]] && [[ "|$TMUX_DIALOG_WATCH_AGENTS|" == *"|$agent|"* ]] || return 1
    [[ "${TMUX_DIALOG_NOTIFY_SECONDS:-0}" =~ ^[0-9]+$ ]] || return 1
    (( TMUX_DIALOG_NOTIFY_SECONDS > 0 )) || return 1
    [[ "${TMUX_AGENT_EXIT_POLL_SECONDS:-0}" =~ ^[0-9]+$ ]] || return 1
    (( TMUX_AGENT_EXIT_POLL_SECONDS > 0 )) || return 1
    return 0
}

# Where the caller's window stands on an earlier input pause, for a hook that
# is about to defer a predicted approval to the fast poll. Prints one of:
#   none     - no pause is pending, or a run is live again: nothing to settle
#   waiting  - paused with the dialog still rendered. An agent that dispatches
#              several tool calls at once fires all their hooks while the
#              first dialog is up; such a hook has nothing to add, and
#              lighting the running indicator for it would strobe the window
#              between spinner and waiting badge.
#   answered - paused, but the dialog is gone: the user has answered and the
#              agent is issuing tool calls again, only the resume poll has not
#              caught up yet. The caller relights the run itself; the poll
#              cannot start on a paused window.
#   unknown  - paused and undecidable. Either the pane cannot be judged
#              (copy-mode shows the scrolled view, or the capture failed), or
#              the pause is under two seconds old with no dialog rendered —
#              which is also what a pause looks like before its own dialog
#              has painted, since the hook that raises it runs first. The
#              caller alerts at once.
# The capture is paid only for a window that is actually paused.
tmux_dialog_pause_state() {
    local state pending run now content
    if ! tmux_focus_available ||
        ! state=$(tmux display-message -p -t "$TMUX_PANE" \
            '#{@code_notify_resume_pending}|#{@code_notify_running}' 2>/dev/null); then
        printf 'none'
        return 0
    fi
    IFS='|' read -r pending run <<< "$state"
    now=$(date +%s)
    if [[ ! "$pending" =~ ^[0-9]+$ ]] ||
        { [[ "$run" =~ ^[0-9]+$ ]] && (( now - run < TMUX_RUNNING_TTL )); }; then
        printf 'none'
        return 0
    fi
    if tmux_pane_in_copy_mode "$TMUX_PANE" ||
        ! content=$(tmux capture-pane -p -t "$TMUX_PANE" 2>/dev/null); then
        printf 'unknown'
    elif [[ "$(tmux_resume_poll_dialog_flag "$content")" == "1" ]]; then
        printf 'waiting'
    elif (( now - pending >= 2 )); then
        printf 'answered'
    else
        printf 'unknown'
    fi
    return 0
}

# Start the fast confirmation poll for the caller's window (see
# TMUX_DIALOG_FAST_POLL_SECONDS). Call after the running indicator is up.
# Returns 1 — the caller must then alert at once, as if the poll did not
# exist — unless the window has a live run with the dialog watch armed on it:
# that watch is the poll's backstop, and its recorded pane/agent/project is
# the identity the alert is delivered under. The run epoch and generation read
# here travel into the alert's overtake guard, so a poll that outlives its
# turn can neither pause a successor nor alert twice with the sweep.
#
# One poll per window: each start writes a fresh token to
# @code_notify_dialog_poll and a poll that no longer finds its own token
# exits, so calls dispatched back to back share the newest poll's window
# rather than stacking captures.
tmux_dialog_fast_poll_start() {
    tmux_focus_available || return 1
    local state window_id run gen ctx now dpane dagent dproject token
    state=$(tmux display-message -p -t "$TMUX_PANE" \
        '#{window_id}|#{@code_notify_running}|#{@code_notify_run_gen}|#{@code_notify_dialog_ctx}' \
        2>/dev/null) || return 1
    # The context comes last: it ends in a directory name, which may itself
    # contain the separator.
    IFS='|' read -r window_id run gen ctx <<< "$state"
    [[ "$window_id" =~ ^@[0-9]+$ ]] || return 1
    now=$(date +%s)
    [[ "$run" =~ ^[0-9]+$ ]] && (( now - run < TMUX_RUNNING_TTL )) || return 1
    read -r dpane dagent dproject <<< "$ctx"
    [[ "$dpane" =~ ^%[0-9]+$ ]] && [[ -n "$dagent" ]] || return 1
    token="$now.$$.$RANDOM"
    tmux set-option -w -t "$window_id" @code_notify_dialog_poll "$token" 2>/dev/null || return 1
    ( tmux_dialog_fast_poll_run "$window_id" "$dpane" "$dagent" "$dproject" \
        "$run" "$gen" "$token" ) >/dev/null 2>&1 &
    disown 2>/dev/null || true
    return 0
}

# Body of the fast confirmation poll. Each round re-reads the window in one
# round trip and stops silently once the poll is no longer the one to answer
# for it: a newer poll took the token, the run it was started under ended,
# paused or was replaced, or the pane left the window. A pane in copy-mode is
# skipped rather than judged — its capture is the scrolled view, where an
# answered dialog can scroll in and a live one scroll out. A sighting is
# delivered through tmux_dialog_watch_notify, the sweep watch's own path, so
# the alert, its input pause and the duplicate protection are the same.
tmux_dialog_fast_poll_run() {
    local window_id="$1" pane_id="$2" agent="$3" project="$4"
    local run="$5" gen="$6" token="$7"
    local started="$SECONDS" state cur_window in_mode cur_run cur_gen cur_token content
    while (( SECONDS - started < TMUX_DIALOG_FAST_POLL_SECONDS )); do
        sleep "$TMUX_DIALOG_FAST_POLL_INTERVAL" 2>/dev/null || return 0
        state=$(tmux display-message -p -t "$pane_id" \
            '#{window_id}|#{pane_in_mode}|#{@code_notify_running}|#{@code_notify_run_gen}|#{@code_notify_dialog_poll}' \
            2>/dev/null) || return 0
        IFS='|' read -r cur_window in_mode cur_run cur_gen cur_token <<< "$state"
        [[ "$cur_window" == "$window_id" ]] && [[ "$cur_token" == "$token" ]] &&
            [[ "$cur_run" == "$run" ]] && [[ "$cur_gen" == "$gen" ]] || return 0
        [[ "$in_mode" == "1" ]] && continue
        content=$(tmux capture-pane -p -t "$pane_id" 2>/dev/null) || continue
        if [[ "$(tmux_resume_poll_dialog_flag "$content")" == "1" ]]; then
            tmux set-option -wu -t "$window_id" @code_notify_dialog_poll 2>/dev/null
            tmux_dialog_watch_notify "$pane_id" "$agent" "$project" \
                "$window_id" "$run" "$gen"
            return 0
        fi
    done
    cur_token=$(tmux show-options -wqv -t "$window_id" @code_notify_dialog_poll 2>/dev/null)
    if [[ "$cur_token" == "$token" ]]; then
        tmux set-option -wu -t "$window_id" @code_notify_dialog_poll 2>/dev/null
    fi
    return 0
}

# Deliver a completion for a turn that ended without its native stop hook
# (currently Codex /review). The sweep removes the running state first, then
# calls this synchronously so the normal stop pipeline can apply the 🟢 badge,
# send the completion toast, and arm the later idle reminder before the sweep
# decides whether another tick is needed. TMUX_PANE restores the originating
# context because a tmux run-shell timer has no pane of its own.
#
# Pass "1" as $4 when the watch was badge-only (a queued-prompt preserve, see
# tmux_running_settle_arm): that turn's Stop already delivered the toast, so
# the synthetic run applies only the badge and idle watch it withheld.
tmux_settle_watch_notify() {
    local pane_id="$1" agent="$2" project="$3" badge_only="${4:-}" notifier
    notifier="${CODE_NOTIFY_NOTIFIER_PATH:-${TMUX_BADGE_LIB_PATH%/*}/../core/notifier.sh}"
    [[ -f "$notifier" ]] || return 1
    if [[ "$badge_only" == "1" ]]; then
        CLAUDE_HOOK_TYPE='' CODE_NOTIFY_BADGE_ONLY=1 CODE_NOTIFY_TMUX_STOP_ALREADY_APPLIED=1 \
            TMUX_PANE="$pane_id" \
            bash "$notifier" stop "$agent" "$project" >/dev/null 2>&1
    else
        CLAUDE_HOOK_TYPE='' CODE_NOTIFY_TMUX_STOP_ALREADY_APPLIED=1 TMUX_PANE="$pane_id" \
            bash "$notifier" stop "$agent" "$project" >/dev/null 2>&1
    fi
}

# Ownership token for the repeating one-shot timer chains below. Each
# registration mints a fresh token, stores it in the chain's pending flag,
# and embeds it in the timer payload; at fire time the payload exits unless
# the flag still names it EXACTLY. So when a scheduling race produces two
# pending timers, only the one whose registration wrote the flag last
# survives its firing and the stray collapses instead of persisting as a
# parallel chain. An empty flag is also lost ownership, not a free pass: it
# means the owner already fired (consuming the flag) and its sweep covers
# this tick, so a stale twin firing into that window would otherwise sweep
# the same idle/settle state concurrently and deliver the very duplicate
# notification the token exists to prevent. A flag lost abnormally just ends
# the chain; the next hook event sees it empty and schedules a fresh one.
#
# Registration order matters: the flag is written BEFORE the timer is armed.
# Armed-first, a scheduler descheduled (or suspended) past the timer delay
# would let the payload fire against a still-empty flag and exit; the late
# flag write would then park an ownerless token that reads as "pending"
# forever, wedging the chain until the tmux server restarts. Claimed-first,
# the worst remaining case is a process dying in the instant between claim
# and arm — and if arming fails outright, the claim is rolled back so the
# chain degrades instead of jamming. The rollback clears the flag only while
# it still holds OUR token: a racer that overwrote the claim and armed
# successfully owns the chain now, and blindly unsetting would strand its
# timer against an empty flag (the guard would exit it without sweeping).
# That compare-and-clear runs server-side as one command (if-shell -F with a
# #{==:} format condition) — the tmux server serializes client commands, so
# a competing claim cannot land between the comparison and the unset the way
# it could between a client-side show-options and set-option pair. Tokens
# are digits and dots only, so embedding one in the format is expansion-safe.
#
# Returns the token in TMUX_TIMER_CHAIN_TOKEN (an out-param, not a setting):
# re-arms run on every poll tick, so minting must not fork — no command
# substitution, no external date. Uniqueness only has to tell apart nearby
# competing registrations; the PID plus two RANDOM draws is ample, and a
# collision merely leaves one duplicate tick uncollapsed.
tmux_timer_chain_token() {
    TMUX_TIMER_CHAIN_TOKEN="$$.$RANDOM.$RANDOM"
}

# One short tmux-server timer checks tracked agent PIDs. Repeating one-shots
# avoid a resident daemon and stop automatically when the last marker clears.
#
# The pending flag holds a chain-ownership token (see tmux_timer_chain_token),
# and the fired payload runs the sweep only while it still owns the flag.
# The pending check alone cannot prevent stacked timers: two hook processes
# can both read an empty flag before either writes it, and with the old
# unconditional payload each stray timer resurvived its own firing (clear
# flag, sweep, reschedule at sweep end) — duplicate chains persisted forever,
# and every expiry they raced on delivered the same idle/settle notification
# two or three times. With the token, whichever chain wrote the flag last
# survives and every other timer exits at fire time without sweeping.
tmux_agent_exit_schedule_sweep() {
    [[ "${TMUX_AGENT_EXIT_POLL_SECONDS:-0}" =~ ^[0-9]+$ ]] || return 0
    (( TMUX_AGENT_EXIT_POLL_SECONDS > 0 )) || return 0
    [[ -n "$TMUX_BADGE_LIB_PATH" ]] && [[ -f "$TMUX_BADGE_LIB_PATH" ]] || return 0
    local pending tmux_bin socket_path token q_lib q_tmux q_socket q_env q_poll q_token inner
    pending=$(tmux show-options -gqv @code_notify_agent_exit_sweep_scheduled 2>/dev/null)
    [[ -z "$pending" ]] || return 0
    tmux_bin=$(command -v tmux) || return 0
    socket_path="${TMUX%%,*}"
    [[ -n "$socket_path" ]] || return 0
    tmux_timer_chain_token
    token="$TMUX_TIMER_CHAIN_TOKEN"
    q_lib=$(tmux_focus_shell_quote "$TMUX_BADGE_LIB_PATH")
    q_tmux=$(tmux_focus_shell_quote "$tmux_bin")
    q_socket=$(tmux_focus_shell_quote "$socket_path")
    q_env=$(tmux_focus_shell_quote "$TMUX")
    q_token=$(tmux_focus_shell_quote "$token")
    # Pass the interval through like the TTL sweep passes the TTL: the timer's
    # fresh process would otherwise fall back to the default, so a custom
    # interval would only survive the first firing. The settle and idle
    # thresholds and the idle-agent allowlist ride along for the same reason
    # (the settle-to-idle handoff arms inside the fired process, so a session
    # that excluded an agent must stay excluded there too), plus the notifier
    # override so tests exercising the fired payload keep their stub (empty
    # behaves as unset).
    q_poll=$(tmux_focus_shell_quote "$TMUX_AGENT_EXIT_POLL_SECONDS")
    local q_settle q_preserve q_idle q_idle_agents q_notifier
    local q_dialog_secs q_dialog_agents q_dialog_markers q_dialog_options
    local q_cancel_markers q_cancel_agents
    q_settle=$(tmux_focus_shell_quote "$TMUX_SETTLE_SECONDS")
    q_preserve=$(tmux_focus_shell_quote "$TMUX_PRESERVE_SETTLE_SECONDS")
    q_idle=$(tmux_focus_shell_quote "$TMUX_IDLE_SECONDS")
    q_idle_agents=$(tmux_focus_shell_quote "$TMUX_IDLE_AGENTS")
    q_notifier=$(tmux_focus_shell_quote "${CODE_NOTIFY_NOTIFIER_PATH:-}")
    # The dialog-watch settings ride along too: the fired sweep evaluates
    # sightings and the dialog patterns itself, so a session that tuned the
    # threshold or the marker set must keep it across the process boundary.
    q_dialog_secs=$(tmux_focus_shell_quote "$TMUX_DIALOG_NOTIFY_SECONDS")
    q_dialog_agents=$(tmux_focus_shell_quote "$TMUX_DIALOG_WATCH_AGENTS")
    q_dialog_markers=$(tmux_focus_shell_quote "$TMUX_DIALOG_MARKERS")
    q_dialog_options=$(tmux_focus_shell_quote "$TMUX_DIALOG_OPTIONS")
    q_cancel_markers=$(tmux_focus_shell_quote "$TMUX_DIALOG_CANCEL_MARKERS")
    q_cancel_agents=$(tmux_focus_shell_quote "$TMUX_DIALOG_CANCEL_AGENTS")
    # Same for the interrupt watch: the fired sweep matches the marker and
    # measures the stillness window itself.
    local q_int_secs q_int_agents q_int_markers q_int_quiet q_busy_markers
    q_int_secs=$(tmux_focus_shell_quote "$TMUX_INTERRUPT_SECONDS")
    q_int_agents=$(tmux_focus_shell_quote "$TMUX_INTERRUPT_WATCH_AGENTS")
    q_int_markers=$(tmux_focus_shell_quote "$TMUX_INTERRUPT_MARKERS")
    q_int_quiet=$(tmux_focus_shell_quote "$TMUX_INTERRUPT_QUIET_SECONDS")
    q_busy_markers=$(tmux_focus_shell_quote "$TMUX_BUSY_MARKERS")
    inner="cur=\$($q_tmux -S $q_socket show-options -gqv @code_notify_agent_exit_sweep_scheduled 2>/dev/null); "
    inner+="if [ \"\$cur\" != $q_token ]; then exit 0; fi; "
    inner+="$q_tmux -S $q_socket set-option -gu @code_notify_agent_exit_sweep_scheduled; "
    inner+="if [ -f $q_lib ]; then TMUX=$q_env CODE_NOTIFY_TMUX_AGENT_EXIT_POLL_SECONDS=$q_poll "
    inner+="CODE_NOTIFY_TMUX_SETTLE_SECONDS=$q_settle "
    inner+="CODE_NOTIFY_TMUX_PRESERVE_SETTLE_SECONDS=$q_preserve "
    inner+="CODE_NOTIFY_TMUX_IDLE_SECONDS=$q_idle CODE_NOTIFY_TMUX_IDLE_AGENTS=$q_idle_agents "
    inner+="CODE_NOTIFY_NOTIFIER_PATH=$q_notifier "
    inner+="CODE_NOTIFY_TMUX_DIALOG_NOTIFY_SECONDS=$q_dialog_secs "
    inner+="CODE_NOTIFY_TMUX_DIALOG_WATCH_AGENTS=$q_dialog_agents "
    inner+="CODE_NOTIFY_TMUX_DIALOG_MARKERS=$q_dialog_markers "
    inner+="CODE_NOTIFY_TMUX_DIALOG_OPTIONS=$q_dialog_options "
    inner+="CODE_NOTIFY_TMUX_DIALOG_CANCEL_MARKERS=$q_cancel_markers "
    inner+="CODE_NOTIFY_TMUX_DIALOG_CANCEL_AGENTS=$q_cancel_agents "
    inner+="CODE_NOTIFY_TMUX_INTERRUPT_SECONDS=$q_int_secs "
    inner+="CODE_NOTIFY_TMUX_INTERRUPT_WATCH_AGENTS=$q_int_agents "
    inner+="CODE_NOTIFY_TMUX_INTERRUPT_MARKERS=$q_int_markers "
    inner+="CODE_NOTIFY_TMUX_INTERRUPT_QUIET_SECONDS=$q_int_quiet "
    inner+="CODE_NOTIFY_TMUX_BUSY_MARKERS=$q_busy_markers "
    inner+="bash $q_lib agent-exit-sweep; fi"
    inner="${inner//\#/##}"
    # Claim before arming (see tmux_timer_chain_token); a failed arm rolls
    # back only a claim that is still ours, compared-and-cleared server-side
    # in one command.
    tmux set-option -g @code_notify_agent_exit_sweep_scheduled "$token" 2>/dev/null || return 0
    if ! tmux run-shell -b -d "$TMUX_AGENT_EXIT_POLL_SECONDS" "$inner" 2>/dev/null; then
        tmux if-shell -F "#{==:#{@code_notify_agent_exit_sweep_scheduled},$token}" \
            "set-option -gu @code_notify_agent_exit_sweep_scheduled" 2>/dev/null
    fi
}

tmux_agent_exit_sweep() {
    { [[ -n "${TMUX:-}" ]] && command -v tmux &> /dev/null; } || return 0
    local now window_id pid since gen settle_pane idle_watch resume orig live=0
    local fp_now fp_prev settle_content settle_since settle_ctx settle_badge_only settle_needed mode transition_lock transition_token
    local current_pid current_since current_settle_since current_badge_only current_delegated current_gen
    local ipane isince ifp1 ifp2 istate iagent iproject iwin
    local dialog_ctx dialog_since dialog_grace dialog_active dialog_run dialog_gen
    local dialog_guard_grace dialog_expiry current_dialog_grace
    local dpane dagent dproject dialog_content
    local interrupt_pane interrupt_fp interrupt_since interrupt_content interrupt_needed interrupt_seen delegated
    now=$(date +%s)
    # orig (the badge marker) reads last: it is the only field that may embed
    # "|" (a window name), and read folds any remainder into the final var.
    while IFS='|' read -r window_id pid since gen settle_pane idle_watch resume dialog_ctx dialog_since dialog_grace interrupt_pane interrupt_fp interrupt_since delegated settle_badge_only orig; do
        [[ "$window_id" =~ ^@[0-9]+$ ]] || continue
        # list-windows emits every window, with empty fields when the options
        # are unset. Windows that are neither PID-tracked nor settle-watched
        # are strictly out of scope — their badges (e.g. an agy StopFinal
        # completion, whose disowned watcher can never resolve an agent pid)
        # live by the normal glance/engage/TTL rules, not by this monitor.
        if [[ "$pid" =~ ^[0-9]+$ ]]; then
            if kill -0 "$pid" 2>/dev/null; then
                if [[ -n "$since$settle_pane$idle_watch$resume$dialog_grace$orig" ]]; then
                    live=1
                else
                    # A live agent but nothing the monitor serves — no badge,
                    # running marker, settle/idle watch, or input pause. A
                    # suppressed terminal event (snoozed or rate-limited stop
                    # in spinner mode) can strand a bare PID like this; retire
                    # it so the sweep stops rescheduling for the rest of a
                    # long-lived agent session. The next hook event re-tracks.
                    tmux_agent_exit_untrack "$window_id"
                fi
            else
                # The associated agent is gone: remove both renderings, any
                # pending input-resume/settle state, and an event badge
                # without disturbing a manual window rename
                # (tmux_badge_clear already preserves one).
                if ! tmux_running_transition_lock_acquire "$window_id"; then
                    live=1
                    continue
                fi
                transition_lock="$TMUX_RUNNING_TRANSITION_LOCKDIR"
                transition_token="$TMUX_RUNNING_TRANSITION_LOCKTOKEN"
                current_pid=$(tmux show-options -wqv -t "$window_id" @code_notify_agent_pid 2>/dev/null)
                if [[ "$current_pid" == "$pid" ]]; then
                    tmux set-option -wu -t "$window_id" @code_notify_running 2>/dev/null
                    tmux_running_gen_clear "$window_id"
                    tmux set-option -wu -t "$window_id" @code_notify_resume_pending \; \
                        set-option -wu -t "$window_id" @code_notify_question 2>/dev/null
                    tmux_resume_flag_clear "$window_id"
                    tmux set-option -wu -t "$window_id" @code_notify_pause_fp 2>/dev/null
                    tmux_running_settle_disarm "$window_id"
                    tmux_idle_watch_disarm "$window_id"
                    tmux_running_dialog_disarm "$window_id"
                    tmux_running_interrupt_markerfile_clear "$window_id"
                    tmux_running_interrupt_disarm "$window_id"
                    tmux_badge_clear_locked "$window_id"
                    tmux_agent_exit_untrack "$window_id"
                else
                    # A fresh hook already associated this window with a new
                    # owner; leave its state intact and keep the sweep alive.
                    live=1
                fi
                tmux_running_transition_lock_release "$transition_lock" "$transition_token"
                continue
            fi
        fi
        # Post-completion idle watch (see TMUX_IDLE_AGENTS): the turn is
        # over, but Codex repaints once more after its Stop hook exits. Follow
        # those final frames until two snapshots match, then start the idle
        # countdown. Once stable, a repaint means the user is already there
        # and disarms silently. A vanished/moved pane, capture failure, or a
        # feature disabled mid-watch also disarms.
        if [[ -n "$idle_watch" ]]; then
            read -r ipane isince ifp1 ifp2 istate iagent iproject <<< "$idle_watch"
            # Watches armed by an older process have no state field. Treat
            # them as stable so an upgrade cannot reinterpret their agent as
            # state or silently lose the pending reminder.
            if [[ "$istate" != "settling" ]] && [[ "$istate" != "stable" ]]; then
                iproject="$iagent${iproject:+ $iproject}"
                iagent="$istate"
                istate="stable"
            fi
            # Owning window resolved once, ahead of both branches, because the
            # copy-mode hold below must not outrank it. This watch is the only
            # one whose fallthrough DISARMS on a mismatch (the dialog watch does
            # nothing there, the interrupt watch only declines to tear down), so
            # a hold that skipped the check would let a pane broken out to
            # another window keep refreshing its former window's watch for as
            # long as it stayed scrolled — a countdown that can no longer be
            # observed, pinning the sweep alive. Reading it once rather than
            # repeating the old inline check in both branches also keeps the
            # tick at its previous cost: one display-message, not two.
            iwin=""
            if [[ "$ipane" =~ ^%[0-9]+$ ]]; then
                # `|| iwin=""` so a vanished pane's non-zero exit cannot trip a
                # caller running under `set -e`; empty simply fails the equality
                # below, which is the disarm this watch already documents.
                iwin=$(tmux display-message -p -t "$ipane" '#{window_id}' 2>/dev/null) || iwin=""
            fi
            if [[ "$ipane" =~ ^%[0-9]+$ ]] && [[ "$isince" =~ ^[0-9]+$ ]] &&
                [[ "${TMUX_IDLE_SECONDS:-0}" =~ ^[0-9]+$ ]] && (( TMUX_IDLE_SECONDS > 0 )) &&
                [[ "$iwin" == "$window_id" ]] &&
                tmux_pane_in_copy_mode "$ipane"; then
                # Copy-mode hands back the scrolled view, not the live screen
                # (see tmux_pane_in_copy_mode), so neither answer this watch
                # reads from a capture means anything here: a frozen scrollback
                # matures the countdown and nudges a user who is demonstrably
                # sitting at the pane, while an actively scrolling one reads as
                # "content changed" and DISARMS a reminder that never comes
                # back. Hold instead — keep the recorded fingerprint and push
                # the countdown's clock forward, so the idle window restarts
                # from the moment the user returns to the live screen. A bare
                # skip would not do: isince is compared against wall-clock now,
                # so the countdown would mature unobserved and fire on the
                # first tick after the excursion.
                tmux set-option -w -t "$window_id" @code_notify_idle_watch \
                    "$ipane $now $ifp1 $ifp2 $istate $iagent $iproject" 2>/dev/null
                live=1
            elif [[ "$ipane" =~ ^%[0-9]+$ ]] && [[ "$isince" =~ ^[0-9]+$ ]] &&
                [[ "${TMUX_IDLE_SECONDS:-0}" =~ ^[0-9]+$ ]] && (( TMUX_IDLE_SECONDS > 0 )) &&
                [[ "$iwin" == "$window_id" ]] &&
                fp_now=$(tmux_resume_poll_fingerprint "$ipane"); then
                if [[ "$istate" == "settling" ]]; then
                    if [[ "$fp_now" == "$ifp1 $ifp2" ]]; then
                        istate="stable"
                    fi
                    tmux set-option -w -t "$window_id" @code_notify_idle_watch \
                        "$ipane $now $fp_now $istate $iagent $iproject" 2>/dev/null
                    live=1
                elif [[ "$fp_now" != "$ifp1 $ifp2" ]]; then
                    tmux_idle_watch_disarm "$window_id"
                elif (( now - isince >= TMUX_IDLE_SECONDS )); then
                    tmux_idle_watch_disarm "$window_id"
                    tmux_idle_watch_notify "$ipane" "$iagent" "$iproject" "$window_id"
                else
                    live=1
                fi
            else
                tmux_idle_watch_disarm "$window_id"
            fi
        fi
        # Approval-dialog watch (see TMUX_DIALOG_WATCH_AGENTS): while a
        # watched agent's running marker is fresh, its hooks announced no
        # pause — yet an approval dialog sitting rendered on the recorded
        # pane means the agent is in fact blocked on the user (a pause the
        # PreToolUse banner could not predict: file-write and subagent
        # approvals appear in no permission list). A rejected Antigravity ask
        # additionally leaves a bounded grace token: parallel queued asks do
        # not call tmux_running_start, so that token keeps this non-rendering
        # watch alive without falsely restoring the running indicator. Record
        # when the dialog
        # was first seen; once it has stayed on screen across ticks spanning
        # TMUX_DIALOG_NOTIFY_SECONDS, deliver one synthetic
        # permission_prompt through the notifier. Its input pause then
        # removes the running marker or post-cancel grace, which gates this
        # branch off (no re-fire while the same dialog waits) and hands resume
        # detection to the poll that pause arms. The dialog vanishing before the
        # threshold means the user was already there — reset silently. Same
        # observability guards as the settle watch: the recorded pane must
        # still belong to this window and must actually capture.
        dialog_active=0
        dialog_run=""
        dialog_gen=""
        dialog_guard_grace=""
        if [[ "$since" =~ ^[0-9]+$ ]] && (( now - since < TMUX_RUNNING_TTL )); then
            dialog_active=1
            dialog_run="$since"
            dialog_gen="$gen"
        elif [[ "$dialog_grace" == *,* ]]; then
            dialog_expiry="${dialog_grace%%,*}"
            if [[ "$dialog_expiry" =~ ^[0-9]+$ ]] && (( now < dialog_expiry )); then
                dialog_active=1
                dialog_guard_grace="$dialog_grace"
            else
                tmux set-option -wu -t "$window_id" @code_notify_dialog_grace 2>/dev/null
                tmux set-option -wu -t "$window_id" @code_notify_dialog_since 2>/dev/null
            fi
        fi
        if [[ -n "$dialog_ctx" ]] && (( dialog_active )) &&
            [[ "${TMUX_DIALOG_NOTIFY_SECONDS:-0}" =~ ^[0-9]+$ ]] &&
            (( TMUX_DIALOG_NOTIFY_SECONDS > 0 )); then
            read -r dpane dagent dproject <<< "$dialog_ctx"
            if [[ "$dpane" =~ ^%[0-9]+$ ]]; then
                live=1
                if tmux_pane_in_copy_mode "$dpane"; then
                    # The capture would be the scrolled view (see
                    # tmux_pane_in_copy_mode), and BOTH branches below would
                    # then act on fiction: an already-answered dialog scrolled
                    # in from history toasts a fake approval request, and — far
                    # worse — a real dialog scrolled out of view reads as
                    # "absent" and the else-branch throws away the countdown
                    # toward a genuine permission_prompt. Missing a
                    # notification that needs the user is this project's most
                    # serious failure, so take neither branch.
                    #
                    # This is the one guarded site that PRESERVES rather than
                    # re-baselines: unlike the interrupt/settle countdowns,
                    # which count toward a teardown, @code_notify_dialog_since
                    # counts toward a notification, so discarding it is itself
                    # the losing move. Nothing can be answered from copy-mode
                    # either, so a dialog that was up before the excursion is
                    # still up after it and its accumulated wait is still true.
                    :
                elif [[ "$(tmux display-message -p -t "$dpane" '#{window_id}' 2>/dev/null)" == "$window_id" ]] &&
                    dialog_content=$(tmux capture-pane -p -t "$dpane" 2>/dev/null); then
                    if [[ "$(tmux_resume_poll_dialog_flag "$dialog_content")" == "1" ]]; then
                        if [[ ! "$dialog_since" =~ ^[0-9]+$ ]]; then
                            tmux set-option -w -t "$window_id" \
                                @code_notify_dialog_since "$now" 2>/dev/null
                        elif (( now - dialog_since >= TMUX_DIALOG_NOTIFY_SECONDS )); then
                            tmux set-option -wu -t "$window_id" \
                                @code_notify_dialog_since 2>/dev/null
                            # A turn transition between the snapshot and now
                            # owns the window's state; a stale sighting must
                            # not toast over it. Both halves are compared
                            # against the SNAPSHOT: re-reading the generation
                            # here and passing that would be circular — a
                            # successor starting in the same second leaves the
                            # epoch matching, and the child would then dutifully
                            # validate the successor's own generation. The
                            # snapshot pair is what the sighting was observed
                            # under, so it is what travels into the child.
                            current_since=$(tmux show-options -wqv -t "$window_id" @code_notify_running 2>/dev/null)
                            current_gen=$(tmux show-options -wqv -t "$window_id" @code_notify_run_gen 2>/dev/null)
                            current_dialog_grace=$(tmux show-options -wqv -t "$window_id" \
                                @code_notify_dialog_grace 2>/dev/null)
                            if [[ -n "$dialog_guard_grace" ]] &&
                                [[ "$current_dialog_grace" == "$dialog_guard_grace" ]] &&
                                { [[ ! "$current_since" =~ ^[0-9]+$ ]] ||
                                  (( now - current_since >= TMUX_RUNNING_TTL )); }; then
                                tmux_dialog_watch_notify "$dpane" "$dagent" "$dproject" \
                                    "$window_id" "" "" "$dialog_guard_grace"
                            elif [[ -z "$dialog_guard_grace" ]] &&
                                [[ "$current_since" == "$dialog_run" ]] &&
                                [[ "$current_gen" == "$dialog_gen" ]]; then
                                tmux_dialog_watch_notify "$dpane" "$dagent" "$dproject" \
                                    "$window_id" "$dialog_run" "$dialog_gen"
                            fi
                        fi
                    elif [[ -n "$dialog_since" ]]; then
                        tmux set-option -wu -t "$window_id" \
                            @code_notify_dialog_since 2>/dev/null
                    fi
                fi
            fi
        fi
        # Interrupt watch (see TMUX_INTERRUPT_WATCH_AGENTS): Escape cancels a
        # turn without firing any hook, so a pane that has stopped repainting is
        # the only evidence the run is over — carrying the agent's own interrupt
        # line (TMUX_INTERRUPT_SECONDS) or, for the cancel paths that leave no
        # text behind, simply quiet for longer
        # (TMUX_INTERRUPT_QUIET_SECONDS). Retire the marker silently — no
        # synthetic event, unlike the settle watch: the user pressed Escape and
        # is right there.
        # Same observability guards as the watches above; the marker epoch is
        # re-read under the transition lock so a turn that started between the
        # snapshot and now keeps its indicator.
        #
        # A delegated parent can leave a quiet pane while its subagent works;
        # pane stillness does not end that session's running indicator.
        # A force-armed settle watch (the queued-prompt preserve, marked
        # badge-only) owns this marker instead: that Stop withheld a terminal
        # badge which only the settle reconcile applies, so a silent teardown
        # here would drop it. Defer — the settle watch retires the same marker
        # a few seconds later. The snapshot below is only a cheap pre-filter;
        # the flag is re-read under the lock, because a preserve landing after
        # the snapshot is invisible to the epoch check (see there).
        if [[ "$interrupt_pane" =~ ^%[0-9]+$ ]] && [[ "$since" =~ ^[0-9]+$ ]] &&
            [[ -z "$delegated" ]] &&
            [[ -z "$settle_badge_only" ]] &&
            (( now - since < TMUX_RUNNING_TTL )) &&
            [[ "${TMUX_INTERRUPT_SECONDS:-0}" =~ ^[0-9]+$ ]] &&
            [[ "${TMUX_INTERRUPT_QUIET_SECONDS:-0}" =~ ^[0-9]+$ ]] &&
            (( TMUX_INTERRUPT_SECONDS > 0 )); then
            live=1
            if tmux_pane_in_copy_mode "$interrupt_pane"; then
                # The confirmed bug this guard exists for. A scrolled capture
                # (see tmux_pane_in_copy_mode) poisons both thresholds at once:
                # scrollback nearly always carries an old "Interrupted"/"Esc to
                # interrupt" row, which arms the 5s marker path, and the live
                # working line the TMUX_BUSY_MARKERS veto depends on has
                # scrolled away with it — so the veto, this watch's entire
                # safety net, evaluates against the wrong pixels. The quiet
                # path is worse still: it needs no scrolled-in text at all,
                # only stillness, and a frozen viewport is still BY
                # CONSTRUCTION. Any 20-second read of the scrollback would
                # therefore retire a live turn's spinner and badge silently,
                # with nothing to re-light them mid-turn.
                #
                # Re-baseline rather than preserve, the inverse of the dialog
                # watch above and the same shape the "nothing to count" branch
                # below already uses: what is being discarded is progress
                # toward a TEARDOWN, so throwing it away costs at most a
                # spinner retired a few seconds late — bounded and
                # self-correcting, since a genuine Escape re-qualifies on the
                # first live capture after the user leaves the mode.
                if [[ -n "$interrupt_since$interrupt_fp" ]]; then
                    tmux set-option -wu -t "$window_id" @code_notify_interrupt_fp 2>/dev/null
                    tmux set-option -wu -t "$window_id" @code_notify_interrupt_since 2>/dev/null
                fi
            elif [[ "$(tmux display-message -p -t "$interrupt_pane" '#{window_id}' 2>/dev/null)" == "$window_id" ]] &&
                interrupt_content=$(tmux capture-pane -p -t "$interrupt_pane" 2>/dev/null); then
                # How long this capture has to hold still before the marker
                # comes down. The agent's own interrupt line is proof the turn
                # ended, so it earns the short threshold. A pane with no such
                # line still earns the long one (see
                # TMUX_INTERRUPT_QUIET_SECONDS — several cancel paths leave no
                # text at all), but only once the capture rules out an approval
                # dialog, which is a pause the notification hooks own. A capture
                # that qualifies under neither threshold falls through to the
                # baseline reset below. Switching thresholds mid-countdown needs
                # no special handling: whatever made a line appear or vanish
                # also moved the fingerprint, so the next tick re-baselines
                # anyway.
                #
                # A working line, frozen or animating (TMUX_BUSY_MARKERS), vetoes
                # BOTH thresholds, not just the quiet one. A pane demonstrably
                # showing work in flight is not a pane whose turn ended, whatever
                # text it also carries — and it can carry a great deal, since the
                # match spans the whole visible pane and the agent's own tool
                # output quotes interrupt lines out of source files.
                #
                # The cost is that a genuine Escape on a pane still displaying a
                # busy-looking row does not retire the marker at
                # TMUX_INTERRUPT_SECONDS; it waits for the next prompt. That is
                # the pre-watch behaviour — bounded by the turn and
                # self-correcting the moment the user types. The inverse error is
                # not: a false teardown blanks a live turn's indicator silently,
                # and nothing re-lights it mid-turn, so the spinner stays dark for
                # an unbounded stretch while the agent works. Same asymmetry
                # TMUX_BUSY_MARKERS is argued from; it governs the marker-text
                # path too, whose false-positive direction is the dangerous one.
                #
                # An approval dialog on screen vetoes both thresholds too. An
                # old interrupt line can stay rendered above a new dialog, and
                # the dialog watch forks its alert on the same tick: a teardown
                # here would retire the run that alert is guarded on, and the
                # approval would never be announced.
                interrupt_needed=0
                interrupt_seen=$(tmux_interrupt_flag "$interrupt_content")
                if [[ "$(tmux_busy_flag "$interrupt_content")" != "1" ]]; then
                    if [[ "$(tmux_resume_poll_dialog_flag "$interrupt_content")" == "1" ]]; then
                        interrupt_needed=0
                    elif [[ "$interrupt_seen" == "1" ]]; then
                        interrupt_needed="$TMUX_INTERRUPT_SECONDS"
                    elif (( TMUX_INTERRUPT_QUIET_SECONDS > 0 )); then
                        interrupt_needed="$TMUX_INTERRUPT_QUIET_SECONDS"
                    fi
                elif [[ "$interrupt_seen" == "1" ]]; then
                    # Vetoed, but the interrupt line is up — so this turn is
                    # over as far as any watch can tell, and the settle watch
                    # below must not be the one to act on it. Settle has no
                    # busy veto of its own and fires on stillness alone, so
                    # falling through to it would reach the user as the
                    # synthetic "Codex is done" completion plus an idle nudge:
                    # precisely what this watch pre-empts settle to suppress
                    # (see TMUX_INTERRUPT_WATCH_AGENTS). Before the veto the
                    # teardown's `continue` kept settle from ever seeing an
                    # interrupted pane; hold its countdown at zero instead.
                    #
                    # Deliberately narrow: only a pane actually showing an
                    # interrupt line. A blanket busy veto on settle would be the
                    # wrong trade — TMUX_BUSY_MARKERS matches ordinary bullet
                    # rows, and a Codex /review whose output happens to contain
                    # one would lose its completion notification altogether,
                    # which is the very hook-less case settle exists to cover.
                    #
                    # Known gap, accepted: this keys on the capture, not the
                    # turn. If the interrupt row later reflows out of the
                    # visible pane while a busy-matching row survives it, the
                    # refresh stops and settle eventually synthesizes after all.
                    # Latching "this turn was interrupted" until the next prompt
                    # would close it, but at a worse price: TMUX_INTERRUPT_MARKERS
                    # also matches a cancelled TOOL call, after which the turn
                    # carries on, so one false or mid-turn match would silently
                    # cost that turn its completion. A spurious toast is bounded,
                    # visible and self-correcting; a swallowed completion leaves
                    # the marker up to the 4h TTL with nothing to tell the user.
                    # Same asymmetry the rest of this watch is built on — so the
                    # gap stays until an interrupt signal narrower than the
                    # marker text (a turn-level one) is available to latch.
                    tmux set-option -w -t "$window_id" \
                        @code_notify_settle_since "$now" 2>/dev/null
                fi
                if (( interrupt_needed > 0 )); then
                    # Snapshot values, not fresh reads: only the arm and this
                    # branch write them, and the marker epoch re-read under the
                    # lock below is what guards the turn-transition race. A
                    # value that went stale mid-sweep costs one re-baseline.
                    fp_now=$(tmux_pane_activity_checksum "$interrupt_content")
                    if [[ "$fp_now" != "$interrupt_fp" ]] || [[ ! "$interrupt_since" =~ ^[0-9]+$ ]]; then
                        # First sighting, or the pane is still moving: re-baseline.
                        tmux set-option -w -t "$window_id" @code_notify_interrupt_fp "$fp_now" 2>/dev/null
                        tmux set-option -w -t "$window_id" @code_notify_interrupt_since "$now" 2>/dev/null
                    elif (( now - interrupt_since >= interrupt_needed )) &&
                        tmux_running_transition_lock_acquire "$window_id"; then
                        transition_lock="$TMUX_RUNNING_TRANSITION_LOCKDIR"
                        transition_token="$TMUX_RUNNING_TRANSITION_LOCKTOKEN"
                        current_since=$(tmux show-options -wqv -t "$window_id" @code_notify_running 2>/dev/null)
                        current_delegated=$(tmux show-options -wqv -t "$window_id" @code_notify_delegated 2>/dev/null)
                        # The epoch alone does not detect a preserve that
                        # landed after the snapshot: tmux_running_stop's
                        # queued-prompt path returns before touching
                        # @code_notify_running, so the epoch is deliberately
                        # unchanged and this check would pass. Re-read the
                        # badge-only flag under the lock, as the settle path
                        # does, or the badge that Stop withheld is lost. The
                        # delegated flag may also have arrived since the
                        # snapshot, so it is re-read before teardown.
                        current_badge_only=$(tmux show-options -wqv -t "$window_id" @code_notify_settle_badge_only 2>/dev/null)
                        if [[ "$current_since" == "$since" ]] && [[ -z "$current_badge_only$current_delegated" ]]; then
                            tmux set-option -wu -t "$window_id" @code_notify_running 2>/dev/null
                            tmux_running_gen_clear "$window_id"
                            tmux_running_settle_disarm "$window_id"
                            tmux_running_dialog_disarm "$window_id"
                            # Before the disarm drops the recorded path.
                            tmux_running_interrupt_markerfile_clear "$window_id"
                            tmux_running_interrupt_disarm "$window_id"
                            mode=$(tmux show-options -wqv -t "$window_id" @code_notify_clear_mode 2>/dev/null)
                            if [[ "$mode" == "running" ]]; then
                                tmux_badge_clear_locked "$window_id"
                            fi
                            tmux_running_transition_lock_release "$transition_lock" "$transition_token"
                            # Dropping the marker does not repaint the status
                            # line by itself, and no badge rename follows this
                            # teardown to force one (see tmux_running_stop).
                            tmux refresh-client -S 2>/dev/null
                            continue
                        fi
                        tmux_running_transition_lock_release "$transition_lock" "$transition_token"
                    fi
                elif [[ -n "$interrupt_since$interrupt_fp" ]]; then
                    # Nothing to count: the turn is visibly alive again (a
                    # working line or an approval dialog is up), or the quiet
                    # path is disabled and the interrupt line went away, the
                    # user having answered the "what instead?" prompt. The next
                    # qualifying capture starts its own countdown.
                    tmux set-option -wu -t "$window_id" @code_notify_interrupt_fp 2>/dev/null
                    tmux set-option -wu -t "$window_id" @code_notify_interrupt_since 2>/dev/null
                fi
            fi
        fi
        # Settle watch (see TMUX_SETTLE_AGENTS): while a watched agent's
        # running marker is fresh, a pane whose rendered content holds still
        # for a full settle window means the turn ended without a hook
        # (Codex /review) — take the marker down. Same observability guards
        # as the resume poll: the recorded pane must still belong to this
        # window and must actually capture; otherwise leave the marker to
        # the PID/TTL paths.
        [[ "$settle_pane" =~ ^%[0-9]+$ ]] || continue
        [[ "$since" =~ ^[0-9]+$ ]] || continue
        (( now - since < TMUX_RUNNING_TTL )) || continue
        live=1
        [[ "$(tmux display-message -p -t "$settle_pane" '#{window_id}' 2>/dev/null)" == "$window_id" ]] || continue
        if tmux_pane_in_copy_mode "$settle_pane"; then
            # A pane parked in a mode is frozen by definition (see
            # tmux_pane_in_copy_mode), and this watch has no busy veto of its
            # own — it fires on stillness alone. So a scrollback read lasting a
            # settle window would declare a running turn finished: fake "agent
            # is done" toast, false completion badge, spinner down, idle watch
            # armed over a turn still in flight.
            #
            # Push the countdown's start to now rather than just skipping the
            # tick: the capture-failure path a line below deliberately leaves
            # settle_since alone, so stillness keeps accruing across ticks it
            # could not observe, and a bare `continue` here would inherit that
            # and let the window mature during the excursion — firing on the
            # first tick after it. The pane's stillness only becomes evidence
            # again once the viewport is live, so the full window restarts then.
            tmux set-option -w -t "$window_id" @code_notify_settle_since "$now" 2>/dev/null
            continue
        fi
        settle_content=$(tmux capture-pane -p -t "$settle_pane" 2>/dev/null) || continue
        fp_now=$(tmux_pane_activity_checksum "$settle_content")
        [[ -n "$fp_now" ]] || continue
        fp_prev=$(tmux show-options -wqv -t "$window_id" @code_notify_settle_fp 2>/dev/null)
        if [[ "$fp_now" != "$fp_prev" ]]; then
            tmux set-option -w -t "$window_id" @code_notify_settle_fp "$fp_now" 2>/dev/null
            tmux set-option -w -t "$window_id" @code_notify_settle_since "$now" 2>/dev/null
            continue
        fi
        settle_since=$(tmux show-options -wqv -t "$window_id" @code_notify_settle_since 2>/dev/null)
        if [[ ! "$settle_since" =~ ^[0-9]+$ ]]; then
            tmux set-option -w -t "$window_id" @code_notify_settle_since "$now" 2>/dev/null
            continue
        fi
        # A badge-only watch (the queued-prompt preserve) reconciles on the
        # shorter window: it only has to see that no successor turn is
        # repainting (see TMUX_PRESERVE_SETTLE_SECONDS).
        settle_needed="$TMUX_SETTLE_SECONDS"
        if [[ -n "$settle_badge_only" ]] &&
            [[ "$TMUX_PRESERVE_SETTLE_SECONDS" =~ ^[0-9]+$ ]] &&
            (( TMUX_PRESERVE_SETTLE_SECONDS < TMUX_SETTLE_SECONDS )); then
            settle_needed="$TMUX_PRESERVE_SETTLE_SECONDS"
        fi
        (( now - settle_since >= settle_needed )) || continue
        # A still pane can be a live successor turn: Claude Code's working line
        # has been seen to stop repainting mid-turn (see
        # TMUX_INTERRUPT_QUIET_SECONDS), and an approval dialog holds still
        # until it is answered. So a badge-only watch does not reconcile while
        # its capture shows either one; the window restarts instead. Checked
        # only once the window has matured, so ordinary ticks pay nothing.
        #
        # Badge-only watches alone: their completion alert already went out,
        # so a row that merely looks busy costs a late badge. On the allowlist
        # watch the same row would cost a Codex /review its completion alert.
        if [[ -n "$settle_badge_only" ]] &&
            { [[ "$(tmux_busy_flag "$settle_content")" == "1" ]] ||
                [[ "$(tmux_resume_poll_dialog_flag "$settle_content")" == "1" ]]; }; then
            tmux set-option -w -t "$window_id" @code_notify_settle_since "$now" 2>/dev/null
            continue
        fi
        # Settled: the agent is idle. Mirror tmux_running_stop for this
        # window — drop the marker, clear the running rename (an event badge
        # that replaced it is left alone), and stop tracking; the next hook
        # event re-arms everything.
        if ! tmux_running_transition_lock_acquire "$window_id"; then
            live=1
            continue
        fi
        transition_lock="$TMUX_RUNNING_TRANSITION_LOCKDIR"
        transition_token="$TMUX_RUNNING_TRANSITION_LOCKTOKEN"
        current_since=$(tmux show-options -wqv -t "$window_id" @code_notify_running 2>/dev/null)
        current_settle_since=$(tmux show-options -wqv -t "$window_id" @code_notify_settle_since 2>/dev/null)
        if [[ "$current_since" != "$since" ]] || [[ "$current_settle_since" != "$settle_since" ]]; then
            # A prompt started after the sweep snapshot. Its epoch/watch owns
            # the window now, even when second-resolution epochs collide.
            tmux_running_transition_lock_release "$transition_lock" "$transition_token"
            live=1
            continue
        fi
        settle_ctx=$(tmux show-options -wqv -t "$window_id" @code_notify_settle_ctx 2>/dev/null)
        settle_badge_only=$(tmux show-options -wqv -t "$window_id" @code_notify_settle_badge_only 2>/dev/null)
        tmux set-option -wu -t "$window_id" @code_notify_running 2>/dev/null
        tmux_running_gen_clear "$window_id"
        tmux_running_settle_disarm "$window_id"
        mode=$(tmux show-options -wqv -t "$window_id" @code_notify_clear_mode 2>/dev/null)
        if [[ "$mode" == "running" ]]; then
            tmux_badge_clear_locked "$window_id"
        fi
        tmux_running_transition_lock_release "$transition_lock" "$transition_token"
        # Run the missing terminal event through the real notifier after the
        # running rendering is gone. That applies the normal completion badge
        # and toast, then arms the same idle watch as a native stop. If the
        # notifier is unavailable, retain the old idle-only fallback so a
        # hook-less review does not remain silently unattended forever.
        if [[ -n "$settle_ctx" ]]; then
            read -r iagent iproject <<< "$settle_ctx"
            if ! tmux_settle_watch_notify "$settle_pane" "$iagent" "$iproject" "$settle_badge_only"; then
                tmux_idle_watch_arm "$iagent" "$iproject" "$window_id" "$settle_pane"
            fi
            live=1
        fi
        # The synthetic completion runs outside the agent's process tree, so
        # its badge could not re-resolve the PID that tmux_badge_clear dropped
        # along with the running rendering. Restore the one this sweep already
        # verified alive, or the completion badge outlives the agent forever.
        if [[ "$pid" =~ ^[0-9]+$ ]]; then
            tmux set-option -w -t "$window_id" @code_notify_agent_pid "$pid" 2>/dev/null
        fi
    done < <(tmux list-windows -a -F \
        '#{window_id}|#{@code_notify_agent_pid}|#{@code_notify_running}|#{@code_notify_run_gen}|#{@code_notify_settle_pane}|#{@code_notify_idle_watch}|#{@code_notify_resume_pending}|#{@code_notify_dialog_ctx}|#{@code_notify_dialog_since}|#{@code_notify_dialog_grace}|#{@code_notify_interrupt_pane}|#{@code_notify_interrupt_fp}|#{@code_notify_interrupt_since}|#{@code_notify_delegated}|#{@code_notify_settle_badge_only}|#{@code_notify_orig_name}' 2>/dev/null)
    if [[ "$live" -eq 1 ]]; then
        tmux_agent_exit_schedule_sweep
    fi
    tmux_spinner_disarm_if_idle
    return 0
}

# The env var (when set) wins over the flag file, so a single session can
# force the spinner on or off without touching persistent state.
tmux_running_spinner_enabled() {
    if [[ -n "${CODE_NOTIFY_TMUX_SPINNER:-}" ]]; then
        [[ "$CODE_NOTIFY_TMUX_SPINNER" == "true" ]]
        return
    fi
    [[ -f "$TMUX_SPINNER_ENABLED_FILE" ]]
}

# Keep the persisted delegated animation preference available to tmux's status
# format when delegated work begins or the user changes the setting.
tmux_spinner_sync_delegated_preference() {
    { [[ -n "${TMUX:-}" ]] && command -v tmux &> /dev/null; } || return 0
    local current
    current=$(tmux show-options -gqv @code_notify_delegated_spinner_disabled 2>/dev/null)
    if [[ -f "$TMUX_DELEGATED_SPINNER_DISABLED_FILE" ]]; then
        [[ "$current" == "1" ]] || tmux set-option -g @code_notify_delegated_spinner_disabled 1 2>/dev/null
    elif [[ -n "$current" ]]; then
        tmux set-option -gu @code_notify_delegated_spinner_disabled 2>/dev/null
    fi
}

# Select the delegated-work animation for the hook's window. The running
# epoch still controls whether either animation is visible.
tmux_spinner_delegated_set_current() {
    tmux_focus_available || return 0
    local target session_id window_id pane_id
    target=$(tmux_focus_capture_target) || return 0
    read -r session_id window_id pane_id <<< "$target"
    [[ "$window_id" =~ ^@[0-9]+$ ]] || return 0
    if [[ "$1" == "on" ]]; then
        tmux set-option -w -t "$window_id" @code_notify_delegated 1 2>/dev/null
    else
        tmux set-option -wu -t "$window_id" @code_notify_delegated 2>/dev/null
    fi
}

# Claude teammates: a Stop payload lists a parked teammate as running, just like
# a working one, so the payload alone cannot say whether a teammate works.
# @code_notify_teammate_busy records a delegate start (SubagentStart) that no
# TeammateIdle or SubagentStop has yet answered. It only changes the tmux
# rendering: toasts, sounds and voice are never held back for a teammate.
#
# tmux_teammate_busy_set_current on|off — set or clear it for the hook's window.
tmux_teammate_busy_set_current() {
    tmux_focus_available || return 0
    local target session_id window_id pane_id
    target=$(tmux_focus_capture_target) || return 0
    read -r session_id window_id pane_id <<< "$target"
    [[ "$window_id" =~ ^@[0-9]+$ ]] || return 0
    if [[ "$1" == "on" ]]; then
        tmux set-option -w -t "$window_id" @code_notify_teammate_busy "$(date +%s)" 2>/dev/null
    else
        tmux set-option -wu -t "$window_id" @code_notify_teammate_busy 2>/dev/null
    fi
}

# Succeeds when the hook's window has an unanswered teammate start.
tmux_teammate_busy_current() {
    tmux_focus_available || return 1
    local target session_id window_id pane_id busy
    target=$(tmux_focus_capture_target) || return 1
    read -r session_id window_id pane_id <<< "$target"
    [[ "$window_id" =~ ^@[0-9]+$ ]] || return 1
    busy=$(tmux show-options -wqv -t "$window_id" @code_notify_teammate_busy 2>/dev/null)
    [[ "$busy" =~ ^[0-9]+$ ]]
}

# Succeeds when the hook's pane handed its turn to a peer agent over an
# agent-bridge-tmux bridge. That helper mirrors its bridge status into the pane
# option @agent_bridge_status; "pending:<epoch>" means the peer holds the turn
# until that ack deadline. Every other value fails: an unconfirmed delivery or
# an owed reply needs the user, a closed bridge is an ordinary completion, and
# a deadline in the past means the peer never answered.
tmux_bridge_handoff_current() {
    tmux_focus_available || return 1
    local label deadline
    label=$(tmux show-options -pqv -t "$TMUX_PANE" @agent_bridge_status 2>/dev/null) || return 1
    [[ "$label" == pending:* ]] || return 1
    deadline="${label#pending:}"
    [[ "$deadline" =~ ^[0-9]+$ ]] || return 1
    (( $(date +%s) < deadline ))
}

# Keep the running spinner up past a lead Stop while a teammate works, drawn as
# the delegated-work clock. Succeeds only when the window's running epoch is
# still live, so the caller skips its teardown and the terminal badge yields to
# the spinner. Fails (and changes nothing) otherwise, and the caller runs its
# normal Stop.
tmux_teammate_hold_current() {
    tmux_focus_available || return 1
    tmux_running_spinner_enabled || return 1
    local target session_id window_id pane_id since now held=1
    target=$(tmux_focus_capture_target) || return 1
    read -r session_id window_id pane_id <<< "$target"
    [[ "$window_id" =~ ^@[0-9]+$ ]] || return 1
    tmux_running_transition_lock_acquire "$window_id" || return 1
    local transition_lock="$TMUX_RUNNING_TRANSITION_LOCKDIR"
    local transition_token="$TMUX_RUNNING_TRANSITION_LOCKTOKEN"
    since=$(tmux show-options -wqv -t "$window_id" @code_notify_running 2>/dev/null)
    now=$(date +%s)
    if [[ "$since" =~ ^[0-9]+$ ]] && (( now - since < TMUX_RUNNING_TTL )); then
        tmux set-option -w -t "$window_id" @code_notify_delegated 1 2>/dev/null
        held=0
    fi
    tmux_running_transition_lock_release "$transition_lock" "$transition_token"
    (( held == 0 )) || return 1
    tmux_spinner_sync_delegated_preference 2>/dev/null || true
    tmux_spinner_arm 2>/dev/null || true
    return 0
}

# Succeeds while the hook's window holds its spinner for a working teammate.
# Claude's native idle reminder then describes the lead waiting on that
# teammate, so it must not take the spinner down.
tmux_teammate_hold_active_current() {
    tmux_focus_available || return 1
    local target session_id window_id pane_id
    target=$(tmux_focus_capture_target) || return 1
    read -r session_id window_id pane_id <<< "$target"
    [[ "$window_id" =~ ^@[0-9]+$ ]] || return 1
    [[ "$(tmux show-options -wqv -t "$window_id" @code_notify_teammate_busy 2>/dev/null)" =~ ^[0-9]+$ ]] &&
        [[ "$(tmux show-options -wqv -t "$window_id" @code_notify_delegated 2>/dev/null)" == "1" ]] &&
        [[ "$(tmux show-options -wqv -t "$window_id" @code_notify_running 2>/dev/null)" =~ ^[0-9]+$ ]]
}

# The status-line snippet: while this window's @code_notify_running epoch is
# fresher than the TTL, show a moon or delegated-work clock frame for the current
# wall-clock second, each followed by a separator space;
# otherwise show nothing. An event badge owns @code_notify_orig_name and has
# higher display priority, so it suppresses the spinner until the badge clears.
# Everything is computed by tmux during its normal status redraw — no process
# is spawned. Frame choice is a nested-conditional table because tmux formats
# have no array indexing.
tmux_spinner_build_format() {
    local frames=(🌑 🌒 🌓 🌔 🌕 🌖 🌗 🌘)
    local delegated_frames=(🕛 🕐 🕑 🕒 🕓 🕔 🕕 🕖 🕗 🕘 🕙 🕚)
    local idx='#{e|m:#{T:@code_notify_clock},8}'
    local delegated_idx='#{e|m:#{T:@code_notify_clock},12}'
    local frame="${frames[7]}"
    local delegated_frame="${delegated_frames[11]}"
    local i
    for ((i = 6; i >= 0; i--)); do
        frame="#{?#{e|==:$idx,$i},${frames[$i]},$frame}"
    done
    for ((i = 10; i >= 0; i--)); do
        delegated_frame="#{?#{e|==:$delegated_idx,$i},${delegated_frames[$i]},$delegated_frame}"
    done
    frame="#{?#{@code_notify_delegated_spinner_disabled},$frame ,#{?#{@code_notify_delegated},$delegated_frame ,$frame }}"
    local age='#{e|-:#{T:@code_notify_clock},#{@code_notify_running}}'
    printf '%s' "#{?#{!=:#{@code_notify_orig_name},},,#{?#{@code_notify_running},#{?#{e|<:$age,$TMUX_RUNNING_TTL},$frame,},}}"
}

# The global status-interval set in tmux_spinner_arm does not reach sessions
# with a session-local value, whose spinner would tick at the slower local
# rate. Lower each such session to 1, saving the old value in a session-scoped
# option so disarm can restore it. Sessions already carrying a saved value are
# skipped: they were adjusted this armed period, and a user who deliberately
# re-raised their interval since must not be fought on every prompt.
#
# This runs on every prompt in spinner mode, so the session-local values are
# read for all sessions in ONE tmux call (session-scoped show-options: formats
# would report the inherited global value instead). Each value is preceded by
# a marker line naming the session and field, because an unset value prints
# no line at all. Any changes go out in one more call.
tmux_spinner_sync_session_intervals() {
    local sid line field i=-1
    local -a query=() sids=() saved=() interval=() update=()
    local session_re='^\$[0-9]+$'
    while read -r sid; do
        [[ "$sid" =~ $session_re ]] || continue
        (( ${#query[@]} == 0 )) || query+=(\;)
        query+=(display-message -p "@@ $sid saved" \;
            show-options -qv -t "$sid" @code_notify_saved_interval \;
            display-message -p "@@ $sid interval" \;
            show-options -qv -t "$sid" status-interval)
    done < <(tmux list-sessions -F '#{session_id}' 2>/dev/null)
    (( ${#query[@]} > 0 )) || return 0

    # The `|| [[ -n ... ]]` keeps a final value that arrives without a newline.
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" == "@@ "* ]]; then
            read -r _ sid field <<< "$line"
            if [[ "$field" == "saved" ]]; then
                i=$((i + 1))
                sids[i]="$sid" saved[i]="" interval[i]=""
            fi
            continue
        fi
        (( i >= 0 )) || continue
        case "$field" in
            saved) saved[i]="$line" ;;
            interval) interval[i]="$line" ;;
        esac
    done < <(tmux "${query[@]}" 2>/dev/null)

    for ((i = 0; i < ${#sids[@]}; i++)); do
        [[ -z "${saved[i]}" ]] || continue
        { [[ -n "${interval[i]}" ]] && [[ "${interval[i]}" != "1" ]]; } || continue
        (( ${#update[@]} == 0 )) || update+=(\;)
        update+=(set-option -t "${sids[i]}" @code_notify_saved_interval "${interval[i]}" \;
            set-option -t "${sids[i]}" status-interval 1)
    done
    (( ${#update[@]} == 0 )) || tmux "${update[@]}" 2>/dev/null
    return 0
}

# Undo the session sync: restore each session's saved interval — only while
# our 1 is still in place, so a value the user changed while armed wins — and
# drop the per-session bookkeeping.
tmux_spinner_restore_session_intervals() {
    local sid val cur
    while read -r sid; do
        [[ -n "$sid" ]] || continue
        val=$(tmux show-options -qv -t "$sid" @code_notify_saved_interval 2>/dev/null)
        [[ -n "$val" ]] || continue
        cur=$(tmux show-options -qv -t "$sid" status-interval 2>/dev/null)
        if [[ "$cur" == "1" ]]; then
            tmux set-option -t "$sid" status-interval "$val" 2>/dev/null
        fi
        tmux set-option -u -t "$sid" @code_notify_saved_interval 2>/dev/null
    done < <(tmux list-sessions -F '#{session_id}' 2>/dev/null)
    return 0
}

# Put the spinner immediately after tmux's conventional #I window-number token
# when the theme uses it: `3 🌕 project` rather than a moon visually attached to
# the previous Powerline segment. Themes without #I retain the old prefix
# fallback so the indicator remains visible.
tmux_spinner_insert_after_window_number() {
    local format="$1" snip="$2" before after
    if [[ "$format" == *"#I"* ]]; then
        before="${format%%\#I*}"
        after="${format#*\#I}"
        # The vast majority of themes separate #I and the name with a space.
        # snip already ends with one, so consume that separator to avoid two.
        [[ "$after" == " "* ]] && after="${after# }"
        printf '%s' "${before}#I ${snip}${after}"
    else
        printf '%s' "${snip}${format}"
    fi
}

# Put the snippet into one global window-status format unless it is already
# there. Prints "1" when it had to be added, nothing when the format already
# carried it — the caller uses that to tell a first arm (or a re-arm after the
# injection was lost) apart from the steady state.
tmux_spinner_inject_format() {
    local option="$1" snip="$2" cur
    cur=$(tmux show-options -gwv "$option" 2>/dev/null)
    if [[ "$cur" == *"$snip"* ]]; then
        return 0
    fi
    tmux set-option -gw "$option" \
        "$(tmux_spinner_insert_after_window_number "$cur" "$snip")" 2>/dev/null
    printf '1'
    return 0
}

# Add the spinner snippet to the global window-status formats and lower
# status-interval to 1 so the frame advances every second. Idempotent: the
# formats themselves are the armed state, so re-arming only writes what is
# actually missing. The exact snippet is saved in @code_notify_spinner_snip so
# disarm can strip precisely what was added even if the TTL env var changed in
# between; the user's status-interval (global and any session-local values) is
# saved for the same reason.
#
# The saved snippet deliberately does NOT double as an "already armed" flag.
# Sourcing a tmux config re-sets window-status-format wholesale from the
# theme — dropping the injection and restoring the user's status-interval —
# while leaving our own options untouched, so a flag check would report armed
# for a spinner that had stopped rendering. Nothing would repair it either:
# only tmux_spinner_disarm_if_idle clears that flag, and it holds off while any
# window carries a running epoch, which on a busy server means the spinner
# stays gone for up to TMUX_RUNNING_TTL. Verifying the formats instead makes
# the next prompt heal it.
tmux_spinner_arm() {
    { [[ -n "${TMUX:-}" ]] && command -v tmux &> /dev/null; } || return 0
    local snip interval injected=""
    snip=$(tmux show-options -gqv @code_notify_spinner_snip 2>/dev/null)
    if [[ -n "$snip" && "$snip" != *'@code_notify_delegated_spinner_disabled'* ]]; then
        tmux_spinner_disarm
        snip=""
    fi
    if [[ -z "$snip" ]]; then
        snip=$(tmux_spinner_build_format)
        # Save before injecting: a snippet in a format that disarm cannot look
        # up is one it can never strip.
        tmux set-option -g @code_notify_spinner_snip "$snip" 2>/dev/null || return 0
    fi
    injected+=$(tmux_spinner_inject_format window-status-format "$snip")
    injected+=$(tmux_spinner_inject_format window-status-current-format "$snip")
    if [[ -n "$injected" ]]; then
        # Only on a (re-)injection, never in the steady state: a bare
        # status-interval above 1 while the formats are intact is the user
        # raising it deliberately, and re-arming must not fight that on every
        # prompt (same reasoning as tmux_spinner_sync_session_intervals). A
        # config reload takes the formats with it, which is what tells the two
        # apart. An interval that is already 1 needs no save — restoring it
        # would be a no-op and disarm leaves an unsaved value alone.
        tmux set-option -g @code_notify_clock '%s' 2>/dev/null
        interval=$(tmux show-options -gv status-interval 2>/dev/null)
        if [[ "$interval" != "1" ]]; then
            tmux set-option -g @code_notify_saved_interval "${interval:-15}" 2>/dev/null
            tmux set-option -g status-interval 1 2>/dev/null
        fi
    fi
    # Also runs in the steady state: a session created — or given a
    # session-local status-interval — since the arm still ticks at its own
    # rate, so bring it in line.
    tmux_spinner_sync_session_intervals
    return 0
}

# Undo tmux_spinner_arm: strip the exact snippet wherever it was injected (a
# format the user has since replaced wholesale is left alone), restore the
# saved status-interval, and drop the bookkeeping options. No-op when not armed.
tmux_spinner_disarm() {
    { [[ -n "${TMUX:-}" ]] && command -v tmux &> /dev/null; } || return 0
    local snip cur interval
    snip=$(tmux show-options -gqv @code_notify_spinner_snip 2>/dev/null)
    if [[ -z "$snip" ]]; then
        return 0
    fi
    cur=$(tmux show-options -gwv window-status-format 2>/dev/null)
    if [[ "$cur" == *"$snip"* ]]; then
        tmux set-option -gw window-status-format "${cur/"$snip"/}" 2>/dev/null
    fi
    cur=$(tmux show-options -gwv window-status-current-format 2>/dev/null)
    if [[ "$cur" == *"$snip"* ]]; then
        tmux set-option -gw window-status-current-format "${cur/"$snip"/}" 2>/dev/null
    fi
    interval=$(tmux show-options -gqv @code_notify_saved_interval 2>/dev/null)
    if [[ -n "$interval" ]]; then
        # Same protection as the formats above: only restore while our value
        # (1) is still in place. A user who changed status-interval while the
        # spinner was armed (config reload, manual set) keeps their newer
        # value instead of having the arm-time snapshot clobber it.
        cur=$(tmux show-options -gv status-interval 2>/dev/null)
        if [[ "$cur" == "1" ]]; then
            tmux set-option -g status-interval "$interval" 2>/dev/null
        fi
    fi
    tmux_spinner_restore_session_intervals
    tmux set-option -gu @code_notify_spinner_snip 2>/dev/null
    tmux set-option -gu @code_notify_saved_interval 2>/dev/null
    tmux set-option -gu @code_notify_clock 2>/dev/null
    return 0
}

# Disarm the spinner once no window carries a fresh running epoch, so the 1s
# status redraw stops the moment the last agent finishes.
tmux_spinner_disarm_if_idle() {
    { [[ -n "${TMUX:-}" ]] && command -v tmux &> /dev/null; } || return 0
    local snip
    snip=$(tmux show-options -gqv @code_notify_spinner_snip 2>/dev/null)
    if [[ -z "$snip" ]]; then
        return 0
    fi
    local now window_id since live=0
    now=$(date +%s)
    while IFS='|' read -r window_id since; do
        if [[ "$since" =~ ^[0-9]+$ ]] && [[ $((now - since)) -lt "$TMUX_RUNNING_TTL" ]]; then
            live=1
        fi
    done < <(tmux list-windows -a -F '#{window_id}|#{@code_notify_running}' 2>/dev/null)
    if [[ "$live" -eq 0 ]]; then
        tmux_spinner_disarm
    fi
    return 0
}

# Opt-in sessions line (cn sessions-line on): one extra status line that lists
# the windows of the other sessions, so badges and spinners outside the
# attached session stay visible. tmux expands it during its own redraw with
# nested #{S:#{W:...}} loops over the live window options — there is no cached
# summary to keep in sync and no process is spawned. The spinner frame comes
# from @code_notify_spinner_snip, which is set only while the spinner is
# armed, so the line follows the spinner's own lifecycle.
#
# Two views (cn sessions-line view): "priority" (default) lists only windows
# with something to show, across all sessions, in three passes — badges that
# need the user (TMUX_SESSIONS_LINE_ATTENTION_ICONS), then other badges, then
# running agents. "sessions" lists every window, session by session. The
# client's own session is left out unless cn sessions-line current on. The
# window's place is drawn in italics and followed by "▸" (session:index in
# the priority view, the session name in the sessions view) so it stands
# apart from the window name. That name is drawn in
# the done style (TMUX_SESSIONS_LINE_DONE_ON) while the session is all done: at least one
# window has a 🟢/🥱 badge and none is running or has another badge; windows
# without agent state do not count. A "|" follows each item in the priority view
# and each session in the sessions view, in the terminal theme's muted grey
# (brightblack): dim alone still shows clearly in terminals that draw it as
# half opacity. No pass knows whether another item follows it, so the last
# one is followed by a divider too. cn sessions-line align places the line
# left, centre or right.
#
# Clicking a window item switches to that window in the session it is listed
# under (see tmux_sessions_line_click_bind); in the sessions view, clicking a
# session name switches to that session.
#
# Bookkeeping: @code_notify_line_index is the status-format index the line
# occupies (the first one past the user's existing lines) and
# @code_notify_line_fmt the exact format installed there, so a later version
# with a different format still recognizes it. The user's previous status
# value and status-format entry are saved so disarm restores exactly what was
# there. Only the global options are touched; sessions with their own status
# or status-format keep their layout (cn sessions-line on lists them).
#
# Auto mode (default; cn sessions-line auto off disables it) hides the row
# while it has nothing to list. See tmux_sessions_line_watch_all.
tmux_sessions_line_enabled() {
    [[ -f "$TMUX_SESSIONS_LINE_ENABLED_FILE" ]]
}

tmux_sessions_line_view() {
    local view=""
    [[ -f "$TMUX_SESSIONS_LINE_VIEW_FILE" ]] && view=$(< "$TMUX_SESSIONS_LINE_VIEW_FILE")
    if [[ "$view" == "sessions" ]]; then
        printf 'sessions'
    else
        printf 'priority'
    fi
}

tmux_sessions_line_show_current() {
    [[ -f "$TMUX_SESSIONS_LINE_SHOW_CURRENT_FILE" ]]
}

# Set the variable named $1 to the configured alignment. No subshell: the
# format is built on every prompt.
tmux_sessions_line_align_get() {
    # Not named "align": printf -v would set this local, not the caller's.
    local _cn_align=""
    if [[ -f "$TMUX_SESSIONS_LINE_ALIGN_FILE" ]]; then
        IFS= read -r _cn_align < "$TMUX_SESSIONS_LINE_ALIGN_FILE" || true
    fi
    case "$_cn_align" in
        centre|right) ;;
        *) _cn_align=left ;;
    esac
    printf -v "$1" '%s' "$_cn_align"
}

tmux_sessions_line_align() {
    local align
    tmux_sessions_line_align_get align
    printf '%s' "$align"
}

# Swap our installed row to the format the current settings build, in place:
# after an upgrade or a view/current change. A row the user replaced is left
# alone, and the line's visibility is never changed. A caller that already
# read @code_notify_line_index passes it to save the tmux round trip.
tmux_sessions_line_refresh() {
    { [[ -n "${TMUX:-}" ]] && command -v tmux &> /dev/null; } || return 0
    local idx="${1:-}" installed fmt cur
    [[ -n "$idx" ]] || idx=$(tmux show-options -gqv @code_notify_line_index 2>/dev/null)
    [[ "$idx" =~ ^[1-4]$ ]] || return 0
    installed=$(tmux show-options -gqv @code_notify_line_fmt 2>/dev/null)
    fmt=$(tmux_sessions_line_build_format)
    [[ "$installed" != "$fmt" ]] || return 0
    cur=$(tmux show-options -gv "status-format[$idx]" 2>/dev/null)
    if [[ "$cur" == "$installed" ]]; then
        tmux set-option -g "status-format[$idx]" "$fmt" 2>/dev/null
        tmux set-option -g @code_notify_line_fmt "$fmt" 2>/dev/null
        tmux_sessions_line_click_bind
    fi
    return 0
}

# Make the line's items clickable. tmux has no status range that targets a
# window in another session, so each item is a user range and the root
# MouseDown1Status binding is wrapped: a click on one of our ranges runs
# switch-client to its target, and any other click runs the binding that was
# there before, which is saved for tmux_sessions_line_click_unbind. A window
# item's target names the session too (cn$1:@4), because a window linked into
# several sessions has one window ID; a session name's is the session alone
# (cn$1). run-shell -C expands the target into the command, since a -t target
# is not a format, and the target is quoted so tmux does not read $1 as an
# environment variable. Runs on arm and when our
# row is upgraded, never per prompt; a config reload that rebinds the key
# wins until the next cn sessions-line on. A no-op where list-keys has no -F
# (older tmux), and the ranges are then inert.
#
# key_command prints the binding in config syntax, so it goes back through
# source-file. Inside a { } block commands are separated by a bare ";", not
# the top-level "\;"; a backslash inside a quoted argument prints doubled, so
# a " \; " word is always a separator.
tmux_sessions_line_click_bind() {
    local cur line
    if ! cur=$(tmux list-keys -T root -F '#{key_command}' MouseDown1Status 2>&1); then
        [[ "$cur" == *"unknown key"* ]] || return 0
        cur=""
    fi
    [[ "$cur" != *"$TMUX_SESSIONS_LINE_CLICK_COND"* ]] || return 0
    line="bind-key -n MouseDown1Status if-shell -F '$TMUX_SESSIONS_LINE_CLICK_COND'"
    line+=" { run-shell -C \"switch-client -t '#{s/^cn//:mouse_status_range}'\" }"
    [[ -z "$cur" ]] || line+=" { ${cur// \\; / ; } }"
    # The old binding is saved before it is replaced. A failed bind leaves the
    # option behind, which unbind ignores while the binding is not ours.
    tmux set-option -g @code_notify_line_saved_click "$cur" 2>/dev/null || return 0
    printf '%s\n' "$line" | tmux source-file - > /dev/null 2>&1
    return 0
}

# Undo tmux_sessions_line_click_bind while the binding is still ours.
tmux_sessions_line_click_unbind() {
    local cur saved
    cur=$(tmux list-keys -T root -F '#{key_command}' MouseDown1Status 2>/dev/null) || cur=""
    if [[ "$cur" == *"$TMUX_SESSIONS_LINE_CLICK_COND"* ]]; then
        saved=$(tmux show-options -gqv @code_notify_line_saved_click 2>/dev/null)
        if [[ -n "$saved" ]]; then
            printf 'bind-key -n MouseDown1Status %s\n' "$saved" | tmux source-file - > /dev/null 2>&1
        else
            tmux unbind-key -n MouseDown1Status 2>/dev/null
        fi
    fi
    tmux set-option -gu @code_notify_line_saved_click 2>/dev/null
    return 0
}

# Called from the prompt paths. Enabled means installed, not forced visible:
# on a server with no bookkeeping (a new tmux server) the first prompt
# installs the line, but once installed its visibility belongs to the user. A
# lowered status (a toggle key, a config reload) or a row the user's config
# replaced is left alone until an explicit cn sessions-line on. The one
# automatic change is tmux_sessions_line_refresh of our own row.
# Costs one stat while disabled and two option reads in the steady state.
tmux_sessions_line_heal() {
    tmux_sessions_line_enabled || return 0
    { [[ -n "${TMUX:-}" ]] && command -v tmux &> /dev/null; } || return 0
    local idx
    idx=$(tmux show-options -gqv @code_notify_line_index 2>/dev/null)
    if [[ "$idx" =~ ^[1-4]$ ]]; then
        tmux_sessions_line_refresh "$idx" 2>/dev/null || true
    else
        tmux_sessions_line_arm 2>/dev/null || true
    fi
    # cn sessions-line off may have run while this heal was in flight.
    tmux_sessions_line_enabled || tmux_sessions_line_disarm 2>/dev/null || true
    return 0
}

# Print the names of sessions whose own status or status-format shadows the
# global options, so the line does not show there. A local status that auto
# mode owns (@code_notify_line_auto) is ours, not an override.
tmux_sessions_line_local_overrides() {
    local sid mine name
    while IFS='|' read -r sid mine name; do
        [[ -n "$sid" ]] || continue
        if [[ -n "$(tmux show-options -q -t "$sid" status-format 2>/dev/null)" ]] ||
            { [[ -z "$mine" ]] && [[ -n "$(tmux show-options -q -t "$sid" status 2>/dev/null)" ]]; }; then
            printf '%s\n' "$name"
        fi
    done < <(tmux list-sessions -F '#{session_id}|#{@code_notify_line_auto}|#{session_name}' 2>/dev/null)
    return 0
}

tmux_sessions_line_build_format() {
    local spin='#{E:@code_notify_spinner_snip}'
    # The status line renders per client, so client_session is the session
    # of the client drawing it. Compared inside the loop rather than through
    # #{S:...}'s current-session argument, which tmux 3.5 and older lack.
    local is_current='#{==:#{session_name},#{client_session}}'
    local show_current=0
    tmux_sessions_line_show_current && show_current=1
    # A static running icon is a badge too (clear mode "running"), and the
    # spinner renders only while no badge holds the window, so each window
    # falls in at most one priority pass. 💤 TeammateIdle stays out of the
    # attention pass: the lead agent picks up a parked teammate, not the user.
    local badged='#{&&:#{@code_notify_badged_name},#{!=:#{@code_notify_clear_mode},running}}'
    local attention="#{&&:$badged,#{m/r:^($TMUX_SESSIONS_LINE_ATTENTION_ICONS) ,#{@code_notify_badged_name}}}"
    local running="#{||:#{==:#{@code_notify_clear_mode},running},#{!=:$spin,}}"
    # A window that waits on the user is drawn in orange-red; running agents
    # are dimmed so they recede.
    local attn_on="$TMUX_SESSIONS_LINE_ATTENTION_ON"
    local attn_off="$TMUX_SESSIONS_LINE_ATTENTION_OFF"
    # One letter per window, B busy or D done, so the window loop runs once
    # and a single match covers both "some done" and "none busy".
    local done_badge="#{m/r:^($TMUX_SESSIONS_LINE_DONE_ICONS) ,#{@code_notify_badged_name}}"
    local all_done="#{m/r:^D+\$,#{W:#{?$running,B,#{?$badged,#{?$done_badge,D,B},}}}}"
    local done_on="$TMUX_SESSIONS_LINE_DONE_ON"
    local done_off="$TMUX_SESSIONS_LINE_DONE_OFF"
    # Picks between whole spans so the check is expanded once per use.
    local name='#[italics]#{session_name}#[noitalics]'
    local done_name="#{?$all_done,$done_on$name$done_off,$name}"
    local session="$done_name ▸"
    local div=' #[fg=brightblack]|#[fg=default] '
    local click_on='#[range=user|cn#{session_id}:#{window_id}]'
    local click_off='#[norange]'
    local align
    tmux_sessions_line_align_get align
    if [[ "$(tmux_sessions_line_view)" == "sessions" ]]; then
        local win="$click_on #{?$attention,$attn_on#I ${spin}#W$attn_off,#I ${spin}#W} $click_off"
        local session_on='#[range=user|cn#{session_id}]'
        # Each window already ends with a space.
        local other="$session_on$session$click_off#{W:$win}${div# }"
        local current=""
        (( show_current )) &&
            current="$session_on#[underscore]$done_name#[nounderscore] ▸$click_off#{W:$win}${div# }"
        printf '%s' "#[align=$align] #{S:#{?$is_current,$current,$other}}"
        return 0
    fi
    local place='#[italics]#{session_name}:#I#[noitalics]'
    local item="$click_on$place ▸ ${spin}#W$click_off"
    # Only an other-badge item can belong to an all-done session, so only
    # that pass checks, once per session outside its window loop.
    local done_item="$click_on$done_on$place$done_off ▸ ${spin}#W$click_off"
    local passes=(
        "#{W:#{?$attention,$attn_on$item$attn_off$div,}}"
        "#{?$all_done,#{W:#{?$badged,$done_item$div,}},#{W:#{?$attention,,#{?$badged,$item$div,}}}}"
        "#{W:#{?$running,#[dim]$item#[nodim]$div,}}"
    )
    local out="#[align=$align] " pass
    for pass in "${passes[@]}"; do
        if (( show_current )); then
            out+="#{S:$pass}"
        else
            out+="#{S:#{?$is_current,,$pass}}"
        fi
    done
    printf '%s' "$out"
}

tmux_sessions_line_auto_enabled() {
    [[ ! -f "$TMUX_SESSIONS_LINE_AUTO_OFF_FILE" ]]
}

# set-hook -B (a format monitor) arrived in tmux 3.8.
tmux_sessions_line_auto_supported() {
    [[ "$(tmux list-commands set-hook 2>/dev/null)" == *"-B "* ]]
}

# The format that is 1 while the line has something to show for session
# $1: a window in another session (any session with current on) that carries
# a badge or a live spinner, which is what the priority view lists. The
# session is a literal ID because a monitor has no client, so client_session
# is empty there.
tmux_sessions_line_has_content_format() {
    local sid="$1" spin='#{E:@code_notify_spinner_snip}'
    local badged='#{&&:#{@code_notify_badged_name},#{!=:#{@code_notify_clear_mode},running}}'
    local running="#{||:#{==:#{@code_notify_clear_mode},running},#{!=:$spin,}}"
    local windows="#{W:#{?#{||:$badged,$running},1,}}"
    if tmux_sessions_line_show_current; then
        printf '%s' "#{?#{S:$windows},1,0}"
    else
        printf '%s' "#{?#{S:#{?#{==:#{session_id},$sid},,$windows}},1,0}"
    fi
}

# Auto mode: give each session a session-local status that shows the row only
# while tmux_sessions_line_has_content_format is 1. A tmux 3.8 format monitor
# (set-hook -B) re-evaluates it about once a second inside tmux and rewrites
# the status when it flips, so no process runs per check and a spinner that
# expires without any event is caught too. A monitor does not fire when it is
# installed, so the current value is written here first. Sessions created
# later get theirs from a session-created hook. A session with its own
# status from before (not marked @code_notify_line_auto) is left alone, and
# so is one with its own status-format, whose row is not ours to show; a
# session that gains one after it was marked is released. With the line off,
# auto off, or on an older tmux, the monitors are removed and the line
# follows the global status again.
#
# Installing and removing run under one server-wide lock (the running
# transition lock, keyed "sessions-line"), so a session-created hook, an
# explicit command and cn sessions-line off never interleave; each run reads
# the settings fresh inside the lock. The lock is taken only here, never on a
# monitor sample. Returns 1 when the lock stays busy past
# TMUX_SESSIONS_LINE_LOCK_TIMEOUT_MS, so a command can say nothing changed.
tmux_sessions_line_watch_all() {
    { [[ -n "${TMUX:-}" ]] && command -v tmux &> /dev/null; } || return 0
    local lock token
    TMUX_RUNNING_LOCK_TIMEOUT_MS="$TMUX_SESSIONS_LINE_LOCK_TIMEOUT_MS" \
        tmux_running_transition_lock_acquire sessions-line || return 1
    lock="$TMUX_RUNNING_TRANSITION_LOCKDIR"
    token="$TMUX_RUNNING_TRANSITION_LOCKTOKEN"
    tmux_sessions_line_watch_locked
    tmux_running_transition_lock_release "$lock" "$token"
    return 0
}

tmux_sessions_line_watch_locked() {
    local idx shown hidden sid mine has guard cmd q_lib inner
    idx=$(tmux show-options -gqv @code_notify_line_index 2>/dev/null)
    if ! [[ "$idx" =~ ^[1-4]$ ]] || ! tmux_sessions_line_enabled ||
        ! tmux_sessions_line_auto_enabled || ! tmux_sessions_line_auto_supported; then
        tmux_sessions_line_unwatch_locked
        return 0
    fi
    shown=$((idx + 1))
    hidden=$(tmux show-options -gqv @code_notify_line_saved_status 2>/dev/null)
    [[ "$hidden" =~ ^(on|[2-4])$ ]] || hidden=on
    q_lib=$(tmux_focus_shell_quote "$TMUX_BADGE_LIB_PATH")
    inner="if [ -f $q_lib ]; then bash $q_lib sessions-line-watch; fi"
    tmux set-hook -g "session-created[$TMUX_SESSIONS_LINE_HOOK_INDEX]" \
        "run-shell -b $(tmux_focus_cmd_quote "$inner")" 2>/dev/null
    while IFS='|' read -r sid mine; do
        [[ -n "$sid" ]] || continue
        if [[ -n "$(tmux show-options -q -t "$sid" status-format 2>/dev/null)" ]]; then
            [[ -z "$mine" ]] || tmux_sessions_line_release "$sid"
            continue
        fi
        if [[ -z "$mine" ]] && [[ -n "$(tmux show-options -qv -t "$sid" status 2>/dev/null)" ]]; then
            continue
        fi
        has=$(tmux_sessions_line_has_content_format "$sid")
        # A delayed re-apply can outlive a release or a move of the line to
        # another row, so the command checks, when it runs, that the session
        # is still ours and the line still sits at this row.
        guard="#{&&:#{@code_notify_line_auto},#{==:#{@code_notify_line_index},$idx}}"
        # Single quotes keep tmux from expanding the $N session ID as a variable.
        cmd="if-shell -F -t '$sid' '$guard' { set-option -t '$sid' -F status '#{?$has,$shown,$hidden}' }"
        tmux set-option -t "$sid" @code_notify_line_auto 1 2>/dev/null
        tmux set-hook -t "$sid" -B "@code_notify_line::$has" "$cmd" 2>/dev/null
        tmux set-option -t "$sid" -F status "#{?$has,$shown,$hidden}" 2>/dev/null
        # The monitor's first sample, about a second from now, is its
        # baseline: a change before then would never fire it. Re-apply once
        # after that sample, as a tmux command (-C), so no process runs.
        # run-shell expands formats when it is called, so every # is doubled
        # to leave the guard and the status for the delayed run.
        tmux run-shell -b -d 2 -t "$sid" -C "${cmd//#/##}" 2>/dev/null
    done < <(tmux list-sessions -F '#{session_id}|#{@code_notify_line_auto}' 2>/dev/null)
    return 0
}

# Give up auto mode for one session: the marker first, which voids its
# monitor and a pending delayed re-apply, then the monitor and the local
# status it owns.
tmux_sessions_line_release() {
    local sid="$1"
    tmux set-option -t "$sid" -u @code_notify_line_auto 2>/dev/null
    tmux set-hook -t "$sid" -u @code_notify_line 2>/dev/null
    tmux set-option -t "$sid" -u status 2>/dev/null
    return 0
}

# Remove the auto-mode monitors and the session-local status they own.
tmux_sessions_line_unwatch_all() {
    { [[ -n "${TMUX:-}" ]] && command -v tmux &> /dev/null; } || return 0
    local lock token
    TMUX_RUNNING_LOCK_TIMEOUT_MS="$TMUX_SESSIONS_LINE_LOCK_TIMEOUT_MS" \
        tmux_running_transition_lock_acquire sessions-line || return 1
    lock="$TMUX_RUNNING_TRANSITION_LOCKDIR"
    token="$TMUX_RUNNING_TRANSITION_LOCKTOKEN"
    tmux_sessions_line_unwatch_locked
    tmux_running_transition_lock_release "$lock" "$token"
    return 0
}

tmux_sessions_line_unwatch_locked() {
    local sid mine
    tmux set-hook -gu "session-created[$TMUX_SESSIONS_LINE_HOOK_INDEX]" 2>/dev/null
    while IFS='|' read -r sid mine; do
        [[ -n "$mine" ]] || continue
        tmux_sessions_line_release "$sid"
    done < <(tmux list-sessions -F '#{session_id}|#{@code_notify_line_auto}' 2>/dev/null)
    return 0
}

# Install the line and make it visible: the explicit cn sessions-line on, and
# the first install on a new server. In auto mode it then shows only while it
# has something to list. Returns 1 when there is no room: status is off, or
# all five status lines are already in use.
tmux_sessions_line_arm() {
    { [[ -n "${TMUX:-}" ]] && command -v tmux &> /dev/null; } || return 0
    local fmt idx installed status lines cur
    fmt=$(tmux_sessions_line_build_format)
    idx=$(tmux show-options -gqv @code_notify_line_index 2>/dev/null)
    installed=$(tmux show-options -gqv @code_notify_line_fmt 2>/dev/null)
    status=$(tmux show-options -gv status 2>/dev/null)
    case "$status" in
        on) lines=1 ;;
        [2-5]) lines="$status" ;;
        *) return 1 ;;
    esac
    if [[ "$idx" =~ ^[1-4]$ ]]; then
        cur=$(tmux show-options -gv "status-format[$idx]" 2>/dev/null)
        if [[ "$cur" == "$fmt" ]] || { [[ -n "$installed" ]] && [[ "$cur" == "$installed" ]]; }; then
            if [[ "$cur" != "$fmt" ]]; then
                tmux set-option -g "status-format[$idx]" "$fmt" 2>/dev/null
            fi
            [[ "$installed" == "$fmt" ]] || tmux set-option -g @code_notify_line_fmt "$fmt" 2>/dev/null
            if (( lines <= idx )); then
                tmux set-option -g status "$((idx + 1))" 2>/dev/null
            fi
            tmux_sessions_line_click_bind
            tmux_sessions_line_watch_all
            return 0
        fi
        # The row no longer holds our line: a config reload brought a new
        # layout. Never overwrite that row; install afresh past the layout as
        # it is now, saving it as the new baseline.
    fi
    # A concurrent arm may have installed the line after idx was read above
    # (status is the last thing it sets). Adopt that row rather than stacking
    # a second line or saving our own format as the user's baseline.
    if (( lines >= 2 )); then
        cur=$(tmux show-options -gv "status-format[$((lines - 1))]" 2>/dev/null)
        if [[ "$cur" == "$fmt" ]]; then
            tmux set-option -g @code_notify_line_index "$((lines - 1))" 2>/dev/null
            tmux set-option -g @code_notify_line_fmt "$fmt" 2>/dev/null
            tmux_sessions_line_click_bind
            return 0
        fi
    fi
    (( lines < 5 )) || return 1
    idx="$lines"
    cur=$(tmux show-options -gv "status-format[$idx]" 2>/dev/null)
    # Our format in the row means a concurrent arm installed it after status
    # was read; that arm already saved the real baseline.
    if [[ "$cur" != "$fmt" ]]; then
        tmux set-option -g @code_notify_line_saved_format "$cur" 2>/dev/null || return 0
        tmux set-option -g @code_notify_line_saved_status "$status" 2>/dev/null
    fi
    tmux set-option -g @code_notify_line_fmt "$fmt" 2>/dev/null
    tmux set-option -g @code_notify_line_index "$idx" 2>/dev/null
    tmux set-option -g "status-format[$idx]" "$fmt" 2>/dev/null
    tmux set-option -g status "$((idx + 1))" 2>/dev/null
    tmux_sessions_line_click_bind
    tmux_sessions_line_watch_all
    return 0
}

# Undo tmux_sessions_line_arm. The format entry and the status value are
# restored only while they still hold what arm wrote, so a value the user
# changed since wins, and so does a click binding the user replaced.
# Leftover auto-mode monitors and our click binding are removed even when
# the line is no longer armed. Returns 1 when they could not be removed (the
# lock stayed busy); the rest of the line is still taken down.
tmux_sessions_line_disarm() {
    { [[ -n "${TMUX:-}" ]] && command -v tmux &> /dev/null; } || return 0
    local idx installed cur saved unwatched=0
    tmux_sessions_line_unwatch_all || unwatched=1
    tmux_sessions_line_click_unbind
    idx=$(tmux show-options -gqv @code_notify_line_index 2>/dev/null)
    [[ "$idx" =~ ^[1-4]$ ]] || return "$unwatched"
    installed=$(tmux show-options -gqv @code_notify_line_fmt 2>/dev/null)
    cur=$(tmux show-options -gv "status-format[$idx]" 2>/dev/null)
    if [[ "$cur" == "${installed:-$(tmux_sessions_line_build_format)}" ]]; then
        saved=$(tmux show-options -gqv @code_notify_line_saved_format 2>/dev/null)
        if [[ -n "$saved" ]]; then
            tmux set-option -g "status-format[$idx]" "$saved" 2>/dev/null
        else
            tmux set-option -gu "status-format[$idx]" 2>/dev/null
        fi
    fi
    cur=$(tmux show-options -gv status 2>/dev/null)
    if [[ "$cur" == "$((idx + 1))" ]]; then
        saved=$(tmux show-options -gqv @code_notify_line_saved_status 2>/dev/null)
        tmux set-option -g status "${saved:-on}" 2>/dev/null
    fi
    tmux set-option -gu @code_notify_line_index 2>/dev/null
    tmux set-option -gu @code_notify_line_fmt 2>/dev/null
    tmux set-option -gu @code_notify_line_saved_format 2>/dev/null
    tmux set-option -gu @code_notify_line_saved_status 2>/dev/null
    return "$unwatched"
}

# A run generation: one value unique to a single turn start. @code_notify_running
# cannot serve that purpose — its 1-second epoch cannot tell two turns inside
# the same second apart, and the hooks that light and retire the marker fire
# well inside one second of each other. Every path that lights the marker mints
# a fresh generation under the same transition lock, so a process that observed
# a run and acts on it later can prove the run in front of it is still the run
# it saw (see tmux_synthetic_guard_ok). Cleared wherever the marker is, so a
# window between turns carries neither.
tmux_running_gen_set() {
    local window_id="$1"
    tmux set-option -w -t "$window_id" @code_notify_run_gen \
        "$$.${2:-$(date +%s)}.${RANDOM:-0}.${RANDOM:-0}" 2>/dev/null
    tmux_badge_trace "$window_id" running-on
    return 0
}

tmux_running_gen_clear() {
    tmux set-option -wu -t "$1" @code_notify_run_gen 2>/dev/null
    tmux_badge_trace "$1" running-off
    return 0
}

# Mark the caller's window as running. Standalone form for the running-start
# dispatch; the notifier's prompt intercept uses tmux_prompt_submit below,
# which folds the engage-clear and this marker into one target capture.
tmux_running_start() {
    tmux_sessions_line_heal
    if ! tmux_running_enabled && [[ "${1:-}" != resume ]]; then
        # Starting work is still an engage-clear signal when the
        # running indicator is disabled. This is also Antigravity's clear path:
        # its first PreToolUse replaces the prompt-submit event it does not emit.
        tmux_badge_clear_current
        tmux_wait_clear_current
        return 0
    fi
    tmux_focus_available || return 0
    local target session_id window_id pane_id
    target=$(tmux_focus_capture_target) || return 0
    read -r session_id window_id pane_id <<< "$target"
    local window_re='^@[0-9]+$'
    [[ "$window_id" =~ $window_re ]] || return 0
    local transition_lock transition_token spinner=0
    tmux_running_transition_lock_acquire "$window_id" || return 0
    transition_lock="$TMUX_RUNNING_TRANSITION_LOCKDIR"
    transition_token="$TMUX_RUNNING_TRANSITION_LOCKTOKEN"
    if [[ "${1:-}" == resume ]]; then
        # A resume answers the wait its caller saw ($2). Another hook may have
        # ended that wait, or a question may have opened, before the lock.
        if [[ "$(tmux_resume_wait_state "$window_id")" != "${2:-}" ]]; then
            tmux_running_transition_lock_release "$transition_lock" "$transition_token"
            return 0
        fi
        # Approvals of other panes arrived during a question and may still be
        # open: the window goes on waiting for them.
        if tmux_wait_hand_over_locked "$window_id" "$pane_id"; then
            tmux_running_transition_lock_release "$transition_lock" "$transition_token"
            tmux_resume_poll_schedule
            return 0
        fi
        if ! tmux_running_enabled; then
            tmux_badge_clear_locked "$window_id"
            tmux set-option -wu -t "$window_id" @code_notify_resume_pending \; \
                set-option -wu -t "$window_id" @code_notify_question \; \
                set-option -wu -t "$window_id" @code_notify_pause_fp 2>/dev/null
            tmux_resume_flag_clear "$window_id"
            tmux_running_transition_lock_release "$transition_lock" "$transition_token"
            return 0
        fi
    fi
    tmux set-option -wu -t "$window_id" @code_notify_delegated 2>/dev/null
    if tmux_running_spinner_enabled; then
        spinner=1
        # The spinner is rendered independently from the window name, so it
        # does not naturally replace a waiting/event badge the way the static
        # running icon below does. Clear that badge BEFORE the running marker
        # lands: the marker makes the spinner render on the very next status
        # repaint, and the badge restore is several tmux round-trips away, so
        # the reverse order flashes the spinner next to the still-badged name.
        tmux_badge_clear_locked "$window_id"
    fi
    if ! tmux set-option -w -t "$window_id" @code_notify_running "$(date +%s)" 2>/dev/null; then
        tmux_running_transition_lock_release "$transition_lock" "$transition_token"
        return 0
    fi
    tmux_running_gen_set "$window_id"
    # A new prompt or a resumed tool turn supersedes any earlier input wait —
    # and any pending post-completion idle nudge.
    tmux set-option -wu -t "$window_id" @code_notify_resume_pending \; \
        set-option -wu -t "$window_id" @code_notify_question 2>/dev/null
    tmux_resume_flag_clear "$window_id"
    tmux set-option -wu -t "$window_id" @code_notify_pause_fp 2>/dev/null
    tmux_idle_watch_disarm "$window_id"
    tmux_running_settle_arm "$window_id" "$pane_id"
    tmux_running_dialog_arm "$window_id" "$pane_id"
    tmux_running_interrupt_arm "$window_id" "$pane_id" "" "${1:-}"
    if (( spinner )); then
        tmux_agent_exit_track "$window_id"
        tmux_spinner_arm
    elif tmux_badge_enabled; then
        tmux_badge_set_locked "$TMUX_RUNNING_ICON" running "$TMUX_PANE" skip "$window_id" || true
    fi
    tmux_running_transition_lock_release "$transition_lock" "$transition_token"
    # Make sure the retire timer is armed for this fresh marker — one
    # show-options round trip when it already is. A server-wide stale sweep
    # would also converge dead runs here, but it lists every window on every
    # prompt; stale markers are the timer's job.
    tmux_running_schedule_sweep $((TMUX_RUNNING_TTL + 2))
    return 0
}

# Recoverable, bounded cross-process lock for one window's badge/running state.
# tmux's `wait-for -L` mutex has no owner association, so a killed hook can
# strand it for the server lifetime. An atomic directory records PID, age and
# an ownership token; dead/old owners are reclaimed, waits time out instead of
# hanging hooks forever, and a socket-local fallback keeps badging available
# when the normal notification state directory is not writable.
TMUX_RUNNING_LOCK_DIR="$HOME/.claude/notifications/state/running-locks"
TMUX_RUNNING_LOCK_TIMEOUT_MS="${CODE_NOTIFY_TMUX_LOCK_TIMEOUT_MS:-2000}"
TMUX_RUNNING_LOCK_STALE_SECONDS="${CODE_NOTIFY_TMUX_LOCK_STALE_SECONDS:-30}"
[[ "$TMUX_RUNNING_LOCK_TIMEOUT_MS" =~ ^[0-9]+$ ]] || TMUX_RUNNING_LOCK_TIMEOUT_MS=2000
[[ "$TMUX_RUNNING_LOCK_STALE_SECONDS" =~ ^[0-9]+$ ]] || TMUX_RUNNING_LOCK_STALE_SECONDS=30
(( TMUX_RUNNING_LOCK_TIMEOUT_MS > 0 )) || TMUX_RUNNING_LOCK_TIMEOUT_MS=2000
(( TMUX_RUNNING_LOCK_STALE_SECONDS > 0 )) || TMUX_RUNNING_LOCK_STALE_SECONDS=30

tmux_running_transition_lock_fallback_dir() {
    local socket_path socket_dir
    socket_path="${TMUX%%,*}"
    socket_dir="${socket_path%/*}"
    if [[ -n "$socket_dir" ]] && [[ "$socket_dir" != "$socket_path" ]]; then
        printf '%s/.code-notify-running-locks' "$socket_dir"
        return 0
    fi
    tmux_running_transition_lock_shared_tmp_dir
}

tmux_running_transition_lock_shared_tmp_dir() {
    local uid
    uid="${UID:-$(id -u 2>/dev/null || printf 'user')}"
    printf '%s/code-notify-%s/running-locks' "${TMPDIR:-/tmp}" "$uid"
}

# A fallback can live below a shared temporary directory. Never follow a
# pre-planted final symlink or reuse a directory owned by another user (or one
# whose group/other permissions expose it). Re-check after mkdir so a race at
# creation time cannot silently substitute an unsafe path.
tmux_running_transition_lock_dir_secure() {
    local dir="$1" mode numeric
    [[ -d "$dir" ]] && [[ ! -L "$dir" ]] && [[ -O "$dir" ]] || return 1
    mode=$(stat -f '%Lp' "$dir" 2>/dev/null) || mode=$(stat -c '%a' "$dir" 2>/dev/null) || return 1
    [[ "$mode" =~ ^[0-7]{3,4}$ ]] || return 1
    numeric=$((8#$mode))
    (( (numeric & 077) == 0 ))
}

tmux_running_transition_lock_prepare_fallback() {
    local dir="$1" parent
    parent="${dir%/*}"
    [[ -n "$parent" ]] && [[ "$parent" != "$dir" ]] || return 1

    # Create one level at a time. `mkdir -p` would follow an attacker-planted
    # symlink in the per-user component before the final-path check could see
    # it. Both the socket directory and TMPDIR already exist, so the immediate
    # parent is the only intermediate component this fallback owns.
    if [[ ! -e "$parent" ]] && [[ ! -L "$parent" ]]; then
        ( umask 077; mkdir "$parent" ) 2>/dev/null || return 1
    fi
    tmux_running_transition_lock_dir_secure "$parent" || return 1

    if [[ ! -e "$dir" ]] && [[ ! -L "$dir" ]]; then
        ( umask 077; mkdir "$dir" ) 2>/dev/null || return 1
    fi
    tmux_running_transition_lock_dir_secure "$dir"
}

# Prefer the directory beside the tmux socket, but a custom socket may itself
# live directly in a shared directory (for example /tmp). If that candidate
# fails the ownership/mode checks, fall through to the private per-user temp
# hierarchy rather than disabling badges.
tmux_running_transition_lock_select_fallback() {
    local candidate shared
    candidate=$(tmux_running_transition_lock_fallback_dir) || return 1
    if tmux_running_transition_lock_prepare_fallback "$candidate"; then
        TMUX_RUNNING_FALLBACK_DIR="$candidate"
        return 0
    fi
    shared=$(tmux_running_transition_lock_shared_tmp_dir) || return 1
    [[ "$shared" != "$candidate" ]] || return 1
    tmux_running_transition_lock_prepare_fallback "$shared" || return 1
    TMUX_RUNNING_FALLBACK_DIR="$shared"
    return 0
}

tmux_running_transition_lock_path() {
    local window_id="$1" base_dir="${2:-$TMUX_RUNNING_LOCK_DIR}" socket_base
    socket_base="${TMUX%%,*}"
    socket_base="${socket_base##*/}"
    socket_base="${socket_base//[^A-Za-z0-9_.-]/_}"
    printf '%s/%s.%s.lock' "$base_dir" "${socket_base:-default}" "$window_id"
}

tmux_running_transition_lock_mtime() {
    local path="$1" value
    value=$(stat -f '%m' "$path" 2>/dev/null) || value=$(stat -c '%Y' "$path" 2>/dev/null) || return 1
    [[ "$value" =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$value"
}

tmux_running_transition_lock_is_stale() {
    local lockdir="$1" owner created now mtime
    [[ -d "$lockdir" ]] || return 1
    if [[ -r "$lockdir/pid" ]]; then
        read -r owner created _ < "$lockdir/pid" 2>/dev/null || true
    fi
    if [[ "$owner" =~ ^[0-9]+$ ]] && ! kill -0 "$owner" 2>/dev/null; then
        return 0
    fi
    now=$(date +%s)
    if [[ "$owner" =~ ^[0-9]+$ ]]; then
        [[ "$created" =~ ^[0-9]+$ ]] &&
            (( now - created >= TMUX_RUNNING_LOCK_STALE_SECONDS ))
        return
    fi
    mtime=$(tmux_running_transition_lock_mtime "$lockdir") || return 1
    (( now - mtime >= TMUX_RUNNING_LOCK_STALE_SECONDS ))
}

# Claim the per-generation reclaim gate. It uses the same tokenized directory
# shape as the main lock so a reclaimer killed in this tiny critical section
# delays recovery only until the stale threshold instead of wedging the window
# forever. Removing a stale gate cannot expose a second main-lock owner: every
# main candidate checks for the gate immediately after mkdir, and the gate
# winner revalidates the main generation before deleting it.
tmux_running_transition_reclaim_gate_acquire() {
    local reclaimdir="$1" now token
    if ! lock_mkdir "$reclaimdir"; then
        if tmux_running_transition_lock_is_stale "$reclaimdir"; then
            rm -f "$reclaimdir/pid" 2>/dev/null || true
            rmdir "$reclaimdir" 2>/dev/null || true
        fi
        return 1
    fi
    now=$(date +%s)
    token="$$.$now.${RANDOM:-0}.${RANDOM:-0}"
    if ! ( umask 077; printf '%s %s %s' "$$" "$now" "$token" > "$reclaimdir/pid" ); then
        rm -f "$reclaimdir/pid" 2>/dev/null || true
        rmdir "$reclaimdir" 2>/dev/null || true
        return 1
    fi
    TMUX_RUNNING_TRANSITION_LOCKDIR="$reclaimdir"
    TMUX_RUNNING_TRANSITION_LOCKTOKEN="$token"
    return 0
}

tmux_running_transition_lock_acquire() {
    local window_id="$1" base_dir lockdir reclaimdir
    local token now attempts=0
    local max_attempts=$(( (TMUX_RUNNING_LOCK_TIMEOUT_MS + 9) / 10 ))

    base_dir="$TMUX_RUNNING_LOCK_DIR"
    if { [[ ! -d "$base_dir" ]] && ! mkdir -p "$base_dir" 2>/dev/null; } ||
        [[ ! -w "$base_dir" ]]; then
        tmux_running_transition_lock_select_fallback || return 1
        base_dir="$TMUX_RUNNING_FALLBACK_DIR"
    fi
    lockdir="$(tmux_running_transition_lock_path "$window_id" "$base_dir")"
    reclaimdir="${lockdir}.reclaim"

    while true; do
        if lock_mkdir "$lockdir"; then
            # A stale-owner reclaimer may have removed the preceding lock just
            # before this mkdir. It owns the adjacent gate until that removal
            # is complete; relinquish this still-empty candidate and retry so
            # the reclaimer can never mistake it for the stale generation.
            if [[ -e "$reclaimdir" ]] || [[ -L "$reclaimdir" ]]; then
                rmdir "$lockdir" 2>/dev/null || true
                # A reclaimer killed after removing the primary lock but before
                # releasing this gate would otherwise strand the window: every
                # later acquire re-creates the lock, sees the orphaned gate, and
                # relinquishes forever. Retire the gate once it ages out. Only a
                # dead/old owner is removed, so a live reclaimer keeps its gate.
                if tmux_running_transition_lock_is_stale "$reclaimdir"; then
                    rm -f "$reclaimdir/pid" 2>/dev/null || true
                    rmdir "$reclaimdir" 2>/dev/null || true
                fi
                attempts=$((attempts + 1))
                (( attempts < max_attempts )) || return 1
                sleep 0.01
                continue
            fi
            break
        fi

        # The directory was chosen once, above, and is never switched here.
        # A failed mkdir with no lock left behind looks the same whether the
        # holder just released or the directory rejects mkdir (ACLs, a
        # permission change): switching to another directory in the first
        # case would let two holders run at once. A directory that keeps
        # rejecting mkdir simply runs out the attempts below.
        attempts=$((attempts + 1))
        if (( attempts % 10 == 0 )) &&
            tmux_running_transition_lock_is_stale "$lockdir"; then
            # Only one waiter may reclaim, and it must revalidate after taking
            # the gate. A waiter that merely observed the old owner can never
            # delete a lock another waiter recreated in the meantime.
            if tmux_running_transition_reclaim_gate_acquire "$reclaimdir"; then
                local reclaim_lock="$TMUX_RUNNING_TRANSITION_LOCKDIR"
                local reclaim_token="$TMUX_RUNNING_TRANSITION_LOCKTOKEN"
                if tmux_running_transition_lock_is_stale "$lockdir"; then
                    rm -f "$lockdir/pid" 2>/dev/null || true
                    rmdir "$lockdir" 2>/dev/null || true
                fi
                tmux_running_transition_lock_release "$reclaim_lock" "$reclaim_token"
            fi
            continue
        fi
        (( attempts < max_attempts )) || return 1
        sleep 0.01
    done

    now=$(date +%s)
    token="$$.$now.${RANDOM:-0}.${RANDOM:-0}"
    if ! ( umask 077; printf '%s %s %s' "$$" "$now" "$token" > "$lockdir/pid" ); then
        rm -f "$lockdir/pid" 2>/dev/null || true
        rmdir "$lockdir" 2>/dev/null || true
        return 1
    fi
    TMUX_RUNNING_TRANSITION_LOCKDIR="$lockdir"
    TMUX_RUNNING_TRANSITION_LOCKTOKEN="$token"
    return 0
}

tmux_running_transition_lock_release() {
    local lockdir="$1" token="${2:-}" owner created current_token
    [[ -n "$lockdir" ]] && [[ -n "$token" ]] || return 0
    if [[ -r "$lockdir/pid" ]]; then
        read -r owner created current_token < "$lockdir/pid" 2>/dev/null || true
    fi
    [[ "$current_token" == "$token" ]] || return 0
    rm -f "$lockdir/pid" 2>/dev/null || true
    rmdir "$lockdir" 2>/dev/null || true
}

# The UserPromptSubmit fast path: the user just handed the caller's window
# more work, so the pending event badge clears (the engage-clear) and the
# running marker replaces it. This runs synchronously on every prompt
# submission, so it is built around a single target capture — static mode
# swaps the badge icon in place (one rename) instead of clear-restore
# followed by a re-badge, and stale cleanup is left to the scheduled timer.
tmux_prompt_submit() {
    tmux_focus_available || return 0
    tmux_sessions_line_heal
    if ! tmux_running_enabled; then
        # Running indicator disabled: just the engage-clear. Intentionally not
        # gated on tmux_badge_enabled — badges left from before the feature
        # was disabled should still clear.
        tmux_badge_clear_current
        tmux_wait_clear_current
        return 0
    fi

    local target session_id window_id pane_id
    target=$(tmux_focus_capture_target) || return 0
    read -r session_id window_id pane_id <<< "$target"
    local window_re='^@[0-9]+$'
    [[ "$window_id" =~ $window_re ]] || return 0

    # Serialize the queued-successor handoff with terminal teardown. Without
    # this lock, Stop can observe no hint, then let this submission write the
    # hint and a fresh epoch, and finally unset that fresh epoch. Keeping the
    # complete marker/badge transition inside the same per-window lock also
    # prevents either side from clearing the rendering applied by the other.
    tmux_running_transition_lock_acquire "$window_id" || return 0
    local transition_lock="$TMUX_RUNNING_TRANSITION_LOCKDIR"
    local transition_token="$TMUX_RUNNING_TRANSITION_LOCKTOKEN"
    local prev_delegated
    prev_delegated=$(tmux show-options -wqv -t "$window_id" @code_notify_delegated 2>/dev/null)
    tmux set-option -wu -t "$window_id" @code_notify_delegated 2>/dev/null

    # A submission that arrives while this window's running marker is still
    # up means the ending turn has a queued successor: hook processes run
    # concurrently, so the older turn's Stop teardown can execute after this
    # prompt armed the indicator — and nothing between a Stop and the next
    # UserPromptSubmit re-lights it (tool hooks are resume-gated). Leave a
    # hint for that Stop to consume so the successor turn keeps its
    # indicator. A marker lingering from an interrupted turn (Esc emits no
    # Stop) sets a false hint, whose consuming Stop would otherwise strand the
    # indicator; tmux_running_stop arms a settle watch on that preserve so the
    # sweep reconciles it once the pane proves idle, rather than waiting on the
    # native idle reminder or the TTL.
    #
    # Deliberately NOT gated on how the pane looks or on how long it has held
    # still. Codex draws no working row at all while it streams an answer (the
    # row is replaced by the growing text, not scrolled off — measured at 13 of
    # 19 seconds on a live turn), and a stall inside that phase looks exactly
    # like a turn that ended. Refusing the hint there would leave a genuine
    # queued successor with no indicator and a stale completion badge for its
    # whole run: unbounded, and pointing the wrong way (idle while working),
    # against a bounded few-second badge delay for the false-hint case.
    #
    # A marker kept up for delegated work belongs to no turn: its Stop already
    # ran, so it sets no hint. It keeps an existing hint, though. A delegate
    # Stop can land after a queued prompt set one (the prompt hook is the
    # cheaper of the two), and that Stop skips the teardown that consumes it.
    # The hint then still guards the running turn; clearing it here would let
    # that turn's Stop, once the delegate retires, run a later queued
    # successor dark. The hint keeps its original epoch, so its TTL still
    # holds, and a preserve it causes with no successor running is retired by
    # the settle watch the consuming Stop arms.
    local prev_running now_epoch
    now_epoch="$(date +%s)"
    prev_running=$(tmux show-options -wqv -t "$window_id" @code_notify_running 2>/dev/null)
    if [[ -z "$prev_delegated" ]] && [[ "$prev_running" =~ ^[0-9]+$ ]] &&
        (( now_epoch - prev_running < TMUX_RUNNING_TTL )); then
        tmux set-option -w -t "$window_id" @code_notify_queued_prompt "$now_epoch" 2>/dev/null
    elif [[ -z "$prev_delegated" ]]; then
        tmux set-option -wu -t "$window_id" @code_notify_queued_prompt 2>/dev/null
    fi

    local spinner=0
    if tmux_running_spinner_enabled; then
        spinner=1
        # No rename in spinner mode: drop the event badge — before the running
        # marker below, so no repaint ever shows spinner and badge together.
        tmux_badge_clear_locked "$window_id"
    fi
    if ! tmux set-option -w -t "$window_id" @code_notify_running "$now_epoch" 2>/dev/null; then
        tmux_running_transition_lock_release "$transition_lock" "$transition_token"
        return 0
    fi
    tmux_running_gen_set "$window_id" "$now_epoch"
    # Drop the input pause and the idle watch in one tmux call (the same
    # clears as tmux_idle_watch_disarm and the pause teardown).
    tmux set-option -wu -t "$window_id" @code_notify_resume_pending \; \
        set-option -wu -t "$window_id" @code_notify_question \; \
        set-option -wu -t "$window_id" @code_notify_pause_fp \; \
        set-option -wu -t "$window_id" @code_notify_idle_watch 2>/dev/null
    tmux_resume_flag_clear "$window_id"
    tmux_running_settle_arm "$window_id" "$TMUX_PANE"
    tmux_running_dialog_arm "$window_id" "$TMUX_PANE"
    tmux_running_interrupt_arm "$window_id" "$TMUX_PANE" "${1:-}"
    if (( spinner )); then
        # Arm the snippet (a show-options no-op when already armed).
        tmux_agent_exit_track "$window_id"
        tmux_spinner_arm
    else
        tmux_badge_set_locked "$TMUX_RUNNING_ICON" running "$TMUX_PANE" skip "$window_id" || true
    fi
    tmux_running_transition_lock_release "$transition_lock" "$transition_token"
    tmux_running_schedule_sweep $((TMUX_RUNNING_TTL + 2))
    return 0
}

# Unmark the caller's window: the agent emitted a terminating event. Drops the
# epoch, clears the rename marker if (and only if) the window still carries
# one — an event badge that replaced it in the meantime is left alone — and
# retires the spinner interval when this was the last running window.
#
# Pass "consume-queued-prompt" as $1 from genuine turn-end events (the
# notifier's stop/error path). When UserPromptSubmit left a queued-prompt
# hint — a submission arrived while this window's marker was still up — the
# ending turn has a successor already armed, so the teardown is skipped and
# the hint consumed: one hint covers one Stop, and the successor's own Stop
# clears normally. Callers that take the indicator down for other reasons
# (input pauses, auth completion, synthetic sweeps) must not pass the flag —
# a pending hint describes a future Stop, not their event.
#
# Pass "pause" from an input pause. A window with an open blocking question is
# already waiting, so this changes nothing there: another request does not
# answer the question.
# shellcheck disable=SC2120  # the flag is passed by notifier.sh, not this file
tmux_running_stop() {
    local honor_queued="${1:-}"
    # Out-param for notifier.sh: a preserved successor must keep its running
    # rendering instead of receiving this Stop's terminal badge.
    TMUX_RUNNING_STOP_PRESERVED=0
    # Out-param for notifier.sh: this run is a synthetic child whose scheduled
    # world no longer exists, so it changed nothing and must deliver nothing.
    TMUX_RUNNING_GUARD_REJECTED=0
    tmux_focus_available || return 0
    local target session_id window_id pane_id
    target=$(tmux_focus_capture_target) || return 0
    read -r session_id window_id pane_id <<< "$target"
    local window_re='^@[0-9]+$'
    [[ "$window_id" =~ $window_re ]] || return 0
    if ! tmux_running_transition_lock_acquire "$window_id"; then
        # A guarded child that cannot take the lock cannot prove its run is
        # still the current one. An unverifiable synthetic alert is dropped;
        # an ordinary hook keeps the existing behaviour of skipping the
        # transition and leaving the marker to the TTL sweep.
        if [[ -n "${CODE_NOTIFY_TMUX_GUARD_WINDOW:-}" ]]; then
            TMUX_RUNNING_GUARD_REJECTED=1
        fi
        return 0
    fi
    local transition_lock="$TMUX_RUNNING_TRANSITION_LOCKDIR"
    local transition_token="$TMUX_RUNNING_TRANSITION_LOCKTOKEN"
    # Check-and-act: from here to the mutations below nothing else can touch
    # this window, so a guard that holds now still holds when they land.
    if ! tmux_running_guard_admits_locked "$window_id"; then
        TMUX_RUNNING_GUARD_REJECTED=1
        tmux_running_transition_lock_release "$transition_lock" "$transition_token"
        return 0
    fi
    if [[ "$honor_queued" == pause ]] &&
        [[ -n "$(tmux show-options -wqv -t "$window_id" @code_notify_question 2>/dev/null)" ]]; then
        tmux_running_transition_lock_release "$transition_lock" "$transition_token"
        return 0
    fi
    if [[ "$honor_queued" == interrupt ]]; then
        # Under the transition lock, reject late hooks from a previous turn
        # or another pane. A completed turn's badge and idle watch stay intact.
        local owner running pending
        IFS='|' read -r owner running pending <<< "$(tmux display-message -p -t "$window_id" \
            '#{@code_notify_codex_turn}|#{@code_notify_running}|#{@code_notify_resume_pending}' 2>/dev/null)"
        # Blocking questions have a pane flag but no resume poll snapshot.
        if [[ -z "${2:-}" || "$owner" != "$pane_id:$2" ]] ||
            [[ -z "$running" && ( -z "$pending" || ! -e "$(tmux_resume_flag_path "$window_id").$pane_id" ) ]]; then
            tmux_running_transition_lock_release "$transition_lock" "$transition_token"
            return 0
        fi
        tmux set-option -wu -t "$window_id" @code_notify_codex_turn \; \
            set-option -wu -t "$window_id" @code_notify_queued_prompt 2>/dev/null
        if [[ -z "$running" ]]; then
            tmux_badge_clear_locked "$window_id"
        fi
    elif [[ "$honor_queued" == "consume-queued-prompt" ]]; then
        local queued now_queued
        queued=$(tmux show-options -wqv -t "$window_id" @code_notify_queued_prompt 2>/dev/null)
        if [[ "$queued" =~ ^[0-9]+$ ]]; then
            tmux set-option -wu -t "$window_id" @code_notify_queued_prompt 2>/dev/null
            now_queued="$(date +%s)"
            if (( now_queued - queued < TMUX_RUNNING_TTL )); then
                # shellcheck disable=SC2034  # out-param read by notifier.sh
                TMUX_RUNNING_STOP_PRESERVED=1
                # The hint bets a successor turn is (or is about to be) running,
                # so keep the indicator. That bet is wrong for a FALSE hint: a
                # marker lingering from an interrupted turn (Esc/Ctrl-C emit no
                # Stop) makes the next prompt's UserPromptSubmit set a hint that
                # this same turn's only Stop then consumes, stranding the
                # indicator until idle_prompt (~a minute, and only if enabled)
                # or the 4h TTL. Arm a settle watch as the safety net: if the
                # pane holds still — no successor is actually running — the
                # agent-exit sweep retires the marker and applies the terminal
                # badge this Stop withheld. Badge only: the toast, sound and
                # voice already went out with this Stop (the preserve gates
                # nothing but the badge), so the reconcile must not deliver
                # the completion a second time. A genuine successor keeps
                # repainting (Claude/Codex animate an elapsed counter while
                # working) so the watch never fires, and that turn's own Stop
                # disarms it. Force past TMUX_SETTLE_AGENTS: this verifies any
                # agent's preserve, not just the no-stop ones.
                tmux_running_settle_arm "$window_id" "$pane_id" force
                tmux_running_transition_lock_release "$transition_lock" "$transition_token"
                return 0
            fi
        fi
    fi
    # A genuine terminal event must also retire a stale "waiting for input"
    # marker. tmux_running_pause_for_input sets it again after this cleanup,
    # and the notifier's stop path re-arms the idle watch after it.
    # The tracked agent PID is deliberately NOT dropped here: the event badge
    # this event leaves behind is cleaned by the agent-exit sweep, and not
    # every path through here can re-track it — badge-set skips a visible
    # window, and a synthetic notifier run (idle nudge, settle completion)
    # has no agent ancestry to re-resolve the PID from. An untrack that
    # nothing re-arms would orphan that badge forever once the agent exits.
    if [[ "$honor_queued" == consume-queued-prompt ]]; then
        tmux set-option -wu -t "$window_id" @code_notify_codex_turn \; \
            set-option -wu -t "$window_id" @code_notify_question \; \
            set-option -wu -t "$window_id" @code_notify_resume_pending 2>/dev/null
    else
        tmux set-option -wu -t "$window_id" @code_notify_question \; \
            set-option -wu -t "$window_id" @code_notify_resume_pending 2>/dev/null
    fi
    tmux_resume_flag_clear "$window_id"
    tmux set-option -wu -t "$window_id" @code_notify_pause_fp 2>/dev/null
    tmux_running_settle_disarm "$window_id"
    tmux_idle_watch_disarm "$window_id"
    tmux set-option -wu -t "$window_id" @code_notify_dialog_grace 2>/dev/null
    local since mode
    since=$(tmux show-options -wqv -t "$window_id" @code_notify_running 2>/dev/null)
    if [[ -n "$since" ]]; then
        tmux set-option -wu -t "$window_id" @code_notify_running 2>/dev/null
        tmux_running_gen_clear "$window_id"
        mode=$(tmux show-options -wqv -t "$window_id" @code_notify_clear_mode 2>/dev/null)
        if [[ "$mode" == "running" ]]; then
            tmux_badge_clear_locked "$window_id"
        fi
    fi
    tmux_spinner_disarm_if_idle
    if [[ -n "$since" ]] && tmux_running_spinner_enabled; then
        # Dropping the marker does not repaint the status line by itself, so
        # the spinner would linger until the next interval tick — or the event
        # badge's rename, which some stops never send (badge-set skips the
        # visible window). One status-only refresh makes the stop transition
        # as immediate as the start one. After disarm-if-idle so the repaint
        # sees the final state. Best-effort: targets the session's attached
        # client, and a detached session simply has no client to refresh.
        tmux refresh-client -S 2>/dev/null
    fi
    tmux_running_transition_lock_release "$transition_lock" "$transition_token"
    return 0
}

# The notifier's per-tool-call hooks (PreToolUse/PostToolUse) only need to do
# work while some window is paused for input, yet learning "nothing pending"
# from the tmux server costs two client round-trips plus sourcing this library
# on every tool call. Mirror the pause state into a flag file per paused
# window so the hook can stat a directory before sourcing anything (see the
# fast gate in notifier.sh). The flag is advisory in both directions: a stale
# flag only routes hooks through the full path below (the pre-flag behavior),
# and a lost flag is healed by the resume poll, which resumes paused windows
# on its own. Flags are scoped by server socket basename so hooks on one
# server don't pay for a pause on another, and named
# "<socket>.<window>.<pane>" after the pane that paused, so a pause in one
# window does not send every other window's tool hooks down the slow path.
# Clearing goes by window and takes every pane's flag with it.
TMUX_RESUME_FLAG_DIR="$HOME/.claude/notifications/state/resume-pending"

tmux_resume_flag_path() {
    local window_id="$1" socket_base
    socket_base="${TMUX%%,*}"
    socket_base="${socket_base##*/}"
    printf '%s/%s.%s' "$TMUX_RESUME_FLAG_DIR" "${socket_base:-default}" "$window_id"
}

tmux_resume_flag_set() {
    local window_id="$1" pane_id="${2:-}"
    local pane_re='^%[0-9]+$'
    mkdir -p "$TMUX_RESUME_FLAG_DIR" 2>/dev/null || return 0
    # Orphan GC: a window killed mid-pause takes @code_notify_resume_pending
    # with it, so no clear site ever fires for its flag. Anything older than
    # the running-marker TTL is certainly dead; a stale flag only costs the
    # slow path, so this coarse bound is enough and runs on the rare pause
    # event rather than in the per-tool-call hooks.
    find "$TMUX_RESUME_FLAG_DIR" -type f -mmin +$((TMUX_RUNNING_TTL / 60)) \
        -delete 2>/dev/null
    # Without a valid pane id, fall back to the bare window flag. The
    # notifier's gate looks for pane-named flags only, so tool hooks ignore
    # it.
    if [[ "$pane_id" =~ $pane_re ]]; then
        : > "$(tmux_resume_flag_path "$window_id").$pane_id" 2>/dev/null
    else
        : > "$(tmux_resume_flag_path "$window_id")" 2>/dev/null
    fi
    return 0
}

tmux_resume_flag_clear() {
    local window_id="$1" path
    path="$(tmux_resume_flag_path "$window_id")"
    rm -f "$path" "$path".* 2>/dev/null
    return 0
}

# An input/approval request pauses the current turn. Remember that state after
# taking down the running indicator so the next tool lifecycle event can put it
# back once the user has answered. A separate option is essential: PostToolUse
# fires after every tool, so using the absence of @code_notify_running alone
# would incorrectly mark completed or idle turns as active.
#
# Pass "watch" as $1 for answerable mid-turn dialogs (permission prompts, MCP
# elicitations), where answering resumes the turn without any hook firing:
# those additionally arm the activity poll (see TMUX_RESUME_POLL_SECONDS).
# Pauses that merely mark an idle agent (idle reminders) must not watch — no
# turn is running, so any pane activity after them (clicking the toast focuses
# and repaints the TUI, typing the next prompt echoes) would light the spinner
# with nothing going on.
#
# Pass "question" and the hook payload for a blocking Codex question. Its id in
# @code_notify_question limits what ends the wait (see tmux_question_answered).
# Later requests leave that pause as it is; a watched one only adds its pane's
# flag, so that the window can go on waiting for it after the answer.
tmux_running_pause_for_input() {
    local watch="${1:-}" question_id=""
    tmux_focus_available || return 0
    if [[ "$watch" == question ]]; then
        question_id=$(tmux_question_id "${2:-}")
        tmux_running_stop
    else
        tmux_running_stop pause
    fi
    # The stop above rejected this synthetic child under the lock: the run it
    # was scheduled against is gone, so there is no pause to park either.
    if [[ "${TMUX_RUNNING_GUARD_REJECTED:-0}" == "1" ]]; then
        return 0
    fi

    local target session_id window_id pane_id
    target=$(tmux_focus_capture_target) || return 0
    read -r session_id window_id pane_id <<< "$target"
    local window_re='^@[0-9]+$'
    [[ "$window_id" =~ $window_re ]] || return 0

    # Rejection rows are an Antigravity-only signal. Capture their retained-
    # history baseline before taking the window transition lock so even a
    # very large history cannot hold up concurrent hooks for this window.
    # Other agents skip the history capture entirely. The agent rides in the
    # packed pause snapshot because the timer process cannot reconstruct it.
    local pane_re='^%[0-9]+$' schedule_poll=0 watch_enabled=0
    local pause_agent="${CODE_NOTIFY_TMUX_AGENT_NAME:-}" cancel_baseline="-"
    [[ "$pause_agent" =~ ^[A-Za-z0-9_-]+$ ]] || pause_agent=""
    if [[ "$watch" == "watch" ]] && [[ "$pane_id" =~ $pane_re ]] && tmux_running_enabled; then
        watch_enabled=1
        if tmux_resume_poll_cancel_enabled "$pause_agent"; then
            if tmux_resume_poll_cancel_history_count "$pane_id"; then
                cancel_baseline="${TMUX_RESUME_POLL_CANCEL_COUNT:-0}"
                [[ "$cancel_baseline" =~ ^[0-9]+$ ]] || cancel_baseline="-"
            fi
        else
            cancel_baseline=0
        fi
    fi

    # Re-acquire: the stop above releases the lock before returning, so a
    # queued prompt (or a poll resume) can claim the window in the gap. Writing
    # the pause state unlocked would resurrect a wait that successor turn just
    # cleared, leaving a live run carrying a pending pause and a resume poll
    # watching a pane nothing is waiting on. A window that is running again is
    # no longer this event's to pause: leave it whole and let the notifier's
    # badge guard skip painting over it. This also covers the stop that never
    # happened at all — it returns 0 when the lock times out.
    tmux_running_transition_lock_acquire "$window_id" || return 0
    local transition_lock="$TMUX_RUNNING_TRANSITION_LOCKDIR"
    local transition_token="$TMUX_RUNNING_TRANSITION_LOCKTOKEN"
    local since now
    since=$(tmux show-options -wqv -t "$window_id" @code_notify_running 2>/dev/null)
    now=$(date +%s)
    if [[ "$since" =~ ^[0-9]+$ ]] && (( now - since < TMUX_RUNNING_TTL )); then
        tmux_running_transition_lock_release "$transition_lock" "$transition_token"
        return 0
    fi
    if [[ -z "$question_id" ]] &&
        [[ -n "$(tmux show-options -wqv -t "$window_id" @code_notify_question 2>/dev/null)" ]]; then
        [[ "$watch" != watch ]] || tmux_resume_flag_set "$window_id" "$pane_id"
        tmux_running_transition_lock_release "$transition_lock" "$transition_token"
        return 0
    fi
    # A real notification for a known queued ask supersedes the synthetic
    # post-rejection dialog watch. Retire its grace before arming this pause so
    # the sweep cannot deliver a duplicate permission_prompt for the dialog
    # this hook already announced.
    tmux set-option -wu -t "$window_id" @code_notify_dialog_grace 2>/dev/null
    if [[ -n "$question_id" ]]; then
        tmux set-option -w -t "$window_id" @code_notify_resume_pending "$now" \; \
            set-option -w -t "$window_id" @code_notify_question "$question_id" 2>/dev/null
    else
        tmux set-option -w -t "$window_id" @code_notify_resume_pending "$now" 2>/dev/null
    fi
    tmux_resume_flag_set "$window_id" "$pane_id"
    # The answer itself emits no hook (see TMUX_RESUME_POLL_SECONDS), so watch
    # the pane while the dialog is outstanding. The deferred snapshot is the
    # settled dialog as rendered: the poll resumes only when pane CONTENT
    # changes on consecutive ticks (see tmux_resume_poll_sweep), because
    # #{window_activity} alone also advances on a mere glance — selecting the
    # window delivers a focus event and the TUI repaints, identically — and a
    # single content change can just be the dialog rendering late (this hook
    # fires before the dialog UI). The snapshot option doubles as the watch
    # flag: pauses without it (idle reminders) are never resumed by the poll.
    if (( watch_enabled )); then
        # Do not snapshot synchronously inside the notification hook. While
        # this command is running, Claude/Codex renders the hook's transient
        # status message alongside the still-unanswered dialog; its removal
        # would otherwise look like an answer at the first poll and replace
        # the waiting badge with the running indicator. The decline-marker
        # COUNT is safe to capture before the lock: the hook status cannot
        # create that exact TUI line, and recording the count makes a later
        # rejection a transition instead of mistaking an older declined card
        # for this request's answer. The first poll still records the content
        # checksum only after the hook UI has settled. "-" means the
        # synchronous capture failed and the first successful poll must
        # establish the baseline without cancelling.
        local pause_gen
        # Seconds are not a request identity: parallel asks can pause the same
        # pane more than once inside one epoch. Pack a unique generation into
        # the snapshot so a late rejection poll cannot consume its successor.
        pause_gen="$$.$now.${RANDOM:-0}.${RANDOM:-0}"
        tmux set-option -w -t "$window_id" @code_notify_pause_fp \
            "$pane_id,$cancel_baseline,$pause_gen,$pause_agent" 2>/dev/null
        schedule_poll=1
    else
        # No watch: drop any earlier snapshot instead of letting an alive poll
        # chain (serving another window) resume this window on a later change.
        tmux set-option -wu -t "$window_id" @code_notify_pause_fp 2>/dev/null
    fi
    tmux_running_transition_lock_release "$transition_lock" "$transition_token"
    # Outside the window lock: the poll is one server-global timer chain, and
    # arming it costs a run-shell round trip no transition should wait behind.
    if (( schedule_poll )); then
        tmux_resume_poll_schedule
    fi
    return 0
}

# PreToolUse/PostToolUse hooks call this after a user action. It is a no-op
# unless the same window previously emitted an input/approval request, so the
# extra hook events never create a spinner for unrelated tool completions.
# While a blocking Codex question is open, only that question's own result ends
# the wait, so the hook payload on stdin is read then.
tmux_running_resume_after_input() {
    tmux_focus_available || return 0

    local target session_id window_id pane_id wait_state payload=""
    target=$(tmux_focus_capture_target) || return 0
    read -r session_id window_id pane_id <<< "$target"
    local window_re='^@[0-9]+$'
    [[ "$window_id" =~ $window_re ]] || return 0
    wait_state=$(tmux_resume_wait_state "$window_id")
    [[ -n "${wait_state%%|*}" ]] || return 0
    if [[ -n "${wait_state#*|}" ]]; then
        [[ -t 0 ]] || payload=$(cat 2>/dev/null)
        tmux_question_answered "${wait_state#*|}" "$payload" || return 0
    fi

    tmux_running_start resume "$wait_state"
    return 0
}

# "<pause epoch>|<open question>" for a window. The question is its
# tool_use_id, or "-" when the payload had none.
tmux_resume_wait_state() {
    tmux display-message -p -t "$1" \
        '#{@code_notify_resume_pending}|#{@code_notify_question}' 2>/dev/null
}

# True when payload $2 is the PostToolUse of open question $1. No other hook
# proves an answer: subagents share the pane, and code mode can run another
# tool of the parent turn while the question is open. A question that ends
# without a PostToolUse waits for the next prompt, Stop or Interrupt.
#
# The raw payload is matched so that a subagent's tool hooks start no JSON
# parser. Quotes inside JSON strings are escaped, and the fields may come in
# any order.
tmux_question_answered() {
    local question_id="$1" payload="$2"
    local event_re='"hook_event_name"[[:space:]]*:[[:space:]]*"PostToolUse"'
    local tool_re='"tool_name"[[:space:]]*:[[:space:]]*"(functions[.])?request_user_input"'
    local agent_re='"agent_id"[[:space:]]*:[[:space:]]*"[^"]'
    [[ "$payload" =~ $event_re && "$payload" =~ $tool_re ]] || return 1
    [[ ! "$payload" =~ $agent_re ]] || return 1
    [[ "$question_id" == "-" ]] ||
        [[ "$(tmux_question_id "$payload")" == "$question_id" ]]
}

# The tool_use_id of a question payload, or "-" when it has none that is safe
# to store in a tmux option.
tmux_question_id() {
    local id_re='"tool_use_id"[[:space:]]*:[[:space:]]*"([A-Za-z0-9_-]+)"'
    if [[ "$1" =~ $id_re ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    else
        printf '%s' "-"
    fi
}

# The wait of pane $2 is over. If another pane of the window left a flag for its
# own approval, keep the window waiting for that pane, with the badge it has,
# and watch the pane for an answer that emits no hook. Fails when there is no
# such pane. Only approvals during a question leave a flag beside another
# pane's. One that was already resolved keeps the window waiting until its pane
# works again or its next event.
tmux_wait_hand_over_locked() {
    local window_id="$1" pane_id="$2" path flag other
    path="$(tmux_resume_flag_path "$window_id")"
    for flag in "$path".%*; do
        other="${flag##*.}"
        [[ -e "$flag" && "$other" != "$pane_id" ]] || continue
        [[ "$(tmux display-message -p -t "$other" '#{window_id}' 2>/dev/null)" == "$window_id" ]] || continue
        tmux set-option -w -t "$window_id" @code_notify_resume_pending "$(date +%s)" \; \
            set-option -wu -t "$window_id" @code_notify_question 2>/dev/null
        # Like any pause, watched only with the running indicator enabled.
        if tmux_running_enabled; then
            tmux set-option -w -t "$window_id" @code_notify_pause_fp "$other" 2>/dev/null
        fi
        rm -f "$path.$pane_id" 2>/dev/null
        return 0
    done
    return 1
}

# With the running indicator disabled, starting work clears the badge without
# a full transition. Drop the wait behind that badge too, or every later tool
# hook would find its flag and take the slow path.
tmux_wait_clear_current() {
    local wait_state window_id
    [[ -n "${TMUX:-}" && -n "${TMUX_PANE:-}" ]] || return 0
    wait_state=$(tmux display-message -p -t "$TMUX_PANE" \
        '#{window_id}|#{@code_notify_resume_pending}|#{@code_notify_question}' 2>/dev/null)
    window_id="${wait_state%%|*}"
    [[ "$window_id" =~ ^@[0-9]+$ && "$wait_state" != "$window_id||" ]] || return 0
    tmux set-option -wu -t "$window_id" @code_notify_resume_pending \; \
        set-option -wu -t "$window_id" @code_notify_question 2>/dev/null
    tmux_resume_flag_clear "$window_id"
    return 0
}

# Window-targeted variant of tmux_running_start for contexts with no pane of
# their own (the resume poll's run-shell payload). Skips agent-exit tracking —
# there is no hook-process ancestry to resolve a PID from here; the next real
# hook event re-tracks, and the TTL sweep covers runs that never get one.
#
# $2 is the pause epoch the poll acted on, $3 the pane it watched and $4 the
# snapshot it compared. A question, a later pause or a hand-over can take the
# window over while a poll tick is in flight, and that tick says nothing about
# the new wait. Fails when the window still waits for a watched pane.
tmux_running_resume_window() {
    local window_id="$1" expected_pending="${2:-}" pane_id="${3:-}" expected_pause_fp="${4:-}"
    tmux_running_enabled || return 0
    [[ "$window_id" =~ ^@[0-9]+$ ]] || return 0
    local transition_lock transition_token spinner=0
    tmux_running_transition_lock_acquire "$window_id" || return 0
    transition_lock="$TMUX_RUNNING_TRANSITION_LOCKDIR"
    transition_token="$TMUX_RUNNING_TRANSITION_LOCKTOKEN"
    if [[ -n "$(tmux show-options -wqv -t "$window_id" @code_notify_question 2>/dev/null)" ]]; then
        # Drop a snapshot that the tick may have written back.
        tmux set-option -wu -t "$window_id" @code_notify_pause_fp 2>/dev/null
        tmux_running_transition_lock_release "$transition_lock" "$transition_token"
        return 0
    fi
    if [[ -n "$expected_pending" ]] &&
        [[ "$(tmux show-options -wqv -t "$window_id" @code_notify_resume_pending 2>/dev/null)" != "$expected_pending" ]]; then
        tmux_running_transition_lock_release "$transition_lock" "$transition_token"
        return 1
    fi
    if [[ -n "$pane_id" ]]; then
        if [[ "$(tmux show-options -wqv -t "$window_id" @code_notify_pause_fp 2>/dev/null)" != "$expected_pause_fp" ]] ||
            tmux_wait_hand_over_locked "$window_id" "$pane_id"; then
            tmux_running_transition_lock_release "$transition_lock" "$transition_token"
            return 1
        fi
    fi
    if tmux_running_spinner_enabled; then
        spinner=1
        # Same shape as tmux_running_start: the waiting badge must not sit
        # next to a live spinner, so it clears before the marker lands.
        tmux_badge_clear_locked "$window_id"
    fi
    if ! tmux set-option -w -t "$window_id" @code_notify_running "$(date +%s)" 2>/dev/null; then
        tmux_running_transition_lock_release "$transition_lock" "$transition_token"
        return 0
    fi
    tmux_running_gen_set "$window_id"
    tmux set-option -wu -t "$window_id" @code_notify_resume_pending 2>/dev/null
    tmux_resume_flag_clear "$window_id"
    tmux set-option -wu -t "$window_id" @code_notify_pause_fp 2>/dev/null
    tmux_idle_watch_disarm "$window_id"
    # The dialog watch's context survives the pause (see
    # tmux_running_dialog_arm), but a sighting epoch recorded before it must
    # not carry into the resumed turn — a later dialog would fire without
    # its confirmation tick.
    tmux set-option -wu -t "$window_id" @code_notify_dialog_since 2>/dev/null
    tmux set-option -wu -t "$window_id" @code_notify_dialog_grace 2>/dev/null
    # Same for the interrupt watch's stillness baseline (see
    # TMUX_INTERRUPT_WATCH_AGENTS). This path relights the marker directly
    # rather than through tmux_running_start, so nothing else re-arms it, and
    # a pre-pause sighting is already older than TMUX_INTERRUPT_SECONDS by the
    # time anyone answers — the resumed turn would then be one matching pane
    # capture away from a silent teardown instead of a fresh countdown.
    tmux set-option -wu -t "$window_id" @code_notify_interrupt_fp 2>/dev/null
    tmux set-option -wu -t "$window_id" @code_notify_interrupt_since 2>/dev/null
    if (( spinner )); then
        tmux_spinner_arm
    elif tmux_badge_enabled; then
        tmux_badge_set_locked "$TMUX_RUNNING_ICON" running "$window_id" skip "$window_id" || true
    fi
    tmux_running_transition_lock_release "$transition_lock" "$transition_token"
    tmux_running_schedule_sweep $((TMUX_RUNNING_TTL + 2))
    return 0
}

# Retire a watched input pause after the pane explicitly reports that the user
# rejected it. Unlike tmux_running_resume_window this is a terminal/cancelled
# transition: do not light the running indicator; clear the waiting badge and
# request-local watch state while retaining the per-turn watch contexts needed
# by queued asks. Re-check the snapshotted pause epoch and packed fingerprint
# under the window transition lock so a late poll cannot clear a successor
# request or turn that claimed the same window in the meantime.
tmux_running_cancel_input_window() {
    # $4 == "keep-badge" retires the pause but leaves the engage-clear badge
    # up, for terminal signals that end the request while the pane goes on
    # asking the user for something (see the interrupt branch in
    # tmux_resume_poll_sweep). A rejection passes nothing and clears it.
    local window_id="$1" expected_pending="$2" expected_pause_fp="$3"
    local keep_badge="${4:-}"
    [[ "$window_id" =~ ^@[0-9]+$ ]] || return 1
    [[ -n "$expected_pending" ]] || return 1
    [[ -n "$expected_pause_fp" ]] || return 1

    local transition_lock transition_token current_pending current_pause_fp since mode
    local dialog_ctx dialog_grace="" preserve_monitor="" grace_ttl
    tmux_running_transition_lock_acquire "$window_id" || return 1
    transition_lock="$TMUX_RUNNING_TRANSITION_LOCKDIR"
    transition_token="$TMUX_RUNNING_TRANSITION_LOCKTOKEN"
    current_pending=$(tmux show-options -wqv -t "$window_id" @code_notify_resume_pending 2>/dev/null)
    current_pause_fp=$(tmux show-options -wqv -t "$window_id" @code_notify_pause_fp 2>/dev/null)
    since=$(tmux show-options -wqv -t "$window_id" @code_notify_running 2>/dev/null)
    if [[ "$current_pending" != "$expected_pending" ]] ||
        [[ "$current_pause_fp" != "$expected_pause_fp" ]] || [[ -n "$since" ]] ||
        [[ -n "$(tmux show-options -wqv -t "$window_id" @code_notify_question 2>/dev/null)" ]]; then
        tmux_running_transition_lock_release "$transition_lock" "$transition_token"
        return 1
    fi

    tmux set-option -wu -t "$window_id" @code_notify_resume_pending \; \
        set-option -wu -t "$window_id" @code_notify_question 2>/dev/null
    tmux_resume_flag_clear "$window_id"
    tmux set-option -wu -t "$window_id" @code_notify_pause_fp 2>/dev/null
    tmux_running_settle_disarm "$window_id"
    tmux_idle_watch_disarm "$window_id"
    # Keep the per-turn dialog and interrupt watch contexts. Antigravity can
    # queue several approval requests without another tmux_running_start, so
    # disarming either here would blind the rest of the batch. Only reset the
    # sighting/stillness epochs owned by this rejected request. The caller-side
    # Antigravity running cache itself must go so the next real turn can arm.
    tmux set-option -wu -t "$window_id" @code_notify_dialog_since 2>/dev/null
    dialog_ctx=$(tmux show-options -wqv -t "$window_id" @code_notify_dialog_ctx 2>/dev/null)
    if [[ -n "$dialog_ctx" ]]; then
        tmux_timer_chain_token
        grace_ttl="$TMUX_RESUME_POLL_TTL"
        [[ "$grace_ttl" =~ ^[0-9]+$ ]] || grace_ttl=900
        dialog_grace="$(( $(date +%s) + grace_ttl )),$TMUX_TIMER_CHAIN_TOKEN"
        tmux set-option -w -t "$window_id" @code_notify_dialog_grace \
            "$dialog_grace" 2>/dev/null
        preserve_monitor="preserve-monitor"
    else
        tmux set-option -wu -t "$window_id" @code_notify_dialog_grace 2>/dev/null
    fi
    # Keep @code_notify_interrupt_markerfile as part of the per-turn context;
    # only unlink its caller-side cache. A later arm rewrites or unsets the
    # option, and repeat clears are deliberately idempotent on the absent file.
    tmux_running_interrupt_markerfile_clear "$window_id"
    tmux set-option -wu -t "$window_id" @code_notify_interrupt_fp 2>/dev/null
    tmux set-option -wu -t "$window_id" @code_notify_interrupt_since 2>/dev/null
    # The rejected request owns an engage-clear permission badge. Do not wipe
    # an unrelated legacy/glance badge that happens to share the window.
    mode=$(tmux show-options -wqv -t "$window_id" @code_notify_clear_mode 2>/dev/null)
    if [[ "$mode" == "engage" ]] && [[ "$keep_badge" != "keep-badge" ]]; then
        tmux_badge_clear_locked "$window_id" "$preserve_monitor"
    fi
    tmux_running_transition_lock_release "$transition_lock" "$transition_token"
    if [[ -n "$dialog_grace" ]]; then
        tmux_agent_exit_schedule_sweep
    fi
    tmux_spinner_disarm_if_idle
    return 0
}

# One short tmux-server timer watches paused windows for a content change,
# the earliest observable sign that the user answered an approval/input
# dialog (Claude Code emits no hook at answer time — only when the approved
# tool completes). Same pattern as tmux_agent_exit_schedule_sweep: repeating
# one-shots, a token-carrying global flag prevents stacking (a fired timer
# the flag no longer names exits without polling), and the chain stops as
# soon as no watched pause remains (or the outstanding ones outlive the poll
# TTL).
# The poll settings and the active running-indicator configuration ride along
# in the payload's environment: the timer's fresh process would otherwise
# fall back to defaults, flipping a session that forced e.g.
# CODE_NOTIFY_TMUX_SPINNER=false back to the flag-file rendering (or losing a
# custom icon/TTL) the moment it resumes. Empty values behave exactly like
# unset ones in the corresponding checks, so unset overrides pass through
# harmlessly.
tmux_resume_poll_schedule() {
    [[ "${TMUX_RESUME_POLL_SECONDS:-0}" =~ ^[0-9]+$ ]] || return 0
    (( TMUX_RESUME_POLL_SECONDS > 0 )) || return 0
    [[ -n "$TMUX_BADGE_LIB_PATH" ]] && [[ -f "$TMUX_BADGE_LIB_PATH" ]] || return 0
    local pending tmux_bin socket_path token q_lib q_tmux q_socket q_env q_poll q_ttl q_token inner
    local q_running q_spinner q_badge q_icon q_rttl
    local q_agent_poll q_settle q_preserve q_idle q_idle_agents q_notifier
    local q_dialog_secs q_dialog_agents q_cancel_agents
    local q_int_secs q_int_agents q_int_markers q_int_quiet q_busy_markers
    pending=$(tmux show-options -gqv @code_notify_resume_poll_scheduled 2>/dev/null)
    [[ -z "$pending" ]] || return 0
    tmux_bin=$(command -v tmux) || return 0
    socket_path="${TMUX%%,*}"
    [[ -n "$socket_path" ]] || return 0
    tmux_timer_chain_token
    token="$TMUX_TIMER_CHAIN_TOKEN"
    q_token=$(tmux_focus_shell_quote "$token")
    q_lib=$(tmux_focus_shell_quote "$TMUX_BADGE_LIB_PATH")
    q_tmux=$(tmux_focus_shell_quote "$tmux_bin")
    q_socket=$(tmux_focus_shell_quote "$socket_path")
    q_env=$(tmux_focus_shell_quote "$TMUX")
    q_poll=$(tmux_focus_shell_quote "$TMUX_RESUME_POLL_SECONDS")
    q_ttl=$(tmux_focus_shell_quote "$TMUX_RESUME_POLL_TTL")
    # Enablement flags forward the raw env overrides (persistent flag files
    # are re-read fresh by the fired process); icon, running-TTL and the
    # dialog-marker pattern forward the resolved values, matching the
    # running-sweep timer.
    q_running=$(tmux_focus_shell_quote "${CODE_NOTIFY_TMUX_RUNNING:-}")
    q_spinner=$(tmux_focus_shell_quote "${CODE_NOTIFY_TMUX_SPINNER:-}")
    q_badge=$(tmux_focus_shell_quote "${CODE_NOTIFY_TMUX_BADGE:-}")
    q_icon=$(tmux_focus_shell_quote "$TMUX_RUNNING_ICON")
    q_rttl=$(tmux_focus_shell_quote "$TMUX_RUNNING_TTL")
    q_agent_poll=$(tmux_focus_shell_quote "$TMUX_AGENT_EXIT_POLL_SECONDS")
    q_settle=$(tmux_focus_shell_quote "$TMUX_SETTLE_SECONDS")
    q_preserve=$(tmux_focus_shell_quote "$TMUX_PRESERVE_SETTLE_SECONDS")
    q_idle=$(tmux_focus_shell_quote "$TMUX_IDLE_SECONDS")
    q_idle_agents=$(tmux_focus_shell_quote "$TMUX_IDLE_AGENTS")
    q_notifier=$(tmux_focus_shell_quote "${CODE_NOTIFY_NOTIFIER_PATH:-}")
    q_dialog_secs=$(tmux_focus_shell_quote "$TMUX_DIALOG_NOTIFY_SECONDS")
    q_dialog_agents=$(tmux_focus_shell_quote "$TMUX_DIALOG_WATCH_AGENTS")
    q_int_secs=$(tmux_focus_shell_quote "$TMUX_INTERRUPT_SECONDS")
    q_int_agents=$(tmux_focus_shell_quote "$TMUX_INTERRUPT_WATCH_AGENTS")
    q_int_markers=$(tmux_focus_shell_quote "$TMUX_INTERRUPT_MARKERS")
    q_int_quiet=$(tmux_focus_shell_quote "$TMUX_INTERRUPT_QUIET_SECONDS")
    q_busy_markers=$(tmux_focus_shell_quote "$TMUX_BUSY_MARKERS")
    local q_markers q_options q_cancel_markers
    q_markers=$(tmux_focus_shell_quote "$TMUX_DIALOG_MARKERS")
    q_options=$(tmux_focus_shell_quote "$TMUX_DIALOG_OPTIONS")
    q_cancel_markers=$(tmux_focus_shell_quote "$TMUX_DIALOG_CANCEL_MARKERS")
    q_cancel_agents=$(tmux_focus_shell_quote "$TMUX_DIALOG_CANCEL_AGENTS")
    inner="cur=\$($q_tmux -S $q_socket show-options -gqv @code_notify_resume_poll_scheduled 2>/dev/null); "
    inner+="if [ \"\$cur\" != $q_token ]; then exit 0; fi; "
    inner+="$q_tmux -S $q_socket set-option -gu @code_notify_resume_poll_scheduled; "
    inner+="if [ -f $q_lib ]; then TMUX=$q_env CODE_NOTIFY_TMUX_RESUME_POLL_SECONDS=$q_poll "
    inner+="CODE_NOTIFY_TMUX_RESUME_POLL_TTL=$q_ttl "
    inner+="CODE_NOTIFY_TMUX_RUNNING=$q_running CODE_NOTIFY_TMUX_SPINNER=$q_spinner "
    inner+="CODE_NOTIFY_TMUX_BADGE=$q_badge CODE_NOTIFY_TMUX_RUNNING_ICON=$q_icon "
    inner+="CODE_NOTIFY_TMUX_RUNNING_TTL=$q_rttl CODE_NOTIFY_TMUX_DIALOG_OPTIONS=$q_options "
    inner+="CODE_NOTIFY_TMUX_AGENT_EXIT_POLL_SECONDS=$q_agent_poll "
    inner+="CODE_NOTIFY_TMUX_SETTLE_SECONDS=$q_settle "
    inner+="CODE_NOTIFY_TMUX_PRESERVE_SETTLE_SECONDS=$q_preserve "
    inner+="CODE_NOTIFY_TMUX_IDLE_SECONDS=$q_idle CODE_NOTIFY_TMUX_IDLE_AGENTS=$q_idle_agents "
    inner+="CODE_NOTIFY_NOTIFIER_PATH=$q_notifier "
    inner+="CODE_NOTIFY_TMUX_DIALOG_NOTIFY_SECONDS=$q_dialog_secs "
    inner+="CODE_NOTIFY_TMUX_DIALOG_WATCH_AGENTS=$q_dialog_agents "
    inner+="CODE_NOTIFY_TMUX_DIALOG_CANCEL_MARKERS=$q_cancel_markers "
    inner+="CODE_NOTIFY_TMUX_DIALOG_CANCEL_AGENTS=$q_cancel_agents "
    inner+="CODE_NOTIFY_TMUX_INTERRUPT_SECONDS=$q_int_secs "
    inner+="CODE_NOTIFY_TMUX_INTERRUPT_WATCH_AGENTS=$q_int_agents "
    inner+="CODE_NOTIFY_TMUX_INTERRUPT_MARKERS=$q_int_markers "
    inner+="CODE_NOTIFY_TMUX_INTERRUPT_QUIET_SECONDS=$q_int_quiet "
    inner+="CODE_NOTIFY_TMUX_BUSY_MARKERS=$q_busy_markers "
    inner+="CODE_NOTIFY_TMUX_DIALOG_MARKERS=$q_markers bash $q_lib resume-poll; fi"
    inner="${inner//\#/##}"
    # Claim before arming (see tmux_timer_chain_token); a failed arm rolls
    # back only a claim that is still ours, compared-and-cleared server-side
    # in one command.
    tmux set-option -g @code_notify_resume_poll_scheduled "$token" 2>/dev/null || return 0
    if ! tmux run-shell -b -d "$TMUX_RESUME_POLL_SECONDS" "$inner" 2>/dev/null; then
        tmux if-shell -F "#{==:#{@code_notify_resume_poll_scheduled},$token}" \
            "set-option -gu @code_notify_resume_poll_scheduled" 2>/dev/null
    fi
    return 0
}

# True when the pane is displaying a MODE (copy-mode, the view-mode that
# run-shell/`?` open, choose-tree) instead of the live screen. Every watch in
# this file decides "the turn ended" from a capture, and verified on tmux
# 3.7b, `tmux capture-pane -p` returns the SCROLLED-BACK viewport while the
# pane is in copy-mode — not what the agent is painting right now. So a user
# scrolling up to re-read output hands the watches a frozen screen with no
# working line on it, which is exactly the shape of "this turn is over": the
# quiet interrupt path retires a LIVE turn's spinner after 20s of reading, an
# old "Interrupted" row scrolled into view retires it after 5s, and the settle
# watch synthesizes a completion for a turn still in flight.
#
# The guard is deliberately coarse: #{pane_in_mode} is 1 for any mode, even
# copy-mode parked at scroll position 0 where the capture does happen to match
# the live screen. Refining it with #{scroll_position} would buy nothing — a
# pane sitting in a mode is not repainting the viewport either way, so its
# stillness is untrustworthy at any offset. The trade is the one the rest of
# this file is built on: a spinner held up a few seconds too long is bounded,
# visible and self-correcting (the next capture after the user leaves the mode
# settles it), whereas a silently retired spinner, a fake completion or a
# swallowed approval prompt is none of those.
#
# Fails SAFE, in the same direction as everything else here: a tmux error, a
# vanished pane, or any answer other than a literal 1 reads as "not in a
# mode", so the watches behave exactly as they do today whenever the question
# cannot be answered. The inverse default would let one failed display-message
# freeze a watch — and a frozen watch is the dangerous error.
#
# Only the watch TICKS ask this question, never the hook paths: they already
# pay for a capture, so one more display-message is noise beside it, whereas
# tmux_idle_watch_arm's arm-time fingerprint runs on every completion and has
# no round-trip to piggyback on. Arming from a scrolled view was considered
# and deliberately left unguarded — its whole cost is one idle reminder lost
# to a user who was demonstrably at the keyboard, which does not buy a
# per-turn tmux call. The retained-history scan
# (tmux_resume_poll_cancel_history_count) needs no guard either: `capture-pane
# -S -` serialises the scrollback, which copy-mode does not move.
tmux_pane_in_copy_mode() {
    local pane_id="$1" in_mode
    in_mode=$(tmux display-message -p -t "$pane_id" '#{pane_in_mode}' 2>/dev/null) || return 1
    [[ "$in_mode" == "1" ]] || return 1
    return 0
}

# Checksum of captured pane content for activity comparisons. cksum is POSIX
# and lives in /usr/bin, so it resolves even under run-shell's minimal PATH;
# its "sum size" output is treated as an opaque token.
#
# The countdown in the prompt-cache-control band is left out. That Claude Code
# extension draws a row above the input box whose clock ticks every second
# whether or not a turn is running:
#   "● cache ███████░░░ 65% read 74.9k wrote 40.3k new 2 ⏱ 59:43 1h · warm: …"
# Counted as activity, it would keep an idle pane from ever holding still and
# make an unanswered dialog look like resumed work. Only the clock digits are
# dropped, and only on a row that opens with one of the band's state icons and
# the word cache; any other change on the row still counts. The last such row
# per icon is the one used, since the band sits below the transcript. The
# extension's side pane shows a bare "⏱ 59:43" row, which is not matched: a
# stopwatch with nothing to identify it could belong to a working agent.
#
# Parameter expansion only, so a poll tick spawns nothing extra. The icons are
# whole words in a list, not a bracket expression, so they match exactly under
# a C locale. Callers must test dialog, busy and interrupt markers against the
# raw capture, never against this reduced form.
tmux_pane_activity_checksum() {
    local content="$1" nl=$'\n' icon head row tail clock
    if [[ "$content" == *" cache "*"⏱ "[0-9]* ]]; then
        content="$nl$content"
        for icon in "●" "▲" "○" "✖"; do
            [[ "$content" == *"$nl$icon cache "* ]] || continue
            head="${content%"$nl$icon cache "*}"
            row="${content:${#head}+1}"
            tail=""
            if [[ "$row" == *"$nl"* ]]; then
                tail="$nl${row#*"$nl"}"
                row="${row%%"$nl"*}"
            fi
            [[ "$row" == *"% "*"⏱ "[0-9]* ]] || continue
            clock="${row#*"⏱ "}"
            content="$head$nl${row%%"⏱ "*}⏱ ${clock#"${clock%%[!0-9:]*}"}$tail"
        done
        content="${content#"$nl"}"
    fi
    printf '%s\n' "$content" | cksum 2>/dev/null
}

# Activity checksum of a pane's visible content, used to tell an answered
# dialog from a merely re-rendered one. Fails with no output when the pane
# cannot be captured — piping capture-pane straight into cksum would hide that failure
# as the (valid-looking) checksum of empty input, and a vanished pane would
# read as "content changed".
tmux_resume_poll_fingerprint() {
    local pane_id="$1" content
    content=$(tmux capture-pane -p -t "$pane_id" 2>/dev/null) || return 1
    tmux_pane_activity_checksum "$content"
}

# Resume the running indicator on watched windows whose pane content changed
# after the pause: the user answered the dialog. Two filters precede the
# content check. Per-pause TTL first: a request nobody answers stops being
# polled after TMUX_RESUME_POLL_TTL even while a fresher pause keeps the
# chain alive — its retained marker stays answerable through the tool
# lifecycle hooks. Then #{window_activity} as a cheap pre-filter: no pane
# output at all since the pause (with one second of grace for the dialog's
# own render straggling past the epoch) means no answer, without spawning a
# capture. Activity alone is NOT sufficient to resume — visiting the window
# delivers a focus event and the TUI repaints identically, so only a changed
# fingerprint counts.
#
# One changed fingerprint is not sufficient either: the approval dialog can
# render long after the pause snapshot (the PermissionRequest hook fires
# before the dialog UI, and in Ctrl+O verbose mode the dialog only paints
# once the user leaves the transcript view), and a focus repaint or view
# toggle can shift content without any answer. Each of those is a ONE-SHOT
# change: the pane repaints once and holds still again. An answered dialog
# instead puts the agent back to work, whose TUI repaints continuously (the
# elapsed-seconds counter — the same property the settle watch relies on).
# So resume only when the content changes on two consecutive ticks; a
# single change re-baselines (flagged in the snapshot option) and a still
# tick clears the flag.
#
# The fingerprint heuristic still fails when the pane animates WHILE the
# dialog waits — a backgrounded shell command's flashing dot or ticking
# timer changes the content on every tick with no answer given. So the
# strongest signal comes first: while the capture matches
# TMUX_DIALOG_MARKERS, the dialog is provably on screen and the poll never
# resumes, however much the rest of the pane moves. The marker vanishing is
# NOT itself an answer (Ctrl+O hides the dialog behind the transcript view);
# it re-baselines and hands over to the fingerprint heuristic. False
# positives that remain (the user scrolling or typing steadily in a
# marker-less view) merely show the spinner early; the next hook event
# re-derives the true state.
tmux_resume_poll_sweep() {
    { [[ -n "${TMUX:-}" ]] && command -v tmux &> /dev/null; } || return 0
    local now window_id pending activity fp pane_field pane pane_meta pause_rest
    local pause_gen pause_agent pane_state cancel_enabled baseline_learned
    local cancel_baseline cancel_now fp_sum fp_size changed dialog fp_saved fp_now content
    local marker_now pane_window interrupt_enabled waiting=0
    now=$(date +%s)
    while IFS='|' read -r window_id pending activity fp; do
        [[ "$window_id" =~ ^@[0-9]+$ ]] || continue
        [[ "$pending" =~ ^[0-9]+$ ]] || continue
        # Only watch-mode pauses carry a pane id plus the number of decline
        # markers present when this request paused plus a unique pause
        # generation and agent ("%3,2,1234.1700000000.1.2,antigravity").
        # After the first poll that is followed by the two cksum fields, a
        # changed flag (1 when the previous tick saw content change), and a
        # dialog flag (1 when it saw the dialog on screen). Older pane-only,
        # pane,count and pane,count,generation values remain readable; an
        # unknown agent simply skips the Antigravity-only history scan.
        # Pane-only snapshots also learn and persist a numeric baseline on the
        # first successful capture. Idle-style pauses carry none of this.
        read -r pane_field fp_sum fp_size changed dialog <<< "$fp"
        pause_agent=""
        if [[ "$pane_field" == *,* ]]; then
            pane="${pane_field%%,*}"
            pane_meta="${pane_field#*,}"
            if [[ "$pane_meta" == *,* ]]; then
                cancel_baseline="${pane_meta%%,*}"
                pause_rest="${pane_meta#*,}"
                if [[ "$pause_rest" == *,* ]]; then
                    pause_gen="${pause_rest%%,*}"
                    pause_agent="${pause_rest#*,}"
                else
                    pause_gen="$pause_rest"
                fi
            else
                cancel_baseline="$pane_meta"
                pause_gen=""
            fi
        else
            pane="$pane_field"
            cancel_baseline="-"
            pause_gen=""
        fi
        pane_state="$pane,$cancel_baseline"
        if [[ -n "$pause_gen$pause_agent" ]]; then
            pane_state+=",$pause_gen"
            [[ -n "$pause_agent" ]] && pane_state+=",$pause_agent"
        fi
        cancel_enabled=0
        if tmux_resume_poll_cancel_enabled "$pause_agent"; then
            cancel_enabled=1
        fi
        interrupt_enabled=0
        if tmux_resume_poll_interrupt_enabled "$pause_agent"; then
            interrupt_enabled=1
        fi
        fp_saved="$fp_sum $fp_size"
        [[ "$pane" =~ ^%[0-9]+$ ]] || continue
        (( now - pending < TMUX_RESUME_POLL_TTL )) || continue
        # The pause hook itself temporarily changes the rendered TUI. Defer
        # the baseline until this first timer tick, after that status has gone
        # away, so hook completion cannot be mistaken for user input.
        if [[ -z "$fp_sum" ]]; then
            pane_window=$(tmux display-message -p -t "$pane" \
                '#{window_id}' 2>/dev/null)
            if [[ "$pane_window" != "$window_id" ]]; then
                waiting=1
                continue
            fi
            # Defer the baseline while the pane is in a mode: a fingerprint
            # taken from the scrolled view (see tmux_pane_in_copy_mode)
            # describes a screen the pane will never paint again, so the first
            # live tick after the excursion would read as "changed" and the one
            # after it would resume the spinner spuriously. It also skips the
            # early-cancel just below, whose "no dialog on screen" gate is read
            # from that same untrustworthy capture while the decline count it
            # guards comes from scroll-immune retained history — the pairing
            # that could consume a pause whose approval prompt is merely
            # scrolled out of view. Deferring costs nothing: the pause is
            # already waiting and the baseline is simply taken on the next tick
            # that finds the pane live.
            if tmux_pane_in_copy_mode "$pane"; then
                waiting=1
                continue
            fi
            if tmux_resume_poll_capture "$pane" "$cancel_enabled"; then
                content="$TMUX_RESUME_POLL_CONTENT"
                marker_now=$(tmux_resume_poll_dialog_flag "$content")
                cancel_now="${TMUX_RESUME_POLL_CANCEL_COUNT:-0}"
                [[ "$cancel_now" =~ ^[0-9]+$ ]] || cancel_now=0
                if [[ "$cancel_baseline" =~ ^[0-9]+$ ]] &&
                    (( cancel_now > cancel_baseline )) && [[ "$marker_now" != "1" ]]; then
                    if ! tmux_running_cancel_input_window "$window_id" "$pending" "$fp"; then
                        waiting=1
                    fi
                    continue
                fi
                if [[ ! "$cancel_baseline" =~ ^[0-9]+$ ]]; then
                    cancel_baseline="$cancel_now"
                    pane_state="$pane,$cancel_baseline"
                    if [[ -n "$pause_gen$pause_agent" ]]; then
                        pane_state+=",$pause_gen"
                        [[ -n "$pause_agent" ]] && pane_state+=",$pause_agent"
                    fi
                elif [[ "$marker_now" == "1" ]] &&
                    (( cancel_now > cancel_baseline )); then
                    # This request is visibly unanswered, so every rejection
                    # already in retained history belongs to an earlier queued
                    # ask. Absorb it now or approving this dialog would later
                    # misattribute that sibling's rejection to this request.
                    cancel_baseline="$cancel_now"
                    pane_state="$pane,$cancel_baseline"
                    if [[ -n "$pause_gen$pause_agent" ]]; then
                        pane_state+=",$pause_gen"
                        [[ -n "$pause_agent" ]] && pane_state+=",$pause_agent"
                    fi
                fi
                fp_now=$(tmux_pane_activity_checksum "$content")
                if [[ -n "$fp_now" ]]; then
                    tmux set-option -w -t "$window_id" @code_notify_pause_fp \
                        "$pane_state $fp_now 0 $marker_now" 2>/dev/null
                fi
            fi
            waiting=1
            continue
        fi
        if [[ ! "$activity" =~ ^[0-9]+$ ]] || (( activity <= pending + 1 )); then
            waiting=1
            continue
        fi
        # The recorded pane can vanish (its split closed) or move to another
        # window (break-pane) while the dialog waits; an empty or
        # wrong-window capture must not read as "content changed". Such
        # windows stay in waiting state until a hook, the agent-exit
        # monitor, or the poll TTL retires them.
        pane_window=$(tmux display-message -p -t "$pane" \
            '#{window_id}' 2>/dev/null)
        if [[ "$pane_window" != "$window_id" ]]; then
            waiting=1
            continue
        fi
        # Same reason as the deferred baseline above, plus the branch that
        # makes this the highest-stakes poll site: "declines in retained
        # history grew AND no dialog marker is visible" consumes the pause and
        # strips its badge, yet the count is scroll-immune while the marker
        # comes from the visible capture. Scroll a live approval prompt out of
        # view with a sibling ask's decline sitting in history and the poll
        # concludes THIS request was rejected — a silently dropped approval
        # signal. Skipping the whole tick is also the one guard here that is
        # net cheaper than today: no capture and no history scan. The saved
        # @code_notify_pause_fp is left untouched on purpose — it is a trusted
        # pre-excursion baseline, and a copy-mode tick has nothing trustworthy
        # to replace it with.
        if tmux_pane_in_copy_mode "$pane"; then
            waiting=1
            continue
        fi
        if ! tmux_resume_poll_capture "$pane" 0; then
            waiting=1
            continue
        fi
        content="$TMUX_RESUME_POLL_CONTENT"
        fp_now=$(tmux_pane_activity_checksum "$content")
        if [[ -z "$fp_now" ]]; then
            waiting=1
            continue
        fi
        # #{window_activity} is a timestamp, not an edge: one focus repaint
        # while a prompt sits unanswered pushes it past pending+1 for good, so
        # the gate above stops filtering anything and every remaining tick of
        # the 900s TTL would re-serialise the whole scrollback. Gate the
        # retained-history scan on the content checksum instead. A decline row
        # cannot reach retained history without the pane painting it, so a tick
        # whose visible content is byte-identical to the last one has nothing
        # new to count and the previous count still stands. An unlearned
        # baseline still scans: it must adopt a real count, never the 0 that a
        # skipped scan leaves behind.
        if (( cancel_enabled )) &&
            { [[ "$fp_now" != "$fp_saved" ]] ||
                [[ ! "$cancel_baseline" =~ ^[0-9]+$ ]]; }; then
            tmux_resume_poll_cancel_history_count "$pane" || true
        fi
        marker_now=$(tmux_resume_poll_dialog_flag "$content")
        cancel_now="${TMUX_RESUME_POLL_CANCEL_COUNT:-0}"
        [[ "$cancel_now" =~ ^[0-9]+$ ]] || cancel_now=0
        baseline_learned=0
        if [[ ! "$cancel_baseline" =~ ^[0-9]+$ ]]; then
            cancel_baseline="$cancel_now"
            pane_state="$pane,$cancel_baseline"
            if [[ -n "$pause_gen$pause_agent" ]]; then
                pane_state+=",$pause_gen"
                [[ -n "$pause_agent" ]] && pane_state+=",$pause_agent"
            fi
            baseline_learned=1
        elif [[ "$marker_now" == "1" ]] && (( cancel_now > cancel_baseline )); then
            # A live dialog proves this request has not produced a rejection;
            # ratchet past declines from sibling asks before the dialog leaves.
            cancel_baseline="$cancel_now"
            pane_state="$pane,$cancel_baseline"
            if [[ -n "$pause_gen$pause_agent" ]]; then
                pane_state+=",$pause_gen"
                [[ -n "$pause_agent" ]] && pane_state+=",$pause_agent"
            fi
        fi
        if [[ "$marker_now" == "1" ]]; then
            # The dialog text is on screen: unanswered, no matter what else
            # in the pane animates. Track the moving content so its eventual
            # disappearance is judged against the freshest baseline.
            tmux set-option -w -t "$window_id" @code_notify_pause_fp \
                "$pane_state $fp_now 0 1" 2>/dev/null
            waiting=1
        elif (( cancel_now > cancel_baseline )); then
            # Rejection is terminal, not a resumed turn. Antigravity emits no
            # PostToolUse/Stop for this path, so consume the pause and remove
            # its engage-clear badge directly instead of waiting forever for
            # a second repaint that will never arrive.
            if ! tmux_running_cancel_input_window "$window_id" "$pending" "$fp"; then
                waiting=1
            fi
        elif [[ "$dialog" == "1" ]]; then
            # The marker just vanished — an answer OR a view toggle hiding
            # the dialog. Re-baseline and let the fingerprint heuristic
            # decide from here: an answered turn keeps repainting, a
            # transcript view over a waiting dialog holds still.
            tmux set-option -w -t "$window_id" @code_notify_pause_fp \
                "$pane_state $fp_now 0 0" 2>/dev/null
            waiting=1
        elif [[ "$fp_now" != "$fp_saved" ]]; then
            if [[ "$changed" == "1" ]]; then
                # Second consecutive changed tick: the pane is repainting
                # continuously, so the agent is working again.
                if ! tmux_running_resume_window "$window_id" "$pending" "$pane" "$fp"; then
                    waiting=1
                fi
            else
                # First change: could be the dialog finally rendering or a
                # focus/view repaint. Re-baseline, remember that this tick
                # changed, and let the next tick decide.
                tmux set-option -w -t "$window_id" @code_notify_pause_fp \
                    "$pane_state $fp_now 1 0" 2>/dev/null
                waiting=1
            fi
        elif (( interrupt_enabled )) &&
            [[ "$(tmux_interrupt_flag "$content")" == "1" ]] &&
            [[ "$(tmux_busy_flag "$content")" != "1" ]]; then
            # Escape is terminal for the request this pause is waiting on: the
            # dialog it was watching can never be answered now, so the poll
            # would otherwise watch a dead prompt for the rest of the TTL and
            # then abandon @code_notify_resume_pending entirely — the TTL only
            # stops polling, it clears nothing. Retire the pause here instead.
            #
            # Reaching this branch already establishes most of the guards the
            # ordinary interrupt watch applies: the dialog is not on screen (an
            # on-screen marker returns above), it did not just vanish this tick
            # (that re-baselines above), and the content is byte-identical to
            # the previous tick, so this is a settled pane and not a capture
            # taken mid-repaint. TMUX_BUSY_MARKERS still vetoes, because the
            # interrupt text also matches a merely cancelled TOOL call, after
            # which the turn carries on working.
            #
            # The badge deliberately survives, exactly as it does when the
            # interrupt watch retires an ordinary turn: that path clears only a
            # "running" badge and leaves an engage-clear one standing. The pane
            # here is sitting on "what should I do instead?" — an input request
            # in its own right — so dropping the badge would retract a true
            # waiting-for-you signal, which is the costlier error of the two.
            # The agent's next work signal engage-clears it as usual.
            if ! tmux_running_cancel_input_window "$window_id" "$pending" "$fp" \
                keep-badge; then
                waiting=1
            fi
        else
            # Still tick: a preceding one-shot change was not an answer, so
            # drop the changed flag.
            if [[ "$changed" == "1" ]] || (( baseline_learned )); then
                tmux set-option -w -t "$window_id" @code_notify_pause_fp \
                    "$pane_state $fp_now 0 0" 2>/dev/null
            fi
            waiting=1
        fi
    done < <(tmux list-windows -a -F \
        '#{window_id}|#{@code_notify_resume_pending}|#{window_activity}|#{@code_notify_pause_fp}' 2>/dev/null)
    if [[ "$waiting" -eq 1 ]]; then
        tmux_resume_poll_schedule
    fi
    return 0
}

# Whether captured pane content shows an approval/input dialog (see
# TMUX_DIALOG_MARKERS / TMUX_DIALOG_OPTIONS). Prints 1 or 0 so callers can
# embed the answer in the packed snapshot option. Requires the question
# prompt AND — unless TMUX_DIALOG_OPTIONS is empty — a Yes/No selector row, so
# a lone "Do you want …" line in prose is not mistaken for the dialog.
tmux_resume_poll_dialog_flag() {
    local content="$1"
    # -e guards patterns that begin with "-" (a user-supplied override) from
    # being parsed as grep options.
    if [[ -z "$TMUX_DIALOG_MARKERS" ]] ||
        ! printf '%s\n' "$content" | grep -qE -e "$TMUX_DIALOG_MARKERS" 2>/dev/null; then
        printf '0'
        return
    fi
    if [[ -n "$TMUX_DIALOG_OPTIONS" ]] &&
        ! printf '%s\n' "$content" | grep -qE -e "$TMUX_DIALOG_OPTIONS" 2>/dev/null; then
        printf '0'
        return
    fi
    printf '1'
}

# Capture the pane's actual visible content for dialog/fingerprint decisions.
# This intentionally uses ordinary `capture-pane -p`, preserving the exact
# input and blank-row semantics the resume poll used before decline detection.
# Only an agent eligible for the Antigravity rejection marker pays for the
# second, retained-history capture. Keeping the two representations separate
# avoids reconstructing a viewport from history (which is both expensive with
# `-N` padding and incorrect when command substitution strips blank bottom
# rows). History counting is advisory: a failed capture or malformed user ERE
# must not suppress dialog/fingerprint evaluation of valid visible content.
#
# Only the baseline-establishing first tick asks for the bundled history count.
# Steady-state ticks pass 0 and call the counter themselves, because they can
# only decide whether it is worth paying for once this visible capture has
# produced a checksum to compare (see tmux_resume_poll_sweep).
tmux_resume_poll_capture() {
    local pane_id="$1" cancel_enabled="${2:-0}"
    TMUX_RESUME_POLL_CONTENT=""
    TMUX_RESUME_POLL_CANCEL_COUNT=0
    TMUX_RESUME_POLL_CONTENT=$(tmux capture-pane -p -t "$pane_id" 2>/dev/null) || return 1
    if [[ "$cancel_enabled" == "1" ]]; then
        tmux_resume_poll_cancel_history_count "$pane_id" || true
    fi
    return 0
}

# Whether a pause owned by $1 should scan for the Antigravity-only rejection
# marker. Both a non-empty marker and an explicit agent allowlist match are
# required; all other agents remain on the visible-capture-only hot path.
tmux_resume_poll_cancel_enabled() {
    local agent="$1"
    [[ -n "$TMUX_DIALOG_CANCEL_MARKERS" ]] && [[ -n "$agent" ]] &&
        [[ "|$TMUX_DIALOG_CANCEL_AGENTS|" == *"|$agent|"* ]]
}

# Whether a pause owned by $1 may be retired by the agent's own interrupt line.
# The ordinary interrupt watch cannot cover this: it is gated on
# @code_notify_running, which pausing for input has already taken down, so an
# Escape during an approval prompt is invisible to it. Gate identically to
# tmux_running_interrupt_arm so turning the interrupt watch off turns this off
# with it. Pauses armed before the agent was packed into the snapshot simply
# keep the old behaviour.
tmux_resume_poll_interrupt_enabled() {
    local agent="$1"
    [[ -n "$TMUX_INTERRUPT_MARKERS" ]] && [[ -n "$agent" ]] &&
        [[ "|$TMUX_INTERRUPT_WATCH_AGENTS|" == *"|$agent|"* ]] &&
        [[ "${TMUX_INTERRUPT_SECONDS:-0}" =~ ^[0-9]+$ ]] &&
        (( TMUX_INTERRUPT_SECONDS > 0 ))
}

# Retained-history rejection count used by both the pause-time baseline and
# eligible poll ticks. Capture failure is distinguished from a valid zero;
# grep exit 1 means simply that no marker matched.
#
# The capture streams straight into grep rather than landing in a shell
# variable first: buffering copied every retained line twice (once into
# $history, once back out through printf) for no benefit. Measured on a
# 95k-line scrollback, that cost ~171ms and ~105ms of shell CPU per call
# versus ~107ms and ~37ms streamed; what is left is tmux serialising its
# history, which no rewrite here can avoid.
#
# The depth deliberately stays `-S -`. This count is only meaningful compared
# against the baseline recorded when the request paused, so a bounded window
# (`-S -500`) would let old markers age out of view and drop the count below
# that baseline — silently missing later rejections, and inverting into a
# spurious cancel of a live pause whenever a redraw pulls an already-absorbed
# decline back into the window.
tmux_resume_poll_cancel_history_count() {
    local pane_id="$1" result count statuses cap_status grep_status
    TMUX_RESUME_POLL_CANCEL_COUNT=0
    [[ -n "$TMUX_DIALOG_CANCEL_MARKERS" ]] || return 0
    # The pipeline's own exit codes ride out on a trailing line, since a
    # command substitution hides PIPESTATUS from the caller.
    result=$(
        tmux capture-pane -p -S - -t "$pane_id" 2>/dev/null |
            grep -cE -e "$TMUX_DIALOG_CANCEL_MARKERS" 2>/dev/null
        printf '%s %s' "${PIPESTATUS[0]}" "${PIPESTATUS[1]}"
    )
    # grep -c always prints its count on its own line, so a result without a
    # newline means grep printed nothing at all (a malformed user ERE).
    [[ "$result" == *$'\n'* ]] || return 1
    count="${result%%$'\n'*}"
    statuses="${result##*$'\n'}"
    read -r cap_status grep_status <<< "$statuses"
    [[ "$cap_status" == "0" ]] || return 1
    [[ "$grep_status" == "0" || "$grep_status" == "1" ]] || return 1
    [[ "$count" =~ ^[0-9]+$ ]] || return 1
    TMUX_RESUME_POLL_CANCEL_COUNT="$count"
    return 0
}

# Count explicit Antigravity rejection rows in a retained pane capture. Returns
# the result through TMUX_RESUME_POLL_CANCEL_COUNT so callers do not need a
# command substitution. The pause hook records this synchronously, then the
# poll cancels only when the history count grows; an
# older declined card can therefore survive dialog paint delays and ordinary
# tmux viewport movement without being attributed to the new request. One
# ambiguity is irreducible from pane snapshots: an application-level transcript
# view can redraw an older, previously unrendered decline into tmux's retained
# image while hiding the live dialog. That is visually identical to a fresh
# rejection until the application exposes another state transition. Conversely,
# a saturated tmux history can evict one old decline as a new one arrives and
# keep the count flat; that direction is fail-safe and merely leaves the badge
# for the existing lifecycle/TTL cleanup.
tmux_resume_poll_cancel_count() {
    local content="$1" line count=0
    TMUX_RESUME_POLL_CANCEL_COUNT=0
    if [[ -z "$TMUX_DIALOG_CANCEL_MARKERS" ]]; then
        return 0
    fi
    while IFS= read -r line; do
        if [[ "$line" =~ $TMUX_DIALOG_CANCEL_MARKERS ]]; then
            count=$((count + 1))
        fi
    done <<< "$content"
    TMUX_RESUME_POLL_CANCEL_COUNT="$count"
    return 0
}

# The piggyback call sites above all require *something* to happen on this
# server later — another badge, another prompt. A run that ends without a
# terminal hook (the Escape-interrupt case the TTL exists for) on an otherwise
# quiet server would keep its static 🌕 rename forever, and in spinner mode
# keep status-interval at 1 even after the snippet blanks itself past the TTL.
# So while any fresh marker exists, park a one-shot `run-shell -b -d` timer on
# the tmux server itself that re-runs the sweep just after the oldest marker
# expires. The pending timer is tracked in the global option
# @code_notify_sweep_scheduled so repeat sweeps don't stack timers; the flag
# carries the chain token (see tmux_timer_chain_token), the payload sweeps
# only while it still owns the flag, and that sweep re-schedules when fresher
# markers remain. `run-shell -d` needs tmux >= 3.2 — on older servers the call
# fails, the claimed flag is rolled back, and behavior degrades to
# piggyback-only convergence. Like the focus hook, the payload guards against
# the lib having
# been uninstalled before the timer fires; TMUX is passed explicitly because
# run-shell's environment does not guarantee it, the TTL is passed so the
# fired sweep judges staleness by the same clock that computed the delay (the
# timer's fresh process would otherwise fall back to the default), and # is
# doubled because run-shell format-expands its argument when it executes.
tmux_running_schedule_sweep() {
    local delay="$1"
    [[ -n "$TMUX_BADGE_LIB_PATH" ]] && [[ -f "$TMUX_BADGE_LIB_PATH" ]] || return 0
    local pending
    pending=$(tmux show-options -gqv @code_notify_sweep_scheduled 2>/dev/null)
    [[ -z "$pending" ]] || return 0
    local tmux_bin socket_path token q_lib q_tmux q_socket q_env q_ttl q_token inner
    tmux_bin=$(command -v tmux) || return 0
    socket_path="${TMUX%%,*}"
    [[ -n "$socket_path" ]] || return 0
    tmux_timer_chain_token
    token="$TMUX_TIMER_CHAIN_TOKEN"
    q_lib=$(tmux_focus_shell_quote "$TMUX_BADGE_LIB_PATH")
    q_tmux=$(tmux_focus_shell_quote "$tmux_bin")
    q_socket=$(tmux_focus_shell_quote "$socket_path")
    q_env=$(tmux_focus_shell_quote "$TMUX")
    q_ttl=$(tmux_focus_shell_quote "$TMUX_RUNNING_TTL")
    q_token=$(tmux_focus_shell_quote "$token")
    inner="cur=\$($q_tmux -S $q_socket show-options -gqv @code_notify_sweep_scheduled 2>/dev/null); "
    inner+="if [ \"\$cur\" != $q_token ]; then exit 0; fi; "
    inner+="$q_tmux -S $q_socket set-option -gu @code_notify_sweep_scheduled; "
    inner+="if [ -f $q_lib ]; then TMUX=$q_env CODE_NOTIFY_TMUX_RUNNING_TTL=$q_ttl "
    inner+="bash $q_lib running-sweep; fi"
    inner="${inner//\#/##}"
    # Claim before arming (see tmux_timer_chain_token); a failed arm rolls
    # back only a claim that is still ours, compared-and-cleared server-side
    # in one command.
    tmux set-option -g @code_notify_sweep_scheduled "$token" 2>/dev/null || return 0
    if ! tmux run-shell -b -d "$delay" "$inner" 2>/dev/null; then
        tmux if-shell -F "#{==:#{@code_notify_sweep_scheduled},$token}" \
            "set-option -gu @code_notify_sweep_scheduled" 2>/dev/null
    fi
    return 0
}

# Retire running markers whose epoch is older than the TTL: unset the option,
# restore the window name when the rename marker is still in place, and stop
# the spinner redraw if nothing is left running. Piggybacked on every badge
# sweep and every running-start so dead runs converge without a daemon, with
# the scheduled one-shot timer above covering servers where no such activity
# ever comes.
tmux_running_sweep_stale() {
    { [[ -n "${TMUX:-}" ]] && command -v tmux &> /dev/null; } || return 0
    local now window_id since mode oldest="" retry=0
    local transition_lock transition_token current_since
    now=$(date +%s)
    while IFS='|' read -r window_id since mode; do
        [[ "$since" =~ ^[0-9]+$ ]] || continue
        if [[ $((now - since)) -lt "$TMUX_RUNNING_TTL" ]]; then
            # Still fresh: remember the oldest epoch so the timer below fires
            # right after the first marker can actually expire.
            if [[ -z "$oldest" ]] || [[ "$since" -lt "$oldest" ]]; then
                oldest="$since"
            fi
            continue
        fi
        if ! tmux_running_transition_lock_acquire "$window_id"; then
            retry=1
            continue
        fi
        transition_lock="$TMUX_RUNNING_TRANSITION_LOCKDIR"
        transition_token="$TMUX_RUNNING_TRANSITION_LOCKTOKEN"
        current_since=$(tmux show-options -wqv -t "$window_id" @code_notify_running 2>/dev/null)
        if [[ "$current_since" != "$since" ]] || [[ ! "$current_since" =~ ^[0-9]+$ ]] ||
            (( now - current_since < TMUX_RUNNING_TTL )); then
            tmux_running_transition_lock_release "$transition_lock" "$transition_token"
            continue
        fi
        tmux set-option -wu -t "$window_id" @code_notify_running 2>/dev/null
        tmux_running_gen_clear "$window_id"
        tmux_running_settle_disarm "$window_id"
        tmux_idle_watch_disarm "$window_id"
        mode=$(tmux show-options -wqv -t "$window_id" @code_notify_clear_mode 2>/dev/null)
        if [[ "$mode" == "running" ]]; then
            tmux_badge_clear_locked "$window_id"
        fi
        tmux_running_transition_lock_release "$transition_lock" "$transition_token"
    done < <(tmux list-windows -a -F \
        '#{window_id}|#{@code_notify_running}|#{@code_notify_clear_mode}' 2>/dev/null)
    if (( retry )); then
        tmux_running_schedule_sweep 1
    elif [[ -n "$oldest" ]]; then
        tmux_running_schedule_sweep $((oldest + TMUX_RUNNING_TTL - now + 2))
    fi
    tmux_spinner_disarm_if_idle
    return 0
}

# Re-render active running markers as static window-name icons: every window
# whose @code_notify_running epoch is still fresh gets the badge it would have
# received had the spinner never been armed. Used by `cn spinner off` while
# agents are still working — the status-line snippet vanishes the moment the
# spinner disarms, so without this those windows would carry no indicator at
# all until their runs end. Stale epochs are left to the sweep.
tmux_running_apply_static_badges() {
    tmux_running_enabled || return 0
    { [[ -n "${TMUX:-}" ]] && command -v tmux &> /dev/null; } || return 0
    local now window_id since
    now=$(date +%s)
    while IFS='|' read -r window_id since; do
        [[ "$since" =~ ^[0-9]+$ ]] || continue
        [[ $((now - since)) -lt "$TMUX_RUNNING_TTL" ]] || continue
        tmux_badge_set "$TMUX_RUNNING_ICON" running "$window_id" || continue
    done < <(tmux list-windows -a -F '#{window_id}|#{@code_notify_running}' 2>/dev/null)
    return 0
}

# The inverse, for `cn spinner on` while agents are mid-run: their windows
# carry the static running rename, and the snippet renders from the very same
# epoch — leaving the rename in place would show both indicators at once.
# Drop the rename (the epoch stays: it is what the spinner keys on) and arm
# the snippet when any fresh marker exists, so the animation takes over
# immediately instead of waiting for the next hook event.
tmux_running_convert_static_badges_to_spinner() {
    { [[ -n "${TMUX:-}" ]] && command -v tmux &> /dev/null; } || return 0
    local now window_id since mode live=0
    now=$(date +%s)
    while IFS='|' read -r window_id since mode; do
        [[ "$since" =~ ^[0-9]+$ ]] || continue
        [[ $((now - since)) -lt "$TMUX_RUNNING_TTL" ]] || continue
        live=1
        if [[ "$mode" == "running" ]]; then
            tmux_badge_clear "$window_id"
        fi
    done < <(tmux list-windows -a -F \
        '#{window_id}|#{@code_notify_running}|#{@code_notify_clear_mode}' 2>/dev/null)
    if [[ "$live" -eq 1 ]]; then
        tmux_spinner_arm
    fi
    return 0
}

# Build the command a notifier click handler runs to clear the badge on the
# originating window. Same execution context as tmux_focus_build_command
# (/bin/sh -c, minimal PATH, no attached client), so it embeds the tmux path,
# socket environment and this library's absolute path. The library subcommand
# takes the same bounded per-window lock as hook-driven clears; a notification
# click therefore cannot race a concurrent event into a stacked badge.
tmux_badge_build_clear_command() {
    local target session_id window_id pane_id tmux_bin socket_path bash_bin clear_path

    target=$(tmux_focus_capture_target) || return 1
    read -r session_id window_id pane_id <<< "$target"

    local window_re='^@[0-9]+$'
    [[ "$window_id" =~ $window_re ]] || return 1

    tmux_bin=$(command -v tmux)
    socket_path="${TMUX%%,*}"
    if [[ -z "$tmux_bin" ]] || [[ -z "$socket_path" ]]; then
        return 1
    fi
    bash_bin="${BASH:-$(command -v bash 2>/dev/null)}"
    [[ -x "$bash_bin" ]] || return 1
    [[ -f "$TMUX_BADGE_LIB_PATH" ]] || return 1
    clear_path="${tmux_bin%/*}:${PATH:-/usr/bin:/bin}"

    local q_bash q_lib q_env q_path q_window
    q_bash=$(tmux_focus_shell_quote "$bash_bin")
    q_lib=$(tmux_focus_shell_quote "$TMUX_BADGE_LIB_PATH")
    q_env=$(tmux_focus_shell_quote "$TMUX")
    q_path=$(tmux_focus_shell_quote "$clear_path")
    q_window=$(tmux_focus_shell_quote "$window_id")

    printf '%s' "if [ -f $q_lib ]; then TMUX=$q_env PATH=$q_path $q_bash $q_lib badge-clear-window $q_window; fi"
}

# When run as a script rather than sourced, dispatch the requested subcommand:
#   - badge-sweep: the tmux focus hook (`bash <this> badge-sweep`)
#   - badge-clear-current: the UserPromptSubmit hook clearing this window's badge
#   - badge-clear-window: a notification click clearing a resolved window id
#   - running-sweep: the scheduled stale-marker timer (tmux_running_schedule_sweep)
#   - sessions-line-watch: the session-created hook giving a new session its
#     sessions-line monitor
# Sourcing — the normal path, where BASH_SOURCE[0] differs from $0 — skips this.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    case "${1:-}" in
        badge-sweep) tmux_badge_sweep ;;
        badge-clear-current) tmux_badge_clear_current ;;
        badge-clear-window) tmux_badge_clear "${2:-}" ;;
        running-start) tmux_running_start ;;
        running-stop) tmux_running_stop ;;
        running-pause) tmux_running_pause_for_input "${2:-}" ;;
        running-resume) tmux_running_resume_after_input ;;
        agent-exit-sweep) tmux_agent_exit_sweep ;;
        resume-poll) tmux_resume_poll_sweep ;;
        running-sweep) tmux_running_sweep_stale ;;
        sessions-line-watch) tmux_sessions_line_watch_all ;;
    esac
fi
