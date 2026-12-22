#!/bin/bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT

export HOME="$test_dir/home"
export CLAUDE_HOME="$HOME/.claude"
export CLAUDE_SETTINGS_HOME="$CLAUDE_HOME"
mkdir -p "$CLAUDE_HOME/notifications"

source "$ROOT_DIR/lib/code-notify/core/config.sh"

# Shaped like an installed notifier: managed-hook detection recognises
# code-notify's notifier.sh (and the legacy .claude/notifications/notify.sh),
# not any script called notify.sh.
notify_script="$test_dir/code-notify/notifier.sh"
get_notify_script() {
    printf '%s\n' "$notify_script"
}

fail() {
    echo "FAIL: $1" >&2
    exit 1
}

assert_settings() {
    python3 - "$GLOBAL_SETTINGS_FILE" "$notify_script" <<'PYTHON'
import json
import sys

settings_file, notify_script = sys.argv[1:3]
with open(settings_file, "r") as fh:
    settings = json.load(fh)

hooks = settings.get("hooks", {})

def has_command(event, matcher, command):
    for entry in hooks.get(event, []):
        if entry.get("matcher", "") != matcher:
            continue
        for hook in entry.get("hooks", []):
            if hook.get("type") == "command" and hook.get("command") == command:
                return True
    return False

expected = {
    "Notification": ("idle_prompt|agent_needs_input|quota_auto_resume_stale|quota_auto_resume_disabled", f"{notify_script} notification claude"),
    "Stop": ("", f"{notify_script} stop claude"),
    "SubagentStop": ("", f"{notify_script} SubagentStop claude"),
    "TeammateIdle": ("", f"{notify_script} TeammateIdle claude"),
    "TaskCompleted": ("", f"{notify_script} TaskCompleted claude"),
}

for event, (matcher, command) in expected.items():
    if not has_command(event, matcher, command):
        raise SystemExit(f"missing {event} command: {command}")

unexpected = {"SubagentStart", "TaskCreated"}
for event in unexpected:
    if event in hooks:
        raise SystemExit(f"unexpected hook installed: {event}")
PYTHON
}

set_notify_types "idle_prompt|subagent_stop|teammate-idle|TaskCompleted"
[[ "$(get_notify_types)" == "idle_prompt|SubagentStop|TeammateIdle|TaskCompleted" ]] ||
    fail "alert types were not normalized"

enable_hooks_in_settings
assert_settings
has_current_global_claude_hooks "$GLOBAL_SETTINGS_FILE" ||
    fail "current hook detection should include Claude event hooks"

# Permission alerts must use the lifecycle event that fires before Claude's UI
# renders the dialog. Notification(permission_prompt) is delayed while the
# Ctrl+O verbose transcript is open.
add_notify_type "permission_prompt"
enable_hooks_in_settings

python3 - "$GLOBAL_SETTINGS_FILE" "$notify_script" <<'PYTHON'
import json
import sys

settings_file, notify_script = sys.argv[1:3]
with open(settings_file, "r") as fh:
    hooks = json.load(fh).get("hooks", {})

notify_command = f"{notify_script} notification claude"

permission_hooks = [
    hook
    for entry in hooks.get("PermissionRequest", [])
    if entry.get("matcher", "") == ""
    for hook in entry.get("hooks", [])
    if hook.get("type") == "command" and hook.get("command") == notify_command
]
if len(permission_hooks) != 1:
    raise SystemExit("permission_prompt should install one PermissionRequest hook")

for entry in hooks.get("Notification", []):
    if entry.get("matcher", "") == "permission_prompt":
        raise SystemExit("permission_prompt must not remain on the delayed Notification event")
    if "permission_prompt" in entry.get("matcher", "").split("|"):
        raise SystemExit("combined Notification matcher still contains permission_prompt")
PYTHON

has_current_global_claude_hooks "$GLOBAL_SETTINGS_FILE" ||
    fail "current hook detection should require Claude PermissionRequest"

remove_notify_type "permission_prompt"
enable_hooks_in_settings
python3 - "$GLOBAL_SETTINGS_FILE" "$notify_script" <<'PYTHON'
import json
import sys

settings_file, notify_script = sys.argv[1:3]
with open(settings_file, "r") as fh:
    hooks = json.load(fh).get("hooks", {})

managed = f"{notify_script} notification claude"
if any(
    hook.get("command") == managed
    for entry in hooks.get("PermissionRequest", [])
    for hook in entry.get("hooks", [])
):
    raise SystemExit("disabled permission_prompt left its PermissionRequest hook installed")
PYTHON

remove_notify_type "idle_prompt"
[[ "$(get_notify_matcher)" == "agent_needs_input|quota_auto_resume_stale|quota_auto_resume_disabled" ]] || fail "notification matcher should keep only the mandatory types after removing the last Notification subtype"
enable_hooks_in_settings

python3 - "$GLOBAL_SETTINGS_FILE" "$notify_script" <<'PYTHON'
import json
import sys

settings_file, notify_script = sys.argv[1:3]
with open(settings_file, "r") as fh:
    hooks = json.load(fh).get("hooks", {})

if [entry.get("matcher") for entry in hooks.get("Notification", [])] != ["agent_needs_input|quota_auto_resume_stale|quota_auto_resume_disabled"]:
    raise SystemExit("event-only alert config should install only the mandatory types")

for event in ("SubagentStop", "TeammateIdle", "TaskCompleted"):
    command = f"{notify_script} {event} claude"
    if not any(
        hook.get("command") == command
        for entry in hooks.get(event, [])
        for hook in entry.get("hooks", [])
    ):
        raise SystemExit(f"missing event command: {command}")
PYTHON

remove_notify_type "SubagentStop"
remove_notify_type "TeammateIdle"
remove_notify_type "TaskCompleted"
enable_hooks_in_settings
python3 - "$GLOBAL_SETTINGS_FILE" "$notify_script" <<'PYTHON'
import json, sys
settings_file, notify_script = sys.argv[1:3]
hooks = json.load(open(settings_file)).get("hooks", {})
for event in ("SubagentStop", "TeammateIdle"):
    command = f"{notify_script} {event} claude"
    if not any(h.get("command") == command for e in hooks.get(event, []) for h in e.get("hooks", [])):
        raise SystemExit(f"retirement hook must remain installed: {event}")
if "TaskCompleted" in hooks:
    raise SystemExit("disabled notification-only event hook remained installed")
PYTHON

disable_hooks_in_settings
[[ ! -f "$GLOBAL_SETTINGS_FILE" ]] || fail "managed event hooks should be removed on disable"

# A settings file written before the retirement hooks became mandatory fails
# the strict current-install predicate, but its managed hooks still fire.
# Teardown must detect and remove them instead of reporting "already
# disabled" (is_tool_disable_needed gates disable_single_tool in cn off).
enable_hooks_in_settings
python3 - "$GLOBAL_SETTINGS_FILE" <<'PYTHON'
import json
import sys

settings_file = sys.argv[1]
with open(settings_file, "r") as fh:
    settings = json.load(fh)

for event in ("SubagentStop", "TeammateIdle"):
    settings.get("hooks", {}).pop(event, None)

with open(settings_file, "w") as fh:
    json.dump(settings, fh)
PYTHON

if has_current_global_claude_hooks "$GLOBAL_SETTINGS_FILE"; then
    fail "pre-upgrade settings should fail the strict current-install predicate"
fi
is_tool_disable_needed "claude" ||
    fail "teardown must still be needed for a pre-upgrade install"
disable_tool "claude" || fail "disable_tool failed on a pre-upgrade install"
[[ ! -f "$GLOBAL_SETTINGS_FILE" ]] ||
    fail "pre-upgrade managed hooks should be removed on disable"
if is_tool_disable_needed "claude"; then
    fail "nothing should remain to disable after teardown"
fi

echo "PASS: Claude event alert hooks"
