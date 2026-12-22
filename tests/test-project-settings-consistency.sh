#!/bin/bash

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; exit 1; }

test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT

export HOME="$test_dir/home"
mkdir -p "$HOME/.claude" "$test_dir/project/.claude"

cat > "$test_dir/project/.claude/hooks.json" <<'EOF'
{
  "hooks": {
    "stop": {
      "command": "/tmp/legacy-notify.sh"
    }
  }
}
EOF

(
    cd "$test_dir/project"
    source "$SCRIPT_DIR/../lib/code-notify/utils/colors.sh"
    source "$SCRIPT_DIR/../lib/code-notify/utils/detect.sh"
    source "$SCRIPT_DIR/../lib/code-notify/core/config.sh"
    source "$SCRIPT_DIR/../lib/code-notify/commands/project.sh"

    cat > "$test_dir/project/.claude/settings.json" <<EOF
{
  "model": "sonnet",
  "hooks": {
    "Notification": [
      {
        "matcher": "idle_prompt|agent_needs_input|quota_auto_resume_stale|quota_auto_resume_disabled",
        "hooks": [
          {
            "type": "command",
            "command": "$(get_project_claude_notify_command "project")"
          }
        ]
      }
    ],
    "Stop": [
      {
        "matcher": "",
        "hooks": [
          {
            "type": "command",
            "command": "$(get_project_claude_stop_command "project")"
          }
        ]
      }
    ],
    "UserPromptSubmit": [
      {
        "matcher": "",
        "hooks": [
          {
            "type": "command",
            "command": "$(get_project_claude_user_prompt_command "project")"
          }
        ]
      }
    ],
    "PostToolUse": [
      {
        "matcher": "",
        "hooks": [
          {
            "type": "command",
            "command": "$(get_project_claude_post_tool_command "project")"
          }
        ]
      }
    ],
    "PreToolUse": [
      {
        "matcher": "",
        "hooks": [
          {
            "type": "command",
            "command": "$(get_project_claude_resume_after_input_command "project")"
          }
        ]
      }
    ],
    "StopFailure": [
      {
        "matcher": "",
        "hooks": [
          {
            "type": "command",
            "command": "$(get_project_claude_stop_failure_command "project")"
          }
        ]
      }
    ],
    "SubagentStop": [
      {
        "matcher": "",
        "hooks": [
          {
            "type": "command",
            "command": "$(shell_quote "$(get_notify_script)") SubagentStop claude $(shell_quote "project")"
          }
        ]
      }
    ],
    "TeammateIdle": [
      {
        "matcher": "",
        "hooks": [
          {
            "type": "command",
            "command": "$(shell_quote "$(get_notify_script)") TeammateIdle claude $(shell_quote "project")"
          }
        ]
      }
    ]
  }
}
EOF

    status_output="$(show_project_status 2>&1)"
    echo "$status_output" | grep -q ".claude/settings.json" || fail "project status should report settings.json for the current config"
    if echo "$status_output" | grep -q ".claude/hooks.json"; then
        fail "project status should not prefer legacy hooks.json when settings.json is active"
    fi

    # Project-only hooks from an earlier version still run: report them, and let
    # `cnp on` refresh them even next to a legacy hooks.json.
    settings="$test_dir/project/.claude/settings.json"
    sed 's/|quota_auto_resume_stale|quota_auto_resume_disabled//' "$settings" > "$test_dir/old.json"
    cat "$test_dir/old.json" > "$settings"
    status_output="$(show_project_status 2>&1)"
    echo "$status_output" | grep -q "REFRESH NEEDED" || fail "outdated project hooks should ask for a refresh"
    echo "$status_output" | grep -q "cnp on" || fail "outdated project status should name cnp on"
    if echo "$status_output" | grep -q "No notifications configured"; then
        fail "outdated project hooks are not absent"
    fi
    (
        get_notify_script() { printf '%s\n' "$SCRIPT_DIR/../lib/code-notify/core/notifier.sh"; }
        enable_project_hooks_in_settings "$test_dir/project" "project"
        ! claude_project_hooks_are_outdated || fail "enabling should refresh outdated project hooks"
    )
    cat "$test_dir/old.json" > "$settings"
    ! is_enabled_project || fail "legacy hooks.json should not hide outdated project hooks"
    # The home directory shares the global settings file: not a project install.
    (
        builtin cd "$HOME"
        cat "$test_dir/old.json" > "$GLOBAL_SETTINGS_FILE"
        ! claude_project_hooks_are_outdated || fail "global hooks should not read as project hooks"
        rm -f "$GLOBAL_SETTINGS_FILE"
    )

    # A hooks.json alone is not a project install, and `cnp on` works next to it.
    rm -f "$settings"
    legacy_before="$(cat "$test_dir/project/.claude/hooks.json")"
    show_project_status 2>&1 | grep -q "Project notifications: DISABLED" || fail "hooks.json alone should read as disabled"
    (
        # Keep the test notification away from the real desktop.
        printf '#!/bin/bash\nexit 0\n' > "$test_dir/notifier.sh"
        chmod +x "$test_dir/notifier.sh"
        get_notify_script() { printf '%s\n' "$test_dir/notifier.sh"; }
        enable_notifications_project >/dev/null 2>&1
        is_enabled_project || fail "cnp on should install next to hooks.json"
    )
    [[ "$(cat "$test_dir/project/.claude/hooks.json")" == "$legacy_before" ]] || fail "cnp on should leave hooks.json alone"
    cat "$test_dir/old.json" > "$settings"

    disable_output="$(disable_notifications_project 2>&1)" || fail "project disable command failed"
    echo "$disable_output" | grep -q "Project notifications DISABLED" || fail "project disable should report success for settings.json-based configs"

    [[ ! -f "$test_dir/project/.claude/hooks.json" ]] || fail "legacy hooks.json should be removed during project disable"
    grep -q '"model": "sonnet"' "$test_dir/project/.claude/settings.json" || fail "project disable should preserve non-hook settings"
    if grep -q '"hooks"' "$test_dir/project/.claude/settings.json"; then
        fail "project disable should remove hooks from settings.json"
    fi
)

pass "project status and disable stay aligned with settings.json-based project hooks"
