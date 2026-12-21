#!/bin/bash
set -eu

root="$(builtin cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp" CODEX_HOME="$tmp/.codex" CLAUDE_HOME="$tmp/.claude"
export CLAUDE_SETTINGS_HOME="$CLAUDE_HOME" CODE_NOTIFY_TAIL_SYNC=1
export PATH="$tmp/bin:$PATH"
unset TMUX TMUX_PANE CLAUDE_HOOK_TYPE
mkdir -p "$tmp/bin" "$CODEX_HOME" "$CLAUDE_HOME/notifications"
printf 'ask_user|permission_prompt\n' > "$CLAUDE_HOME/notifications/notify-types"
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/codex"
printf '#!/bin/sh\necho "$*" >> "$HOME/notices"\n' > "$tmp/bin/terminal-notifier"
/bin/cp "$tmp/bin/terminal-notifier" "$tmp/bin/notify-send"
chmod +x "$tmp/bin/"*
hooks="$CODEX_HOME/hooks.json"
cli="$root/bin/code-notify"
notifier="$root/lib/code-notify/core/notifier.sh"

check_upgrade() (
    if [[ "$1" == python ]]; then
        command() {
            if [[ "$1" == -v && "${2:-}" == jq ]]; then return 1; fi
            builtin command "$@"
        }
        export -f command
    fi
    for missing in both PreToolUse PostToolUse; do
        python3 - "$hooks" "$notifier" "$missing" <<'PY'
import json, sys
path, script, missing = sys.argv[1:]
if missing == "both":
    hooks = {}
    for event, arg in [("Stop","stop"), ("UserPromptSubmit","UserPromptSubmit"),
                       ("PermissionRequest","notification"), ("PreToolUse","ResumeAfterInput"),
                       ("PostToolUse","PostToolUse")]:
        hooks[event] = [{"hooks":[{"type":"command","command":f"{script} {arg} codex"}]}]
    hooks["PreToolUse"].append({"matcher":"Bash","hooks":[{"type":"command","command":"custom-hook"}]})
else:
    with open(path) as f:
        hooks = json.load(f)["hooks"]
    hooks[missing] = [e for e in hooks[missing] if not e["hooks"][0]["command"].endswith(" Question codex")]
with open(path, "w") as f:
    json.dump({"hooks": hooks}, f)
PY
        bash "$cli" on codex >/dev/null
        [[ $(grep -c ' Question codex' "$hooks") == 2 ]]
        grep -q 'notification codex' "$hooks"
        grep -q 'custom-hook' "$hooks"
        bash "$cli" on codex | grep -q 'already enabled'
    done
    : > "$HOME/notices"
    question='{"tool_name":"request_user_input","hook_event_name":"PreToolUse","tool_input":{"questions":[{"question":"Choose?"}]}}'
    printf '{"agent_id":"worker",%s' "${question#\{}" | bash "$notifier" Question codex
    [[ ! -s "$HOME/notices" ]]
    printf '%s' "$question" | bash "$notifier" Question codex
    grep -q 'Choose?' "$HOME/notices"
    echo "PASS: Codex CLI upgrades missing question hooks and skips subagent questions ($1)"
)
if command -v jq >/dev/null; then check_upgrade jq; fi
check_upgrade python
