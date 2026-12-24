#!/bin/bash

# Codex requests that wait for the user must alert, and must keep the window
# marked as waiting until they are answered:
#   - a blocking question alerts whatever JSON parser is available
#   - a tool argument named autoAccepted does not silence an approval
#   - subagents sharing the pane do not end the wait for a question

set -e

SCRIPT_DIR="$(builtin cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Lets the same cases run against another checkout.
NOTIFIER="${CODE_NOTIFY_TEST_NOTIFIER:-$SCRIPT_DIR/../lib/code-notify/core/notifier.sh}"

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1" >&2; exit 1; }

test_dir="$(mktemp -d)"
socket="$test_dir/tmux"
cleanup() {
    tmux -S "$socket" kill-server 2>/dev/null || true
    rm -rf "$test_dir"
}
trap cleanup EXIT

export HOME="$test_dir/home"
export CODEX_HOME="$HOME/.codex"
unset TMUX TMUX_PANE CLAUDE_HOOK_TYPE CLAUDE_AUTO_ACCEPT OPENCODE OPENCODE_PID
export CODE_NOTIFY_NOTIFICATION_RATE_LIMIT_SECONDS=0
fake_bin="$test_dir/bin"
notices="$test_dir/notices"
mkdir -p "$HOME/.claude/notifications" "$CODEX_HOME" "$fake_bin"
: > "$notices"
printf 'permission_prompt|ask_user' > "$HOME/.claude/notifications/notify-types"
printf '%s\n' '{"hooks":{"PreToolUse":[{"hooks":[{"command":"/x/code-notify/core/notifier.sh Question codex"}]}]}}' > "$CODEX_HOME/hooks.json"
for tool in terminal-notifier notify-send osascript wsl-notify-send.exe; do
    # A capability probe such as "-help" is not an alert.
    printf '#!/bin/bash\n[[ $# -gt 1 ]] || exit 0\nprintf "%%s\\n" "$*" >> "%s"\n' "$notices" > "$fake_bin/$tool"
done
for tool in afplay say paplay aplay; do
    printf '#!/bin/bash\nexit 0\n' > "$fake_bin/$tool"
done
chmod +x "$fake_bin"/*
export PATH="$fake_bin:$PATH"

# Make the parsers named in HIDDEN_TOOLS unavailable to the notifier.
command() {
    if [[ "$1" == -v && " ${HIDDEN_TOOLS:-} " == *" ${2:-} "* ]]; then return 1; fi
    builtin command "$@"
}
jq() { command -v jq >/dev/null || return 127; builtin command jq "$@"; }
python3() { command -v python3 >/dev/null || return 127; builtin command python3 "$@"; }
export -f command jq python3

# Send payload $3 to the hook "$1 $2"; print how many alerts it raised.
alerts() {
    local before
    before=$(wc -l < "$notices")
    printf '%s' "$3" | bash "$NOTIFIER" "$1" "$2" demo >/dev/null 2>&1
    echo $(( $(wc -l < "$notices") - before ))
}
expect() {
    local want="$1" label="$2" got
    shift 2
    got=$(alerts "$@")
    [[ "$got" == "$want" ]] || fail "$label: expected $want alerts, got $got ($parser)"
}

question='{"session_id":"s","turn_id":"t","hook_event_name":"PreToolUse","tool_name":"request_user_input","tool_input":{"questions":[{"id":"color","question":"Which color?"}]},"tool_use_id":"q1"}'
child='"turn_id":"t","agent_id":"worker"'

for parser in jq python3 none; do
    case "$parser" in
        jq) HIDDEN_TOOLS="python3" ;;
        python3) HIDDEN_TOOLS="jq" ;;
        none) HIDDEN_TOOLS="jq python3" ;;
    esac
    export HIDDEN_TOOLS
    if [[ "$parser" == jq ]] && ! builtin command -v jq >/dev/null 2>&1; then continue; fi

    expect 1 "readable question" Question codex "$question"
    expected_text='Codex needs your input'
    [[ "$parser" == none ]] || expected_text='Which color?'
    tail -n 1 "$notices" | grep -q "$expected_text" || fail "wrong question text ($parser)"
    for questions in 'null' '[]' '"text"' '[null]' '[{"renamed":"x"}]' '[{"question":""}]' '[{"question":7}]'; do
        unreadable="${question/\[\{*\}\]/$questions}"
        [[ "$unreadable" != "$question" ]] || fail "test payload was not rewritten"
        expect 1 "question list $questions" Question codex "$unreadable"
        tail -n 1 "$notices" | grep -q 'Codex needs your input' || fail "missing generic text for $questions ($parser)"
    done
    expect 1 "missing input" Question codex '{"hook_event_name":"PreToolUse","tool_name":"functions.request_user_input"}'
    expect 1 "agent_id among the arguments" Question codex "${question/\"id\":\"color\"/\"agent_id\":\"color\"}"
    expect 0 "subagent question" Question codex "${question/\"turn_id\":\"t\"/$child}"
    expect 0 "answered question" Question codex "${question/PreToolUse/PostToolUse}"
    expect 0 "async question before acceptance" Question codex "${question/user_input\"/user_input_async\"}"
    expect 0 "invalid payload" Question codex 'invalid'

    approval='{"hook_event_name":"PermissionRequest","turn_id":"t","tool_name":"mcp__demo__send","tool_input":{"autoAccepted":false}}'
    expect 1 "approval" notification codex "$approval"
    expect 1 "approval with an autoAccepted argument" notification codex "${approval/false/true}"
    if [[ "$parser" != none ]]; then
        expect 0 "automatically accepted event" notification codex '{"autoAccepted": true,"hook_event_name":"PermissionRequest","tool_name":"Bash"}'
        expect 1 "autoAccepted that is not true" notification codex '{"autoAccepted":"x","hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"autoAccepted":true}}'
    fi
done
unset HIDDEN_TOOLS
pass "blocking questions alert with every parser and with none"
pass "only a top-level autoAccepted flag silences an approval"

if ! builtin command -v tmux >/dev/null 2>&1; then
    pass "tmux not installed; skipping the waiting state cases"
    exit 0
fi

tmux -f /dev/null -S "$socket" new-session -d -s waiting 'sleep 600'
TMUX="$(tmux -S "$socket" display-message -p '#{socket_path},#{pid},0')"
TMUX_PANE="$(tmux -S "$socket" display-message -p '#{pane_id}')"
export TMUX TMUX_PANE CODE_NOTIFY_TMUX_BADGE_VISIBLE=true
export CODE_NOTIFY_TMUX_AGENT_EXIT_POLL_SECONDS=0 CODE_NOTIFY_TMUX_RESUME_POLL_SECONDS=0

hook() { printf '%s' "$3" | bash "$NOTIFIER" "$1" "$2" >/dev/null 2>&1; }
state() {
    tmux display-message -p -t "$TMUX_PANE" \
        '#{?@code_notify_running,running,}#{?@code_notify_resume_pending,waiting,}'
}
badge() { tmux display-message -p -t "$TMUX_PANE" '#{@code_notify_badged_name}'; }
expect_waiting() {
    [[ "$(state)" == waiting ]] || fail "$1: expected waiting, got $(state)"
    [[ -n "$(badge)" ]] || fail "$1: the waiting badge is gone"
}
tool_event() {
    printf '{"session_id":"s",%s,"hook_event_name":"%s","tool_name":"%s","tool_input":{},"tool_use_id":"%s"}' \
        "$1" "$2" "$3" "$4"
}
parent='"turn_id":"t"'
ask() {
    hook UserPromptSubmit codex '{"hook_event_name":"UserPromptSubmit","session_id":"s","turn_id":"t"}'
    [[ "$(state)" == running ]] || fail "a prompt did not start the indicator: $(state)"
    hook Question codex "$question"
    expect_waiting "question"
}

answer="${question/PreToolUse/PostToolUse}"

ask
hook PostToolUse codex "$(tool_event "$child" PostToolUse Bash c1)"
expect_waiting "subagent tool result"
hook ResumeAfterInput codex "$(tool_event "$child" PreToolUse Bash c2)"
expect_waiting "subagent tool call"
hook ResumeAfterInput codex "$question"
expect_waiting "the question's own PreToolUse"
# Code mode can run another tool of the parent turn beside the question.
hook ResumeAfterInput codex "$(tool_event "$parent" PreToolUse Bash exec-1)"
expect_waiting "parent tool call"
hook PostToolUse codex "$(tool_event "$parent" PostToolUse Bash exec-1)"
expect_waiting "parent tool result"
hook PostToolUse codex "${answer/q1/q0}"
expect_waiting "answer to another question"
hook PostToolUse codex "$answer"
[[ "$(state)" == running ]] || fail "the answer did not resume the turn: $(state)"
pass "only its own answer ends the wait for a question"

# A payload without an id falls back to the tool name.
question_with_id="$question"
question="${question/,\"tool_use_id\":\"q1\"/}"
[[ "$question" != "$question_with_id" ]] || fail "test payload kept its id"
ask
hook PostToolUse codex "$(tool_event "$parent" PostToolUse Bash exec-1)"
expect_waiting "parent tool result without a question id"
hook PostToolUse codex "${question/PreToolUse/PostToolUse}"
[[ "$(state)" == running ]] || fail "an answer without an id did not resume: $(state)"
question="$question_with_id"
pass "a question without an id ends on the next question result"

# Approvals of a subagent, or of another pane in the window, still alert and
# leave the question's pause alone.
approval="$(tool_event "$child" PermissionRequest Bash c3)"
first_pane="$TMUX_PANE"
second_pane="$(tmux split-window -d -P -F '#{pane_id}' -t "$TMUX_PANE" 'sleep 600')"
for approval_pane in "$first_pane" "$second_pane"; do
    ask
    before=$(wc -l < "$notices")
    TMUX_PANE="$approval_pane" hook notification codex "$approval"
    [[ $(wc -l < "$notices") -eq $((before + 1)) ]] || fail "an approval did not alert during a question"
    expect_waiting "approval during a question"
    TMUX_PANE="$approval_pane" hook PostToolUse codex "$(tool_event "$child" PostToolUse Bash c3)"
    expect_waiting "answered approval during a question"
    [[ -z "$(tmux show-options -wqv -t "$TMUX_PANE" @code_notify_pause_fp)" ]] ||
        fail "the approval poll watches a window with an open question"
    approval_badge="$(badge)"
    hook PostToolUse codex "$answer"
    if [[ "$approval_pane" == "$second_pane" ]]; then
        # That approval may still be open, so the window waits for it.
        expect_waiting "answer while another pane has an approval"
        [[ "$(badge)" == "$approval_badge" ]] || fail "the other pane's approval lost its badge"
        hook PostToolUse codex "$answer"
        expect_waiting "late hook of the answered pane"
        TMUX_PANE="$second_pane" hook PostToolUse codex "$(tool_event "$child" PostToolUse Bash c3)"
    fi
    [[ "$(state)" == running ]] || fail "the answer did not resume after an approval: $(state)"
done
pass "approvals do not end the wait for a question"

# An answer in the other pane that emits no hook is seen by the pane watch.
ask
TMUX_PANE="$second_pane" hook notification codex "$approval"
hook PostToolUse codex "$answer"
expect_waiting "approval left for the pane watch"
(
    source "$(dirname "$NOTIFIER")/../utils/tmux.sh"
    tick=0
    tmux_resume_poll_capture() {
        [[ "$1" == "$second_pane" ]] || fail "the watch reads pane $1"
        # shellcheck disable=SC2034  # read by tmux.sh
        TMUX_RESUME_POLL_CONTENT="content $tick"
        # shellcheck disable=SC2034  # read by tmux.sh
        TMUX_RESUME_POLL_CANCEL_COUNT=0
    }
    activity=$(tmux display-message -p -t "$TMUX_PANE" '#{window_activity}')
    tmux set-option -w -t "$TMUX_PANE" @code_notify_resume_pending "$((activity - 5))"
    tmux_resume_poll_sweep
    tmux_resume_poll_sweep
    expect_waiting "approval on a still pane"
    for tick in 1 2; do tmux_resume_poll_sweep; done
)
[[ "$(state)" == running ]] || fail "the pane watch did not see the other pane resume: $(state)"
pass "an approval in another pane outlives the answer to a question"

ask
TMUX_PANE="$second_pane" hook notification codex "$approval"
CODE_NOTIFY_TMUX_RUNNING=false hook PostToolUse codex "$answer"
expect_waiting "approval in another pane, indicator off"
[[ -z "$(tmux show-options -wqv -t "$TMUX_PANE" @code_notify_pause_fp)" ]] || fail "the pane watch runs with the indicator off"
CODE_NOTIFY_TMUX_RUNNING=false TMUX_PANE="$second_pane" hook PostToolUse codex "$(tool_event "$child" PostToolUse Bash c3)"
[[ -z "$(state)$(badge)" ]] || fail "the other pane's hook left a badge with the indicator off: $(state)"

# With approvals in two other panes, the window waits until both have resumed,
# in either order, by their own hooks or by the pane watch.
third_pane="$(tmux split-window -d -P -F '#{pane_id}' -t "$TMUX_PANE" 'sleep 600')"
resume_by_hook() {
    TMUX_PANE="$1" hook PostToolUse codex "$(tool_event "$child" PostToolUse Bash c3)"
}
# Let the watch see pane $1 repaint; it must be the pane being watched.
resume_by_watch() (
    source "$(dirname "$NOTIFIER")/../utils/tmux.sh"
    tick=0
    tmux_resume_poll_capture() {
        [[ "$1" == "$watched" ]] || fail "the watch reads pane $1 instead of $watched"
        # shellcheck disable=SC2034  # read by tmux.sh
        TMUX_RESUME_POLL_CONTENT="content $tick"
        # shellcheck disable=SC2034  # read by tmux.sh
        TMUX_RESUME_POLL_CANCEL_COUNT=0
    }
    watched="$1"
    activity=$(tmux display-message -p -t "$TMUX_PANE" '#{window_activity}')
    tmux set-option -w -t "$TMUX_PANE" @code_notify_resume_pending "$((activity - 5))"
    for tick in 0 1 2; do tmux_resume_poll_sweep; done
)
ask_with_two_approvals() {
    ask
    TMUX_PANE="$second_pane" hook notification codex "$approval"
    TMUX_PANE="$third_pane" hook notification codex "$approval"
    hook PostToolUse codex "$answer"
    expect_waiting "answer while two other panes have approvals"
}
# The watch starts with the second pane, so only a hook can end the third first.
for case in "hook $second_pane hook $third_pane" "hook $third_pane hook $second_pane" \
    "watch $second_pane watch $third_pane" "hook $third_pane watch $second_pane"; do
    read -r first_way first second_way second <<< "$case"
    ask_with_two_approvals
    approval_badge="$(badge)"
    "resume_by_$first_way" "$first"
    expect_waiting "one of two approvals resumed ($case)"
    [[ "$(badge)" == "$approval_badge" ]] || fail "the remaining approval lost its badge ($case)"
    [[ "$(tmux show-options -wqv -t "$TMUX_PANE" @code_notify_pause_fp)" == "$second"* ]] ||
        fail "the remaining approval is not watched ($case)"
    "resume_by_$second_way" "$second"
    [[ "$(state)" == running ]] || fail "both approvals resumed, but the window is $(state) ($case)"
    [[ -z "$(ls "$HOME/.claude/notifications/state/resume-pending")" ]] || fail "a resume flag is left ($case)"
done

# A poll tick for the second pane that finishes after that pane's hook leaves
# the watch on the third pane alone, even within the same second.
ask_with_two_approvals
(
    source "$(dirname "$NOTIFIER")/../utils/tmux.sh"
    epoch=$(($(tmux display-message -p -t "$TMUX_PANE" '#{window_activity}') - 5))
    tmux set-option -w -t "$TMUX_PANE" @code_notify_resume_pending "$epoch"
    tmux set-option -w -t "$TMUX_PANE" @code_notify_pause_fp "$second_pane,0 1 1 1 0"
    tmux_resume_poll_capture() {
        resume_by_hook "$second_pane"
        tmux set-option -w -t "$TMUX_PANE" @code_notify_resume_pending "$epoch"
        tmux set-option -w -t "$TMUX_PANE" @code_notify_pause_fp "$third_pane,0 2 2 0 0"
        # shellcheck disable=SC2034  # read by tmux.sh
        TMUX_RESUME_POLL_CONTENT="changed"
        # shellcheck disable=SC2034  # read by tmux.sh
        TMUX_RESUME_POLL_CANCEL_COUNT=0
    }
    tmux_resume_poll_sweep
)
expect_waiting "late poll tick after a hand-over"
[[ "$(tmux show-options -wqv -t "$TMUX_PANE" @code_notify_pause_fp)" == "$third_pane,0 2 2 0 0" ]] ||
    fail "a late poll tick reset the watch on the remaining approval"
tmux kill-pane -t "$third_pane"
pass "approvals in two other panes are waited for in either order"

# An idle reminder in the other pane is no request to go on waiting for.
ask
(
    source "$(dirname "$NOTIFIER")/../utils/tmux.sh"
    TMUX_PANE="$second_pane"
    tmux_running_pause_for_input
)
expect_waiting "idle reminder during a question"
hook PostToolUse codex "$answer"
[[ "$(state)" == running ]] || fail "an idle reminder kept the window waiting: $(state)"
tmux kill-pane -t "$second_pane"
pass "an idle reminder in another pane does not prolong the wait"

# The fields of an answer count in any order.
ask
hook PostToolUse codex '{"agent_type":"x","hook_event_name":"PostToolUse","tool_input":{"questions":[]},"tool_name":"request_user_input","tool_use_id":"q1","agent_id":"worker"}'
expect_waiting "subagent result with agent_id last"
hook PostToolUse codex '{"hook_event_name":"PostToolUse","tool_name":"request_user_input","tool_use_id":"q1","tool_input":{"questions":[]},"agent_id":"worker"}'
expect_waiting "subagent result with only agent_id after tool_input"
hook PostToolUse codex '{"hook_event_name":"PostToolUse","tool_input":{"questions":[]},"tool_name":"request_user_input","tool_use_id":"q1"}'
[[ "$(state)" == running ]] || fail "an answer with tool_input first did not resume: $(state)"
pass "an answer is recognized in any field order"

# The same holds when the question opens while an approval is being handled.
expect_question_kept() {
    expect_waiting "$1"
    [[ -z "$(tmux show-options -wqv -t "$TMUX_PANE" @code_notify_pause_fp)" ]] ||
        fail "$1: the approval poll watches the question"
    hook PostToolUse codex "$answer"
    [[ "$(state)" == running ]] || fail "$1: the answer did not resume: $(state)"
}
prompt='{"hook_event_name":"UserPromptSubmit","session_id":"s","turn_id":"t"}'
window_id="$(tmux display-message -p -t "$TMUX_PANE" '#{window_id}')"

hook UserPromptSubmit codex "$prompt"
(
    source "$(dirname "$NOTIFIER")/../utils/tmux.sh"
    # shellcheck disable=SC2034  # read by tmux.sh
    CODE_NOTIFY_TMUX_AGENT_NAME=codex
    # Runs between the two transition locks of an approval pause.
    tmux_resume_poll_cancel_enabled() { hook Question codex "$question"; return 1; }
    tmux_running_pause_for_input watch
)
expect_question_kept "question between the approval's locks"

hook UserPromptSubmit codex "$prompt"
hook notification codex "$approval"
(
    source "$(dirname "$NOTIFIER")/../utils/tmux.sh"
    # An approval whose previous tick changed, so this tick would resume it.
    # The poll only looks at a pane with output since the pause.
    activity=$(tmux display-message -p -t "$window_id" '#{window_activity}')
    tmux set-option -w -t "$window_id" @code_notify_resume_pending "$((activity - 5))"
    tmux set-option -w -t "$window_id" @code_notify_pause_fp "$TMUX_PANE,0,1.1.1.1,codex 1 1 1 0"
    tmux_resume_poll_capture() {
        hook Question codex "$question"
        # shellcheck disable=SC2034  # read by tmux.sh
        TMUX_RESUME_POLL_CONTENT="changed"
        # shellcheck disable=SC2034  # read by tmux.sh
        TMUX_RESUME_POLL_CANCEL_COUNT=0
        : > "$test_dir/polled"
    }
    tmux_resume_poll_sweep
)
[[ -e "$test_dir/polled" ]] || fail "the poll tick did not reach the pane"
expect_question_kept "question during an approval poll tick"
pass "a question that overtakes an approval keeps waiting"

# A resume acts only on the wait it matched, with the indicator on or off.
for running in true false; do
    ask
    (
        source "$(dirname "$NOTIFIER")/../utils/tmux.sh"
        export CODE_NOTIFY_TMUX_RUNNING="$running"
        tmux_question_answered() { hook Question codex "${question/q1/q2}"; }
        tmux_running_resume_after_input <<< "$answer"
    )
    expect_waiting "question that replaced the answered one (running indicator: $running)"
    CODE_NOTIFY_TMUX_RUNNING="$running" hook PostToolUse codex "${answer/q1/q2}"
    [[ "$(state)" != waiting && "$(badge)" != *🙋* ]] ||
        fail "the answer left the window waiting (running indicator: $running)"
    [[ -z "$(ls "$HOME/.claude/notifications/state/resume-pending")" ]] || fail "the answer left a resume flag"
done
pass "a late answer does not clear a newer question"

# Without an open question, a subagent's hook still ends its own approval.
hook notification codex "$approval"
expect_waiting "approval alone"
hook PostToolUse codex "$(tool_event "$child" PostToolUse Bash c3)"
[[ "$(state)" == running ]] || fail "an answered subagent approval stayed waiting: $(state)"
pass "subagent approvals resume on the subagent's own hook"

# The next turn starts clean, also when the running indicator is disabled.
for running in true false; do
    ask
    export CODE_NOTIFY_TMUX_RUNNING="$running"
    hook UserPromptSubmit codex '{"hook_event_name":"UserPromptSubmit","session_id":"s","turn_id":"u"}'
    [[ -z "$(tmux show-options -wqv -t "$TMUX_PANE" @code_notify_question)" ]] ||
        fail "a new prompt kept the old question (running indicator: $running)"
    [[ "$(state)" != waiting ]] || fail "a new prompt left the window waiting (running indicator: $running)"
    [[ -z "$(ls "$HOME/.claude/notifications/state/resume-pending")" ]] || fail "a new prompt left a resume flag"
    unset CODE_NOTIFY_TMUX_RUNNING
done
hook UserPromptSubmit codex '{"hook_event_name":"UserPromptSubmit","session_id":"s","turn_id":"t"}'
hook Question codex "$question"
hook stop codex '{"hook_event_name":"Stop","session_id":"s","turn_id":"t"}'
[[ -z "$(tmux show-options -wqv -t "$TMUX_PANE" @code_notify_question)" ]] || fail "a finished turn kept its question"
pass "a question does not outlive its turn"
