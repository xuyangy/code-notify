#!/bin/bash

# Claude's agent_needs_input alert: on while ask_user or permission_prompt is
# enabled, never throttled, fixed wording, and no effect on the tmux window.

set -euo pipefail

ROOT_DIR="$(builtin cd "$(dirname "$0")/.." && pwd)"
NOTIFIER="$ROOT_DIR/lib/code-notify/core/notifier.sh"
test_dir="$(mktemp -d)"
socket="$test_dir/tmux"
cleanup() {
    if command -v tmux >/dev/null 2>&1; then
        tmux -S "$socket" kill-server 2>/dev/null || true
    fi
    rm -rf "$test_dir"
}
trap cleanup EXIT

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1" >&2; exit 1; }

# Synthetic events must never reach the caller's own tmux pane.
unset TMUX TMUX_PANE CLAUDE_HOOK_TYPE CLAUDE_AUTO_ACCEPT
export HOME="$test_dir/home"
export CLAUDE_HOME="$HOME/.claude" CLAUDE_SETTINGS_HOME="$HOME/.claude"
export CODE_NOTIFY_TAIL_SYNC=1 CODE_NOTIFY_SKIP_USAGE_CHECK=1
export CODE_NOTIFY_NOTIFICATION_RATE_LIMIT_SECONDS=180
export CODE_NOTIFY_TMUX_AGENT_EXIT_POLL_SECONDS=0 CODE_NOTIFY_TMUX_RESUME_POLL_SECONDS=0
export CODE_NOTIFY_TMUX_INTERRUPT_SECONDS=0
prefs="$CLAUDE_HOME/notifications"
fake_bin="$test_dir/bin"
mkdir -p "$prefs" "$CLAUDE_HOME/logs" "$fake_bin"
alert_log="$test_dir/alerts.log"
persist_log="$test_dir/persistent.log"
notify_log="$CLAUDE_HOME/logs/notifications.log"

case "$(uname -s)" in
    Darwin)
        cat > "$fake_bin/terminal-notifier" <<EOF
#!/bin/bash
if [[ "\${1:-}" == "-help" ]]; then exit 0; fi
printf '%s\n' "\$*" >> "$alert_log"
EOF
        cat > "$fake_bin/alerter" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$persist_log"
printf '%s\n' "\$*" >> "$alert_log"
EOF
        ;;
    Linux)
        cat > "$fake_bin/notify-send" <<EOF
#!/bin/bash
if [[ "\$*" == *"--urgency=critical"* ]]; then printf '%s\n' "\$*" >> "$persist_log"; fi
printf '%s\n' "\$*" >> "$alert_log"
EOF
        ;;
    *)
        echo "SKIP: unsupported OS for Claude agent input delivery"
        exit 0
        ;;
esac
chmod +x "$fake_bin"/*
fake_path="$fake_bin:/usr/bin:/bin:/usr/sbin:/sbin"
if command -v tmux >/dev/null 2>&1; then
    ln -s "$(command -v tmux)" "$fake_bin/tmux"
fi

payload='{"hook_event_name":"Notification","notification_type":"agent_needs_input","type":"idle_prompt","title":"s3cret-title","message":"s3cret permission idle_prompt","cwd":"/tmp/auth_success"}'

notify() {
    printf '%s\n' "$1" | PATH="$fake_path" bash "$NOTIFIER" notification claude test-project
}

lines() { if [[ -f "$1" ]]; then wc -l < "$1" | tr -d ' '; else echo 0; fi; }

# Persistent macOS alerts are sent from a detached process.
expect_alerts() {
    local label="$1" expected="$2"
    for _ in $(seq 1 60); do
        [[ "$(lines "$alert_log")" -lt "$expected" ]] || break
        sleep 0.05
    done
    [[ "$(lines "$alert_log")" == "$expected" ]] ||
        fail "$label: expected $expected alerts, got $(lines "$alert_log")"
    [[ "$(lines "$notify_log")" == "$expected" ]] ||
        fail "$label: expected $expected log lines, got $(lines "$notify_log")"
}

reset_logs() { rm -f "$alert_log" "$persist_log" "$notify_log"; }

# ---------------------------------------------------------------------------
# Preferences and persistence
# ---------------------------------------------------------------------------
# Columns: enabled types, persistent types, alerts, persistent alerts.
while read -r types persisted delivered sticky; do
    reset_logs
    rm -f "$prefs/notify-types" "$prefs/persist-types"
    [[ "$types" == "-" ]] || printf '%s\n' "$types" > "$prefs/notify-types"
    [[ "$persisted" == "-" ]] || printf '%s\n' "$persisted" > "$prefs/persist-types"
    notify "$payload"
    expect_alerts "types=$types persist=$persisted" "$delivered"
    [[ "$(lines "$persist_log")" == "$sticky" ]] ||
        fail "types=$types persist=$persisted: expected persistent=$sticky"
done <<'CASES'
- - 0 0
idle_prompt ask_user|permission_prompt 0 0
idle_prompt|auth_success|SubagentStop - 0 0
ask_user - 1 0
idle_prompt|permission_prompt - 1 0
ask_user ask_user 1 1
ask_user permission_prompt 1 0
permission_prompt permission_prompt 1 1
permission_prompt ask_user 1 0
permission_prompt|ask_user permission_prompt 1 1
permission_prompt|ask_user ask_user 1 1
permission_prompt|ask_user idle_prompt 1 0
CASES
pass "agent_needs_input follows ask_user and permission_prompt, enabled and persistent"

# ---------------------------------------------------------------------------
# Repeats, wording, snooze and off
# ---------------------------------------------------------------------------
home_files() { find "$HOME" -type f ! -name notifications.log | sort; }

reset_logs
rm -f "$prefs/persist-types"
printf '%s\n' "idle_prompt|ask_user" > "$prefs/notify-types"
files_before="$(home_files)"
notify "$payload"
notify "$payload"
expect_alerts "repeat" 2
[[ "$(home_files)" == "$files_before" ]] ||
    fail "agent_needs_input left a rate-limit stamp or marker behind"
[[ "$(grep -c "needs your input" "$alert_log")" == 2 ]] || fail "unexpected wording"
if grep -q "s3cret" "$alert_log" "$notify_log"; then
    fail "payload text reached an alert or the log"
fi
if [[ "$(uname -s)" == "Darwin" ]]; then
    groups="$(sed -nE 's/.*-group ([^ ]+).*/\1/p' "$alert_log" | sort -u | wc -l | tr -d ' ')"
    [[ "$groups" == 2 ]] || fail "consecutive requests should not replace each other"
fi

reset_logs
(
    source "$ROOT_DIR/lib/code-notify/utils/snooze.sh"
    printf '%s\n' "$(( $(date +%s) + 600 ))" > "$SNOOZE_FILE"
    notify "$payload"
    rm -f "$SNOOZE_FILE"
)
: > "$prefs/disabled"
# The global switch applies to hooks without a project argument.
printf '%s\n' "$payload" | PATH="$fake_path" bash "$NOTIFIER" notification claude
rm -f "$prefs/disabled"
expect_alerts "snoozed or off" 0
pass "agent_needs_input repeats freely, shows fixed text, and honors snooze and off"

# ---------------------------------------------------------------------------
# Installed hooks from an earlier matcher: hinted at, never silently changed
# ---------------------------------------------------------------------------
(
    source "$ROOT_DIR/lib/code-notify/utils/colors.sh"
    source "$ROOT_DIR/lib/code-notify/utils/detect.sh"
    source "$ROOT_DIR/lib/code-notify/core/config.sh"
    source "$ROOT_DIR/lib/code-notify/commands/global.sh"
    # shellcheck disable=SC2034  # read by show_status
    VERSION="test"
    is_tool_installed() { [[ "$1" == "claude" ]]; }

    # Off: no hint, and changing a preference installs nothing.
    reset_notify_types
    [[ "$(show_status)" != *"REFRESH NEEDED"* ]] || fail "a disabled Claude should not ask for a refresh"
    [[ "$(add_alert_type ask_user)" != *"cn on claude"* ]] || fail "a disabled Claude should get no refresh hint"
    remove_alert_type ask_user >/dev/null
    [[ ! -f "$GLOBAL_SETTINGS_FILE" ]] || fail "an alert preference should not install hooks"

    # A hooks.json alone is not an install: nothing is claimed or installed
    # for it, and an explicit enable still works and leaves it alone.
    printf '%s\n' '{}' > "$GLOBAL_HOOKS_FILE"
    set_notify_types "idle_prompt|permission_prompt"
    [[ "$(show_status)" == *"Claude Code: "*"DISABLED"* ]] || fail "hooks.json alone should read as disabled"
    [[ "$(show_status)" != *"Agent input alerts"* ]] || fail "hooks.json alone gives no agent input alerts"
    add_alert_type ask_user >/dev/null
    [[ ! -f "$GLOBAL_SETTINGS_FILE" ]] || fail "a preference change should not install next to hooks.json"
    enable_single_tool claude >/dev/null
    has_current_global_claude_hooks "$GLOBAL_SETTINGS_FILE" || fail "cn on claude should install next to hooks.json"
    [[ "$(cat "$GLOBAL_HOOKS_FILE")" == "{}" ]] || fail "hooks.json should stay untouched"
    rm -f "$GLOBAL_HOOKS_FILE" "$GLOBAL_SETTINGS_FILE"
    reset_notify_types

    # Current: ask_user applies at once.
    enable_hooks_in_settings
    [[ "$(show_status)" == *"Claude Code: "*"ENABLED"* ]] || fail "a current install should read as enabled"
    [[ "$(add_alert_type ask_user)" != *"cn on claude"* ]] || fail "a current install needs no refresh hint"
    grep -q '"AskUserQuestion"' "$GLOBAL_SETTINGS_FILE" || fail "ask_user should apply at once"
    remove_alert_type ask_user >/dev/null
    ! grep -q '"AskUserQuestion"' "$GLOBAL_SETTINGS_FILE" || fail "removing ask_user should apply at once"

    # Outdated: say so, and leave the rest of the file for `cn on claude`.
    # ask_user itself still applies at once, in both directions.
    question_hooks() { grep -c '"AskUserQuestion"' "$GLOBAL_SETTINGS_FILE" || true; }
    outdate() {
        sed 's/|quota_auto_resume_stale|quota_auto_resume_disabled//' "$GLOBAL_SETTINGS_FILE" > "$test_dir/old.json"
        cat "$test_dir/old.json" > "$GLOBAL_SETTINGS_FILE"
    }
    outdate
    printf '%s\n' '{}' > "$GLOBAL_HOOKS_FILE"  # an unrelated legacy file
    [[ "$(show_status)" == *"REFRESH NEEDED"*"cn on claude"* ]] || fail "an outdated install should ask for a refresh"
    add_alert_type ask_user >/dev/null
    [[ "$(question_hooks)" == 1 ]] || fail "adding ask_user should apply to an outdated install"
    [[ "$(show_status)" == *"REFRESH NEEDED"* ]] || fail "adding ask_user should not refresh the other hooks"
    enable_single_tool claude >/dev/null
    [[ "$(show_status)" == *"Agent input alerts: ENABLED"* ]] || fail "cn on claude should refresh next to hooks.json"
    [[ -f "$GLOBAL_HOOKS_FILE" ]] || fail "the legacy file should stay"
    rm -f "$GLOBAL_HOOKS_FILE"

    outdate
    remove_alert_type ask_user >/dev/null
    [[ "$(question_hooks)" == 0 ]] || fail "removing ask_user should apply to an outdated install"

    # A preference saved without touching the hooks is found and reconciled.
    enable_hooks_in_settings
    for types in "idle_prompt|ask_user" "idle_prompt"; do
        set_notify_types "$types"
        ! has_current_global_claude_hooks "$GLOBAL_SETTINGS_FILE" || fail "$types: question hook drift not detected"
        enable_single_tool claude >/dev/null
        has_current_global_claude_hooks "$GLOBAL_SETTINGS_FILE" || fail "$types: cn on claude did not reconcile"
    done
    [[ "$(question_hooks)" == 0 ]] || fail "cn on claude left a disabled question hook"

    # permission_prompt added and removed around ask_user needs no reinstall.
    add_alert_type permission_prompt >/dev/null
    add_alert_type ask_user >/dev/null
    remove_alert_type permission_prompt >/dev/null
    enable_single_tool claude >/dev/null
    [[ "$(question_hooks)" == 1 ]] || fail "a pending ask_user was lost"
    reset_alert_types >/dev/null
    [[ "$(question_hooks)" == 0 ]] || fail "reset should remove the question hook"
) || exit 1
pass "an outdated Claude install is reported and refreshed by cn on claude"

# ---------------------------------------------------------------------------
# tmux state
# ---------------------------------------------------------------------------
if ! command -v tmux >/dev/null 2>&1; then
    echo "SKIP: tmux unavailable"
    exit 0
fi
tmux -S "$socket" -f /dev/null new-session -d -s agent 'sleep 120'
TMUX=$(tmux -S "$socket" display-message -p '#{socket_path},#{pid},0')
TMUX_PANE=$(tmux -S "$socket" display-message -p '#{pane_id}')
export TMUX TMUX_PANE
# An unfocused window, where a badge would be applied.
TMUX_PANE=$(tmux new-window -d -P -F '#{pane_id}' 'sleep 120')

snapshot() {
    tmux show-options -w -t "$TMUX_PANE"
    tmux show-options -p -t "$TMUX_PANE"
    tmux display-message -p -t "$TMUX_PANE" '#{window_name}'
}
option() { tmux show-options -wqv -t "$TMUX_PANE" "$1"; }

check_untouched() {
    local label="$1" before
    reset_logs
    before="$(snapshot)"
    notify "$payload"
    expect_alerts "$label" 1
    [[ "$(snapshot)" == "$before" ]] || fail "$label: the tmux window changed"
}

printf '%s\n' "ask_user|permission_prompt" > "$prefs/notify-types"
check_untouched "idle window"

printf '%s\n' '{"hook_event_name":"UserPromptSubmit","session_id":"s"}' |
    PATH="$fake_path" bash "$NOTIFIER" UserPromptSubmit claude test-project
[[ -n "$(option @code_notify_running)" ]] || fail "the test run did not start"
check_untouched "live run"

notify '{"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"ls"}}'
[[ -z "$(option @code_notify_running)" && -n "$(option @code_notify_resume_pending)" ]] ||
    fail "the test approval did not pause the run"
check_untouched "waiting question"
pass "agent_needs_input leaves an idle, running or waiting tmux window unchanged"
