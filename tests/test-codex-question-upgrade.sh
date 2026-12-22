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
printf '#!/bin/sh\ntouch "$HOME/codex-invoked"\nexit 1\n' > "$tmp/bin/codex"
printf '#!/bin/sh\necho "$*" >> "$HOME/notices"\n' > "$tmp/bin/terminal-notifier"
/bin/cp "$tmp/bin/terminal-notifier" "$tmp/bin/notify-send"
chmod +x "$tmp/bin/"*
hooks="$CODEX_HOME/hooks.json"
cli="$root/bin/code-notify"
notifier="$root/lib/code-notify/core/notifier.sh"

prepare_upgrade() {
    python3 - "$hooks" "$notifier" "$1" <<'PY'
import json, sys
path, script, missing = sys.argv[1:]
if missing == "legacy":
    hooks = {}
    for event, arg in [("Stop","stop"), ("UserPromptSubmit","UserPromptSubmit"),
                       ("PermissionRequest","notification"), ("PreToolUse","ResumeAfterInput"),
                       ("PostToolUse","PostToolUse")]:
        hooks[event] = [{"hooks":[{"type":"command","command":f"{script} {arg} codex"}]}]
    hooks["PreToolUse"].append({"matcher":"Bash","hooks":[{"type":"command","command":"custom-hook"}]})
    hooks["Interrupt"] = [{"hooks":[{"type":"command","command":"custom-interrupt"}]}]
    hooks["PermissionRequest"].append({"matcher":"*","hooks":[{"type":"command","command":"custom-approval"}]})
else:
    with open(path) as f:
        hooks = json.load(f)["hooks"]
    if missing in ("PermissionRequest", "StaleApproval"):
        for entry in hooks["PermissionRequest"]:
            if entry["hooks"][0]["command"].endswith(" notification codex"):
                if missing == "StaleApproval":
                    entry["hooks"][0]["command"] = "/old/code-notify/lib/code-notify/core/notifier.sh notification codex"
                else:
                    entry["matcher"] = "^Bash$"
    else:
        action = "Interrupt" if missing == "Interrupt" else "Question"
        hooks[missing] = [e for e in hooks[missing] if not e["hooks"][0]["command"].endswith(f" {action} codex")]
with open(path, "w") as f:
    json.dump({"hooks": hooks}, f)
PY
}

check_upgrade() (
    printf 'ask_user\n' > "$CLAUDE_HOME/notifications/notify-types"
    # Exercise a bundled client with no CLI on PATH and a CLI that fails
    # on --version. Neither install should execute the client.
    export TEST_BACKEND="$1"
    command() {
        if [[ "$1" == -v && "$TEST_BACKEND" == python ]]; then
            case "${2:-}" in jq|codex) return 1 ;; esac
        fi
        builtin command "$@"
    }
    export -f command
    advice=$(bash "$cli" alerts add permission_prompt)
    [[ "$advice" == *"cn on codex"* ]]
    for missing in legacy PreToolUse PostToolUse Interrupt PermissionRequest StaleApproval; do
        prepare_upgrade "$missing"
        if [[ "$missing" == PermissionRequest || "$missing" == StaleApproval ]]; then
            report=$(bash "$cli" status)
            grep -q 'Codex: .*ENABLED' <<< "$report"
            [[ "$report" == *"Approval alerts: REPAIR NEEDED"*"cn on codex"* ]]
        fi
        bash "$cli" on codex >/dev/null
        if [[ "$missing" == PermissionRequest || "$missing" == StaleApproval ]]; then
            report=$(bash "$cli" status)
            [[ "$report" == *"Approval alerts: ENABLED"* ]]
        fi
        [[ $(grep -c ' Question codex' "$hooks") == 2 ]]
        [[ $(grep -c ' Interrupt codex' "$hooks") == 1 ]]
        grep -q 'custom-interrupt' "$hooks"
        grep -q 'custom-approval' "$hooks"
        python3 - "$hooks" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    entries = json.load(f)["hooks"]["PermissionRequest"]
assert [e.get("matcher") for e in entries for h in e["hooks"]
        if h["command"].endswith(" notification codex")] == ["*"], entries
PY
        grep -q 'custom-hook' "$hooks"
        bash "$cli" on codex | grep -q 'already enabled'
    done
    # Both removal paths must recognize a narrowed managed hook.
    prepare_upgrade PermissionRequest
    bash "$cli" off codex >/dev/null
    ! grep -q ' notification codex' "$hooks" || exit 1
    grep -q 'custom-approval' "$hooks"
    bash "$cli" on codex >/dev/null
    prepare_upgrade PermissionRequest
    bash "$cli" alerts remove permission_prompt >/dev/null
    bash "$cli" on codex >/dev/null
    ! grep -q ' notification codex' "$hooks" || exit 1
    grep -q 'custom-approval' "$hooks"
    [[ $(grep -c ' Interrupt codex' "$hooks") == 1 ]]
    : > "$HOME/notices"
    question='{"tool_name":"request_user_input","hook_event_name":"PreToolUse","tool_input":{"questions":[{"question":"Choose?"}]}}'
    printf '{"agent_id":"worker",%s' "${question#\{}" | bash "$notifier" Question codex
    [[ ! -s "$HOME/notices" ]]
    printf '%s' "$question" | bash "$notifier" Question codex
    grep -q 'Choose?' "$HOME/notices"
    bash "$cli" off codex >/dev/null
    ! grep -q ' Interrupt codex' "$hooks" || exit 1
    grep -q 'custom-interrupt' "$hooks"
    grep -q 'custom-approval' "$hooks"
    [[ ! -e "$HOME/codex-invoked" ]]
    echo "PASS: Codex upgrades and removes managed interrupt and approval hooks ($1)"
    echo "PASS: Codex CLI upgrades missing question hooks and skips subagent questions ($1)"
)
if command -v jq >/dev/null; then check_upgrade jq; fi
check_upgrade python
