#!/bin/bash

# Claude's quota_auto_resume_stale and quota_auto_resume_disabled alerts:
# always on, never throttled, fixed wording, limit sound, and a badge only on
# a tmux window that has none, runs nothing and waits for nothing.

set -euo pipefail

ROOT_DIR="$(builtin cd "$(dirname "$0")/.." && pwd)"
NOTIFIER="$ROOT_DIR/lib/code-notify/core/notifier.sh"
test_dir="$(mktemp -d)"
socket="$test_dir/tmux"
owner=""
cleanup() {
    [[ -z "$owner" ]] || kill "$owner" 2>/dev/null || true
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
export CODE_NOTIFY_TAIL_SYNC=1 CODE_NOTIFY_SKIP_USAGE_CHECK=1
export CODE_NOTIFY_NOTIFICATION_RATE_LIMIT_SECONDS=180
export CODE_NOTIFY_TMUX_AGENT_EXIT_POLL_SECONDS=0 CODE_NOTIFY_TMUX_RESUME_POLL_SECONDS=0
export CODE_NOTIFY_TMUX_INTERRUPT_SECONDS=0
prefs="$HOME/.claude/notifications"
fake_bin="$test_dir/bin"
mkdir -p "$prefs" "$HOME/.claude/logs" "$fake_bin" "$test_dir/sounds/limit"
alert_log="$test_dir/alerts.log"
persist_log="$test_dir/persistent.log"
sound_log="$test_dir/sound.log"
speech_log="$test_dir/speech.log"
notify_log="$HOME/.claude/logs/notifications.log"

case "$(uname -s)" in
    Darwin)
        player="afplay"
        cat > "$fake_bin/terminal-notifier" <<EOF
#!/bin/bash
if [[ "\${1:-}" == "-help" ]]; then exit 0; fi
printf '%s\n' "\$*" >> "$alert_log"
EOF
        cat > "$fake_bin/alerter" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$persist_log"
EOF
        cat > "$fake_bin/say" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$speech_log"
EOF
        ;;
    Linux)
        player="paplay"
        cat > "$fake_bin/notify-send" <<EOF
#!/bin/bash
if [[ "\$*" == *"--urgency=critical"* ]]; then printf '%s\n' "\$*" >> "$persist_log"; fi
printf '%s\n' "\$*" >> "$alert_log"
EOF
        ;;
    *)
        echo "SKIP: unsupported OS for Claude quota resume delivery"
        exit 0
        ;;
esac
cat > "$fake_bin/$player" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$sound_log"
EOF
chmod +x "$fake_bin"/*
fake_path="$fake_bin:/usr/bin:/bin:/usr/sbin:/sbin"
if command -v tmux >/dev/null 2>&1; then
    ln -s "$(command -v tmux)" "$fake_bin/tmux"
fi

payload() {
    printf '{"hook_event_name":"Notification","notification_type":"quota_auto_resume_%s","type":"permission_prompt","error":"server_error","title":"s3cret","message":"s3cret idle_prompt"}' "$1"
}
event() {
    printf '%s\n' "$2" | PATH="$fake_path" bash "$NOTIFIER" "$1" claude test-project
}
quota() { event notification "$(payload "$1")"; }

lines() { if [[ -f "$1" ]]; then wc -l < "$1" | tr -d ' '; else echo 0; fi; }
wait_for_lines() {
    for _ in $(seq 1 100); do
        [[ "$(lines "$1")" -lt "$2" ]] || return 0
        sleep 0.05
    done
    return 1
}
reset_logs() { rm -f "$alert_log" "$persist_log" "$sound_log" "$speech_log" "$notify_log"; }

expect_alerts() {
    [[ "$(lines "$alert_log")" == "$2" ]] || fail "$1: expected $2 alerts, got $(lines "$alert_log")"
    [[ "$(lines "$notify_log")" == "$2" ]] || fail "$1: expected $2 log lines, got $(lines "$notify_log")"
}

# ---------------------------------------------------------------------------
# Delivery
# ---------------------------------------------------------------------------
home_files() { find "$HOME" -type f ! -name notifications.log | sort; }

# Sticky delivery for everything else must not reach these alerts.
printf '%s\n' "stop|idle_prompt|permission_prompt|ask_user" > "$prefs/persist-types"
files_before="$(home_files)"
quota stale
quota stale
quota disabled
quota disabled
expect_alerts "default preferences, repeated" 4
[[ "$(home_files)" == "$files_before" ]] || fail "a quota alert left a rate-limit stamp or marker behind"
[[ "$(lines "$persist_log")" == 0 ]] || fail "quota alerts should not be sticky"
[[ "$(grep -c "Usage Limit Reset.*Press Enter to resume" "$alert_log")" == 2 ]] || fail "unexpected stale wording"
[[ "$(grep -c "Automatic Resume Ended.*stopped retrying" "$alert_log")" == 2 ]] || fail "unexpected disabled wording"
if grep -q "Limit Reached" "$alert_log"; then
    fail "quota follow-ups should not say the limit was reached"
fi
if [[ "$(uname -s)" == "Darwin" ]]; then
    groups="$(sed -nE 's/.*-group ([^ ]+).*/\1/p' "$alert_log" | sort -u | wc -l | tr -d ' ')"
    [[ "$groups" == 4 ]] || fail "quota alerts should not replace each other"
fi
if grep -q "s3cret" "$alert_log" "$notify_log"; then
    fail "payload text reached an alert or the log"
fi
pass "quota resume alerts are always on, repeat freely and use fixed wording"

reset_logs
(
    source "$ROOT_DIR/lib/code-notify/utils/snooze.sh"
    printf '%s\n' "$(( $(date +%s) + 600 ))" > "$SNOOZE_FILE"
    quota stale
    rm -f "$SNOOZE_FILE"
)
: > "$prefs/disabled"
# The global switch applies to hooks without a project argument.
payload stale | PATH="$fake_path" bash "$NOTIFIER" notification claude
expect_alerts "snoozed or off" 0
quota stale
expect_alerts "project hook while off" 1
rm -f "$prefs/disabled"
pass "quota resume alerts honor snooze and off"

reset_logs
: > "$test_dir/sounds/limit/limit.aiff"
: > "$prefs/sound-enabled"
printf '%s\n' "$test_dir/sounds" > "$prefs/sound-pool"
[[ "$(uname -s)" != "Darwin" ]] || printf '%s\n' "Samantha" > "$prefs/voice-enabled"
quota stale
wait_for_lines "$sound_log" 1 || fail "no sound was played"
grep -q "limit/limit.aiff" "$sound_log" || fail "expected the limit sound"
if [[ "$(uname -s)" == "Darwin" ]]; then
    wait_for_lines "$speech_log" 1 || fail "nothing was spoken"
    grep -q "Press Enter to resume" "$speech_log" || fail "unexpected spoken wording"
    ! grep -q "s3cret" "$speech_log" || fail "payload text was spoken"
fi
rm -f "$prefs/sound-enabled" "$prefs/voice-enabled"
pass "quota resume alerts use the limit sound and fixed speech"

# ---------------------------------------------------------------------------
# tmux state
# ---------------------------------------------------------------------------
if ! command -v tmux >/dev/null 2>&1; then
    echo "SKIP: tmux unavailable"
    exit 0
fi
tmux -S "$socket" -f /dev/null new-session -d -s quota 'sleep 120'
TMUX=$(tmux -S "$socket" display-message -p '#{socket_path},#{pid},0')
TMUX_PANE=$(tmux -S "$socket" display-message -p '#{pane_id}')
export TMUX TMUX_PANE

new_window() { TMUX_PANE=$(tmux new-window -d -P -F '#{pane_id}' -n work 'sleep 120'); }
option() { tmux show-options -wqv -t "$TMUX_PANE" "$1"; }
name() { tmux display-message -p -t "$TMUX_PANE" '#{window_name}'; }
snapshot() {
    tmux show-options -w -t "$TMUX_PANE"
    tmux show-options -p -t "$TMUX_PANE"
    name
}
prompt() { event UserPromptSubmit '{"hook_event_name":"UserPromptSubmit","session_id":"s"}'; }

check_untouched() {
    local label="$1" kind before
    for kind in stale disabled; do
        reset_logs
        before="$(snapshot)"
        quota "$kind"
        expect_alerts "$label, $kind" 1
        [[ "$(snapshot)" == "$before" ]] || fail "$label, $kind: the tmux window changed"
    done
}

for kind in stale disabled; do
    new_window
    quota "$kind"
    [[ "$(name)" == "⏳ work" ]] || fail "$kind: an unbadged window should get the limit badge"
    [[ -z "$(option @code_notify_running)$(option @code_notify_resume_pending)" ]] ||
        fail "$kind: a quota alert should not change the running state"
done

new_window
prompt
[[ -n "$(option @code_notify_running)" ]] || fail "the test run did not start"
check_untouched "live run"

event StopFailure '{"hook_event_name":"StopFailure","error":"rate_limit"}'
[[ "$(name)" == "⏳ work" && -n "$(option @code_notify_resume_pending)" ]] ||
    fail "a real rate limit should still pause the run"
check_untouched "limit wait"

prompt
event notification '{"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"echo quota_auto_resume_stale"}}'
[[ "$(name)" == "💬 work" && -n "$(option @code_notify_resume_pending)" ]] ||
    fail "the test approval did not pause the run"
check_untouched "later approval"

# An approval in a window the user was looking at parks a pause and leaves no
# badge. Exit tracking for that pane must keep its owner.
new_window
sleep 120 >/dev/null 2>&1 & owner=$!
disown "$owner"
CODE_NOTIFY_TMUX_AGENT_PID="$owner" bash "$ROOT_DIR/lib/code-notify/utils/tmux.sh" running-pause
tmux set-option -w -t "$TMUX_PANE" @code_notify_agent_pid "$owner"
[[ "$(name)" == "work" && -n "$(option @code_notify_resume_pending)" ]] ||
    fail "the test pause should leave no badge"
check_untouched "unbadged pause"
kill "$owner"
owner=""

new_window
prompt
event PreToolUse '{"hook_event_name":"PreToolUse","tool_name":"AskUserQuestion","tool_input":{}}'
[[ "$(name)" == "🙋 work" ]] || fail "the test question did not badge the window"
check_untouched "later question"

prompt
event StopFailure '{"hook_event_name":"StopFailure","error":"server_error"}'
[[ "$(name)" == "🧨 work" ]] || fail "another failure should still be an error"
pass "quota resume alerts badge only an idle, unclaimed tmux window"
