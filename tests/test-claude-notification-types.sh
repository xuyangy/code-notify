#!/bin/bash

# Claude Notification types that extend an existing preference:
# elicitation_dialog also covers elicitation_url_dialog, and auth_success also
# covers auth_storage_failure. Checks the installed matcher (jq and python3
# paths, global and project settings) and the delivered alerts. The mandatory
# agent_needs_input type has its delivery tests in test-claude-agent-input.sh.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
NOTIFIER="$ROOT_DIR/lib/code-notify/core/notifier.sh"
test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1" >&2; exit 1; }

command -v python3 >/dev/null 2>&1 || { echo "SKIP: python3 unavailable"; exit 0; }

# Synthetic events must never reach the caller's own tmux pane.
unset TMUX TMUX_PANE
export HOME="$test_dir/home"
export CLAUDE_HOME="$HOME/.claude"
export CLAUDE_SETTINGS_HOME="$CLAUDE_HOME"
mkdir -p "$CLAUDE_HOME/notifications" "$CLAUDE_HOME/logs"

# ---------------------------------------------------------------------------
# Installed matcher
# ---------------------------------------------------------------------------
(
    source "$ROOT_DIR/lib/code-notify/core/config.sh"

    notify_script="$test_dir/code-notify/notifier.sh"
    get_notify_script() { printf '%s\n' "$notify_script"; }

    # Prints the matchers of every Notification entry that runs the given
    # command, one per line, with <empty> for a catch-all entry, and fails
    # when an unrelated hook went missing.
    notification_matchers() {
        python3 - "$1" "$2" <<'PYTHON'
import json
import sys

path, command = sys.argv[1:3]
with open(path, encoding="utf-8") as fh:
    hooks = json.load(fh).get("hooks", {})
for entry in hooks.get("Notification", []):
    if any(h.get("command") == command for h in entry.get("hooks", [])):
        print(entry.get("matcher", "") or "<empty>")
users = [h for entry in hooks.get("Notification", []) for h in entry.get("hooks", [])
         if h.get("command") == "user-own-hook"]
if len(users) != 1:
    raise SystemExit("unrelated Notification hook was not preserved")
PYTHON
    }

    previous="idle_prompt|auth_success|auth_storage_failure|elicitation_dialog|elicitation_url_dialog"
    mandatory="agent_needs_input|quota_auto_resume_stale|quota_auto_resume_disabled"
    full="$previous|$mandatory"

    # Rewrites the managed entry's matcher, leaving the rest of the install.
    set_managed_matcher() {
        python3 - "$1" "$2" "$3" <<'PYTHON'
import json
import sys

path, command, matcher = sys.argv[1:4]
with open(path, encoding="utf-8") as fh:
    settings = json.load(fh)
changed = 0
for entry in settings["hooks"]["Notification"]:
    if any(h.get("command") == command for h in entry.get("hooks", [])):
        entry["matcher"] = matcher
        changed += 1
if changed != 1:
    raise SystemExit("expected one managed Notification entry")
with open(path, "w", encoding="utf-8") as fh:
    json.dump(settings, fh)
PYTHON
    }

    expect_matchers() {
        local label="$1" file="$2" command="$3" expected="$4" got
        got="$(notification_matchers "$file" "$command")" || fail "$label: settings check failed"
        [[ "$got" == "$expected" ]] || fail "$label: expected matchers '$expected', got '$got'"
    }

    check_global() {
        local label="$1" command old
        command="$notify_script notification claude"

        # A current install whose only difference is an older matcher, next to
        # a user's own hook.
        printf '%s\n' '{"hooks":{"Notification":[{"matcher":"idle_prompt","hooks":[{"type":"command","command":"user-own-hook"}]}]}}' \
            > "$GLOBAL_SETTINGS_FILE"
        set_notify_types "idle_prompt|auth_success|elicitation_dialog"
        enable_hooks_in_settings
        has_current_global_claude_hooks "$GLOBAL_SETTINGS_FILE" ||
            fail "$label: a fresh install should read as current"
        ! claude_global_hooks_are_outdated || fail "$label: a fresh install should not need a refresh"
        for old in "$previous|agent_needs_input" "$previous" "idle_prompt|auth_success|elicitation_dialog"; do
            set_managed_matcher "$GLOBAL_SETTINGS_FILE" "$command" "$old"
            ! has_current_global_claude_hooks "$GLOBAL_SETTINGS_FILE" ||
                fail "$label: the old matcher should read as out of date: $old"
            claude_global_hooks_are_outdated || fail "$label: the old matcher should need a refresh: $old"
        done

        enable_hooks_in_settings
        expect_matchers "$label: upgrade" "$GLOBAL_SETTINGS_FILE" "$command" "$full"
        has_current_global_claude_hooks "$GLOBAL_SETTINGS_FILE" ||
            fail "$label: the upgraded install should read as current"

        enable_hooks_in_settings
        expect_matchers "$label: repeat enable" "$GLOBAL_SETTINGS_FILE" "$command" "$full"

        set_notify_types "idle_prompt|elicitation_dialog"
        enable_hooks_in_settings
        expect_matchers "$label: auth_success removed" "$GLOBAL_SETTINGS_FILE" "$command" \
            "idle_prompt|elicitation_dialog|elicitation_url_dialog|$mandatory"

        set_notify_types "idle_prompt|auth_success"
        enable_hooks_in_settings
        expect_matchers "$label: elicitation_dialog removed" "$GLOBAL_SETTINGS_FILE" "$command" \
            "idle_prompt|auth_success|auth_storage_failure|$mandatory"

        set_notify_types "permission_prompt"
        enable_hooks_in_settings
        expect_matchers "$label: no Notification preference" "$GLOBAL_SETTINGS_FILE" "$command" "$mandatory"
        has_current_global_claude_hooks "$GLOBAL_SETTINGS_FILE" ||
            fail "$label: the install without a Notification preference should read as current"
    }

    check_global "jq"
    has_jq() { return 1; }
    check_global "python3"
    unset -f has_jq
    source "$ROOT_DIR/lib/code-notify/core/config.sh"
    get_notify_script() { printf '%s\n' "$notify_script"; }

    project_root="$test_dir/project"
    mkdir -p "$project_root/.claude"
    project_settings="$project_root/.claude/settings.json"
    printf '%s\n' '{"hooks":{"Notification":[{"matcher":"idle_prompt","hooks":[{"type":"command","command":"user-own-hook"}]}]}}' \
        > "$project_settings"
    set_notify_types "idle_prompt|auth_success|elicitation_dialog"
    enable_project_hooks_in_settings "$project_root" "demo"
    project_command="$(get_project_claude_notify_command "demo")"
    expect_matchers "project enable" "$project_settings" "$project_command" "$full"
    has_current_project_claude_hooks "$project_settings" "demo" ||
        fail "the project install should read as current"
    set_managed_matcher "$project_settings" "$project_command" "$previous|agent_needs_input"
    ! has_current_project_claude_hooks "$project_settings" "demo" ||
        fail "the old project matcher should read as out of date"
    disable_project_hooks_in_settings "$project_root" "demo"
    expect_matchers "project disable" "$project_settings" "$project_command" ""
) || exit 1
pass "elicitation_dialog and auth_success each install their second Claude type"

# ---------------------------------------------------------------------------
# Field reader and subtype: jq, python3 and fallback paths agree
# ---------------------------------------------------------------------------
(
    # Load only these two functions, not the notifier's main flow. They go
    # through a file because bash 3.2 cannot source a process substitution.
    awk '/^get_claude_hook_kind_fields\(\) \{/,/^\}/; /^get_claude_notification_subtype\(\) \{/,/^\}/' \
        "$NOTIFIER" > "$test_dir/classifier.sh"
    # shellcheck source=/dev/null
    source "$test_dir/classifier.sh"
    declare -F get_claude_hook_kind_fields >/dev/null || fail "field reader not found"
    declare -F get_claude_notification_subtype >/dev/null || fail "subtype reader not found"
    get_notification_subtype() { printf '%s\n' "shared"; }
    json_extract_string() { fail "the field reader must not call json_extract_string"; }

    nested='{"hook_event_name":"PermissionRequest","tool_name":"mcp__server__submit","tool_input":{"hook_event_name":"Notification","notification_type":"idle_prompt"}}'

    check_reader() {
        local label="$1" json="$2" expected="$3" got
        got="$(get_claude_hook_kind_fields "$json" | tr '\037' '|')"
        [[ "$got" == "$expected" ]] || fail "$label: expected fields '$expected', got '$got' for $json"
    }

    check_subtype() {
        local label="$1" got
        # shellcheck disable=SC2034  # read by get_claude_notification_subtype
        HOOK_DATA="$2"
        got="$(get_claude_notification_subtype)"
        [[ "$got" == "$3" ]] || fail "$label: expected subtype '$3', got '$got' for $2"
    }

    check_all() {
        local label="$1"
        check_reader "$label" '{"hook_event_name":"Notification","notification_type":"auth_storage_failure","message":"x"}' "Notification|auth_storage_failure"
        check_reader "$label" '{"hook_event_name":"PermissionRequest","tool_input":{"command":"echo idle_prompt"}}' "PermissionRequest|"
        check_reader "$label" "$nested" "PermissionRequest|"
        check_reader "$label" '{"hook_event_name":"Notification","notification_type":"bad type!"}' "Notification|"
        check_reader "$label" '{"type":"idle_prompt"}' "|"

        check_subtype "$label" "$nested" "permission_prompt"
        check_subtype "$label" '{"hook_event_name":"Notification","notification_type":"elicitation_url_dialog"}' "elicitation_url_dialog"
        check_subtype "$label" '{"notification_type":"elicitation_url_dialog"}' "elicitation_url_dialog"
        check_subtype "$label" '{"notification_type":"ToolPermission"}' "permission_prompt"
        check_subtype "$label" '{"hook_event_name":"Notification","notification_type":"agent_needs_input"}' "agent_needs_input"
        check_subtype "$label" '{"hook_event_name":"Notification","notification_type":"quota_auto_resume_stale","error":"server_error"}' "quota_auto_resume_stale"
        check_subtype "$label" '{"hook_event_name":"Notification","notification_type":"quota_auto_resume_fired"}' "notification"
        check_subtype "$label" '{"hook_event_name":"PermissionRequest","notification_type":"quota_auto_resume_stale"}' "permission_prompt"
        check_subtype "$label" '{"hook_event_name":"Notification","notification_type":"agent_completed"}' "notification"
        check_subtype "$label" '{"hook_event_name":"Notification","message":"x"}' "shared"
        check_subtype "$label" '{"type":"idle_prompt"}' "shared"
        check_subtype "$label" '{"hook_event_name":"Stop","notification_type":"idle_prompt"}' "shared"
    }

    has_jq() { command -v jq >/dev/null 2>&1; }
    has_python3() { command -v python3 >/dev/null 2>&1; }
    if has_jq; then check_all "jq"; fi
    has_jq() { return 1; }
    check_all "python3"
    has_python3() { return 1; }
    check_all "fallback"
) || exit 1
pass "the Claude field reader and subtype agree on every path"

# ---------------------------------------------------------------------------
# Delivered alerts
# ---------------------------------------------------------------------------
fake_bin="$test_dir/bin"
log_dir="$test_dir/log"
mkdir -p "$fake_bin" "$log_dir"
alert_log="$log_dir/alerts.log"
persist_log="$log_dir/persistent.log"

case "$(uname -s)" in
    Darwin)
        cat > "$fake_bin/terminal-notifier" <<EOF
#!/bin/bash
if [[ "\${1:-}" == "-help" ]]; then exit 0; fi
printf '%s\n' "\$*" >> "$alert_log"
EOF
        cat > "$fake_bin/alerter" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$alert_log"
printf '%s\n' "\$*" >> "$persist_log"
EOF
        cat > "$fake_bin/afplay" <<'EOF'
#!/bin/bash
exit 0
EOF
        ;;
    Linux)
        cat > "$fake_bin/notify-send" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$alert_log"
if [[ "\$*" == *"--urgency=critical"* ]]; then printf '%s\n' "\$*" >> "$persist_log"; fi
EOF
        cat > "$fake_bin/paplay" <<'EOF'
#!/bin/bash
exit 0
EOF
        ;;
    *)
        echo "SKIP: unsupported OS for Claude notification type delivery"
        exit 0
        ;;
esac
chmod +x "$fake_bin"/*
fake_path="$fake_bin:/usr/bin:/bin:/usr/sbin:/sbin"

printf '%s\n' "idle_prompt|auth_success|elicitation_dialog" > "$CLAUDE_HOME/notifications/notify-types"

deliver() {
    printf '%s\n' "$1" |
        PATH="$fake_path" \
        CODE_NOTIFY_NOTIFICATION_RATE_LIMIT_SECONDS=180 \
        CODE_NOTIFY_TAIL_SYNC=1 \
        CODE_NOTIFY_SKIP_USAGE_CHECK=1 \
        bash "$NOTIFIER" notification claude "${2:-test-project}"
}

wait_for_lines() {
    local file="$1" expected="$2"
    for _ in $(seq 1 60); do
        if [[ -f "$file" ]] && [[ $(wc -l < "$file") -ge "$expected" ]]; then
            return 0
        fi
        sleep 0.05
    done
    return 1
}

line() { sed -n "${1}p" "$alert_log"; }

secret="https://login.example.invalid/cb?token=s3cr3t-value"
url_payload="{\"hook_event_name\":\"Notification\",\"notification_type\":\"elicitation_url_dialog\",\"message\":\"Open $secret to continue\",\"url\":\"$secret\",\"title\":\"Sign in at $secret\"}"

# 1-2: a URL request is never throttled, says "link", and shows no URL.
deliver "$url_payload"
deliver "$url_payload"
wait_for_lines "$alert_log" 2 || fail "both URL requests should be delivered"
wait_for_lines "$CLAUDE_HOME/logs/notifications.log" 2 || fail "both URL requests should be logged"
for n in 1 2; do
    [[ "$(line "$n")" == *"link"* ]] || fail "URL request $n should mention a link"
done
if grep -q "s3cr3t\|login.example" "$alert_log" "$CLAUDE_HOME/logs/notifications.log"; then
    fail "the URL or the server message reached an alert or the log"
fi

# 3-4: a sign-in success does not silence the storage failure right after it.
deliver '{"hook_event_name":"Notification","notification_type":"auth_success","message":"Signed in"}'
deliver '{"hook_event_name":"Notification","notification_type":"auth_storage_failure","message":"Signed in"}'
wait_for_lines "$alert_log" 4 || fail "the storage failure after a success should be delivered"
[[ "$(line 3)" == *"Authentication"* ]] || fail "auth_success should be labeled Authentication"
[[ "$(line 4)" == *"Authentication"* && ( "$(line 4)" == *"save"* || "$(line 4)" == *"saved"* ) ]] ||
    fail "auth_storage_failure should say the credentials were not saved"

# 5: exact notification_type wins over misleading text and a conflicting type.
deliver '{"hook_event_name":"Notification","notification_type":"elicitation_url_dialog","type":"permission_prompt","message":"needs your permission","cwd":"/tmp/idle_prompt"}'
wait_for_lines "$alert_log" 5 || fail "the conflicting-type URL request should be delivered"
[[ "$(line 5)" == *"link"* ]] || fail "notification_type should decide over a conflicting type"

# 6: an approval whose tool input names other types stays an approval.
deliver '{"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"echo auth_success elicitation_url_dialog idle_prompt"}}'
wait_for_lines "$alert_log" 6 || fail "the approval should be delivered"
[[ "$(line 6)" == *"Input Required"* ]] || fail "PermissionRequest should stay an approval"
[[ "$(line 6)" != *"Authentication"* && "$(line 6)" != *"link"* ]] ||
    fail "tool input must not change the PermissionRequest subtype"

# 7: the storage failure inherits the auth_success persistence choice. A
# second project keeps the earlier failure's throttle out of the way.
printf '%s\n' "auth_success" > "$CLAUDE_HOME/notifications/persist-types"
deliver '{"hook_event_name":"Notification","notification_type":"auth_storage_failure"}' persist-project
wait_for_lines "$persist_log" 1 || fail "auth_storage_failure should persist like auth_success"

pass "Claude URL requests and credential-save failures are delivered with fixed wording"
