#!/bin/bash
set -e

command -v tmux >/dev/null || { echo "SKIP: tmux unavailable"; exit 0; }
root="$(builtin cd "$(dirname "$0")/.." && pwd)"
notifier="$root/lib/code-notify/core/notifier.sh"
library="$root/lib/code-notify/utils/tmux.sh"
tmp=$(mktemp -d)
socket="$tmp/tmux"
trap 'tmux -S "$socket" kill-server 2>/dev/null || true; rm -rf "$tmp"' EXIT
unset TMUX TMUX_PANE CLAUDE_HOOK_TYPE
export HOME="$tmp" CODE_NOTIFY_TMUX_AGENT_EXIT_POLL_SECONDS=0 CODE_NOTIFY_TMUX_RESUME_POLL_SECONDS=0
export CODE_NOTIFY_TMUX_INTERRUPT_SECONDS=0
tmux -S "$socket" -f /dev/null new-session -d -s resume 'sleep 60'
TMUX=$(tmux -S "$socket" display-message -p '#{socket_path},#{pid},0')
TMUX_PANE=$(tmux -S "$socket" display-message -p '#{pane_id}')
export TMUX TMUX_PANE
window=$(tmux display-message -p '#{window_id}')

turn_event() {
    printf '{"hook_event_name":"%s","session_id":"test","turn_id":"%s"}' "$1" "$resume" |
        bash "$notifier" "$1" codex
}

for resume in PostToolUse ResumeAfterInput poll; do
    turn_event UserPromptSubmit
    bash "$library" running-pause
    [[ -n $(tmux show-options -wqv @code_notify_resume_pending) ]]
    if [[ "$resume" == poll ]]; then
        # Invoke the poll's transition without relying on a timer or repaint.
        (
            # shellcheck source=lib/code-notify/utils/tmux.sh
            source "$library"
            tmux_running_resume_window "$window"
        )
    else
        bash "$notifier" "$resume" codex
    fi
    [[ -n $(tmux show-options -wqv @code_notify_running) ]]
    [[ $(tmux show-options -wqv @code_notify_codex_turn) == "$TMUX_PANE:test:$resume" ]] ||
        { echo "FAIL: $resume lost the Codex turn"; exit 1; }
    turn_event Interrupt
    [[ $(tmux display-message -p '#{@code_notify_running}|#{@code_notify_codex_turn}|#{@code_notify_idle_watch}') == '||' ]]
    [[ ! -s "$HOME/.claude/logs/notifications.log" ]]
    echo "PASS: Interrupt silently ends the turn after $resume"
done

turn_event UserPromptSubmit
CODE_NOTIFY_TMUX_AGENT_NAME=codex bash "$library" running-start
[[ -z $(tmux show-options -wqv @code_notify_codex_turn) ]]
echo "PASS: a fresh start discards the previous turn"
