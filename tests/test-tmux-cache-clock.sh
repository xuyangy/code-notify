#!/bin/bash

# The prompt-cache-control extension for Claude Code draws a row above the
# input box whose countdown ticks every second, running turn or not. The tmux
# watches that read pane stillness must not count that clock as activity, and
# must still see everything else on the screen: a live turn keeps its
# indicator, and an unanswered dialog keeps waiting.

set -e

SCRIPT_DIR="$(builtin cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$SCRIPT_DIR/../lib/code-notify"

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; exit 1; }

TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT

export HOME="$TEST_DIR/home"
mkdir -p "$HOME/.claude/notifications"
export TMUX="$TEST_DIR/sock,1,0" TMUX_PANE="%3"
unset CODE_NOTIFY_TMUX_AGENT_NAME
# Upper case: the fakes run inside library functions whose locals would shadow
# a name such as "pane".
OPTS_DIR="$TEST_DIR/options"
SCREEN_FILE="$TEST_DIR/screen"
EVENTS_FILE="$TEST_DIR/events"
mkdir -p "$OPTS_DIR"

source "$LIB_DIR/utils/tmux.sh"

# A tmux with one window (@2) holding one pane (%3). Options live in files;
# #{@option} fields expand from them, so every row format the sweeps ask for
# is answered without being listed here.
tmux_expand() {
    local text="$1" out="" key
    while [[ "$text" == *'#{'* ]]; do
        out+="${text%%'#{'*}"
        text="${text#*'#{'}"
        key="${text%%\}*}"
        text="${text#*\}}"
        case "$key" in
            window_id) out+="@2" ;;
            pane_in_mode) out+="0" ;;
            window_activity) out+="$FAKE_NOW" ;;
            @*) [[ -f "$OPTS_DIR/$key" ]] && out+="$(< "$OPTS_DIR/$key")" ;;
        esac
    done
    printf '%s\n' "$out$text"
}
tmux_one() {
    local cmd="$1" unset_opt=0 fmt=""
    shift
    local -a rest=()
    while (( $# )); do
        case "$1" in
            -t) shift ;;
            -F) shift; fmt="$1" ;;
            -*) [[ "$1" == -*u* ]] && unset_opt=1 ;;
            *) rest+=("$1") ;;
        esac
        shift
    done
    case "$cmd" in
        capture-pane) /bin/cat "$SCREEN_FILE" ;;
        list-windows) tmux_expand "$fmt" ;;
        display-message) tmux_expand "${rest[0]:-}" ;;
        show-options) [[ ! -f "$OPTS_DIR/${rest[0]}" ]] || /bin/cat "$OPTS_DIR/${rest[0]}" ;;
        set-option)
            if (( unset_opt )); then
                rm -f "$OPTS_DIR/${rest[0]}"
            else
                printf '%s' "${rest[1]:-}" > "$OPTS_DIR/${rest[0]}"
            fi
            ;;
    esac
}
tmux() {
    local -a seg=()
    local arg
    for arg in "$@" ";"; do
        if [[ "$arg" == ";" ]]; then
            (( ${#seg[@]} == 0 )) || tmux_one "${seg[@]}" || return $?
            seg=()
        else
            seg+=("$arg")
        fi
    done
    return 0
}

# The clock moves by hand, so a watch window passes without sleeping.
FAKE_NOW="$(command date +%s)"
date() { if [[ "$*" == "+%s" ]]; then echo "$FAKE_NOW"; else command date "$@"; fi; }

# Record outcomes at the point where a watch acts.
tmux_settle_watch_notify() { echo "settle-stop badge_only=$4" >> "$EVENTS_FILE"; }
tmux_running_resume_window() { echo "resumed" >> "$EVENTS_FILE"; }
tmux_agent_exit_schedule_sweep() { return 0; }
tmux_resume_poll_schedule() { return 0; }
tmux_spinner_disarm_if_idle() { return 0; }

dialog=$'Do you want to proceed?\n❯ 1. Yes\n  2. No'
working="✶ Choreographing… (5m 14s · ↓ 15.0k tokens)"

# paint <transcript> <mm:ss> [icon]: the transcript, the cache row, the input box.
paint() {
    printf '%s\n%s cache ███████░░░ 65%% read 74.9k wrote 40.3k new 2 ⏱ %s 1h · warm: keep going   [-]\n❯ \n' \
        "$1" "${3:-●}" "$2" > "$SCREEN_FILE"
}
running() { [[ -f "$OPTS_DIR/@code_notify_running" ]]; }
reset_window() {
    rm -f "$OPTS_DIR"/@*
    : > "$EVENTS_FILE"
}
start_run() {
    reset_window
    printf '%s' "$FAKE_NOW" > "$OPTS_DIR/@code_notify_running"
}
# The state a Stop leaves when it keeps the indicator for a queued prompt.
start_preserved_run() {
    start_run
    printf '%s' "%3" > "$OPTS_DIR/@code_notify_settle_pane"
    printf '%s' "claude proj" > "$OPTS_DIR/@code_notify_settle_ctx"
    printf '1' > "$OPTS_DIR/@code_notify_settle_badge_only"
}
# Four sweeps, 5s apart, with the countdown lower on each one.
sweep_ticks() {
    local text="$1" icon="${2:-●}" left
    for left in 10:01 9:56 9:51 9:46; do
        paint "$text" "$left" "$icon"
        tmux_agent_exit_sweep
        FAKE_NOW=$((FAKE_NOW + 5))
    done
}

# --- checksum: only the clock of a cache row is ignored ---
sum_of() { paint "$@"; tmux_pane_activity_checksum "$(/bin/cat "$SCREEN_FILE")"; }
for locale in C "${LC_ALL:-${LANG:-C}}"; do
    for icon in "●" "▲" "○" "✖"; do
        [[ "$(LC_ALL=$locale sum_of "done" 1:00:00 "$icon")" == "$(LC_ALL=$locale sum_of "done" 9:59 "$icon")" ]] \
            || fail "the $icon cache clock should not change the checksum ($locale)"
    done
done
[[ "$(sum_of "done" 59:43)" != "$(sum_of "done." 59:43)" ]] \
    || fail "transcript changes above the cache row must change the checksum"
[[ "$(sum_of "done" 59:43 "●")" != "$(sum_of "done" 59:43 "✖")" ]] \
    || fail "a cache state change must change the checksum"
for row in "deploy ⏱ %s left" "● build cache 65%% ⏱ %s" "⏱ %s"; do
    # shellcheck disable=SC2059
    [[ "$(tmux_pane_activity_checksum "$(printf "$row" 59:43)")" != \
        "$(tmux_pane_activity_checksum "$(printf "$row" 59:41)")" ]] \
        || fail "a clock outside the cache row must count as activity: $row"
done
plain=$'line one\nline two'
[[ "$(tmux_pane_activity_checksum "$plain")" == "$(printf '%s\n' "$plain" | cksum)" ]] \
    || fail "a pane without a cache row should keep its plain checksum"
pass "only the cache row's clock is ignored"

# --- preserved Stop with no successor: the indicator comes down ---
for icon in "●" "✖"; do
    start_preserved_run
    sweep_ticks "✻ Churned for 14s" "$icon"
    ! running || fail "an idle pane should retire the preserved indicator ($icon)"
    [[ "$(/bin/cat "$EVENTS_FILE")" == "settle-stop badge_only=1" ]] \
        || fail "the preserve should reconcile once, badge only (got: $(/bin/cat "$EVENTS_FILE"))"
done
pass "a ticking cache clock does not hold up a finished turn"

# --- preserved Stop with a live successor: the indicator stays ---
start_preserved_run
for n in 1 2 3 4; do
    paint "streamed line $n" "9:5$n"
    tmux_agent_exit_sweep
    FAKE_NOW=$((FAKE_NOW + 5))
done
running || fail "a pane that prints output must keep its indicator"
start_preserved_run
sweep_ticks "$working"
running || fail "a frozen working line must keep the indicator"
start_preserved_run
sweep_ticks "$dialog"
running || fail "a dialog on screen must keep the indicator"
[[ ! -s "$EVENTS_FILE" ]] || fail "a live successor must not be completed (got: $(/bin/cat "$EVENTS_FILE"))"
# The dialog goes away: the window restarts, then the watch reconciles.
sweep_ticks "✻ Churned for 14s"
! running || fail "the watch should reconcile once the pane looks idle"
pass "a live successor keeps its indicator"

# --- the allowlist watch (Codex /review) has no busy veto ---
start_run
printf '%s' "%3" > "$OPTS_DIR/@code_notify_settle_pane"
printf '%s' "codex proj" > "$OPTS_DIR/@code_notify_settle_ctx"
sweep_ticks "$working"
sweep_ticks "$working"
[[ "$(/bin/cat "$EVENTS_FILE")" == "settle-stop badge_only=" ]] \
    || fail "a busy-looking review must still complete (got: $(/bin/cat "$EVENTS_FILE"))"
pass "the ordinary settle watch is unchanged"

# --- interrupted turn: the clock does not hide it, a working line does ---
interrupted="  ⎿  Interrupted · What should Claude do instead?"
start_run
printf '%s' "%3" > "$OPTS_DIR/@code_notify_interrupt_pane"
sweep_ticks "$interrupted"
! running || fail "an interrupted turn should retire the indicator"
start_run
printf '%s' "%3" > "$OPTS_DIR/@code_notify_interrupt_pane"
sweep_ticks "$interrupted"$'\n'"$working"
running || fail "a working line must keep the indicator"
[[ ! -s "$EVENTS_FILE" ]] || fail "an interrupt must stay silent (got: $(/bin/cat "$EVENTS_FILE"))"
pass "the interrupt watch sees through the cache clock"

# --- approval poll: the clock is not an answer, new output is ---
# The dialog text here is one the markers do not recognise, so only the pane
# checksum separates waiting from working.
reset_window
printf '%s' "$FAKE_NOW" > "$OPTS_DIR/@code_notify_resume_pending"
printf '%s' "%3,0,gen.1,claude" > "$OPTS_DIR/@code_notify_pause_fp"
printf '%s' "engage" > "$OPTS_DIR/@code_notify_clear_mode"
poll() {
    FAKE_NOW=$((FAKE_NOW + 2))
    paint "$1" "$2"
    tmux_resume_poll_sweep
}
for left in 9:59 9:57 9:55 9:53 9:51; do
    poll "Pick a deployment target" "$left"
done
[[ "$(/bin/cat "$OPTS_DIR/@code_notify_pause_fp")" == "%3,0,gen.1,claude "*" 0 0" ]] \
    || fail "the poll should have recorded a baseline and seen no change"
[[ ! -s "$EVENTS_FILE" ]] || fail "a ticking clock must not resume an unanswered prompt"
[[ -f "$OPTS_DIR/@code_notify_resume_pending" ]] || fail "the prompt must stay pending"
[[ "$(/bin/cat "$OPTS_DIR/@code_notify_clear_mode")" == "engage" ]] \
    || fail "the waiting badge must stay"
poll "Pick a deployment target"$'\n'"$dialog" 9:49
poll "Pick a deployment target"$'\n'"$dialog"$'\nx' 9:47
[[ ! -s "$EVENTS_FILE" ]] || fail "a recognised dialog must not resume"
poll "deploying step 1" 9:45
poll "deploying step 2" 9:43
poll "deploying step 3" 9:41
[[ "$(/bin/cat "$EVENTS_FILE")" == "resumed" ]] \
    || fail "output after the answer should resume once (got: $(/bin/cat "$EVENTS_FILE"))"
pass "the approval poll waits through the clock and resumes on real output"
