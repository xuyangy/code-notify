#!/bin/bash

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NOTIFIER="$SCRIPT_DIR/../lib/code-notify/core/notifier.sh"

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; exit 1; }

wait_for_lines() {
    local file="$1"
    local expected_lines="$2"

    for _ in $(seq 1 40); do
        if [[ -f "$file" ]] && [[ $(wc -l < "$file") -ge "$expected_lines" ]]; then
            return 0
        fi
        sleep 0.05
    done

    return 1
}

run_codex_notifier() {
    local fake_path="$1"
    local payload="$2"

    PATH="$fake_path" \
    CODE_NOTIFY_STOP_RATE_LIMIT_SECONDS=0 \
    CODE_NOTIFY_NOTIFICATION_RATE_LIMIT_SECONDS=180 \
    bash "$NOTIFIER" codex "$payload"
}

write_codex_thread_metadata() {
    local thread_id="$1"
    local originator="$2"
    local source="${3:-vscode}"

    python3 - "$HOME/.codex/state_5.sqlite" "$HOME/.codex/sessions" "$thread_id" "$originator" "$source" <<'PY'
import json
import pathlib
import sqlite3
import sys

db_path = pathlib.Path(sys.argv[1])
sessions_dir = pathlib.Path(sys.argv[2])
thread_id = sys.argv[3]
originator = sys.argv[4]
source = sys.argv[5]

rollout_path = sessions_dir / f"{thread_id}.jsonl"
rollout_path.parent.mkdir(parents=True, exist_ok=True)
rollout_path.write_text(
    json.dumps(
        {
            "type": "session_meta",
            "payload": {
                "id": thread_id,
                "originator": originator,
                "source": source,
            },
        }
    )
    + "\n",
    encoding="utf-8",
)

with sqlite3.connect(db_path) as conn:
    cur = conn.cursor()
    cur.execute(
        """
        create table if not exists threads (
            id text primary key,
            source text,
            rollout_path text
        )
        """
    )
    cur.execute(
        "insert or replace into threads (id, source, rollout_path) values (?, ?, ?)",
        (thread_id, source, str(rollout_path)),
    )
    conn.commit()
PY
}

test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT

export HOME="$test_dir/home"
fake_bin="$test_dir/bin"
log_dir="$test_dir/log"
sound_file="$test_dir/custom.aiff"
mkdir -p "$HOME/.claude/notifications" "$HOME/.claude/logs" "$HOME/.codex" "$fake_bin" "$log_dir"

touch "$sound_file"
: > "$HOME/.claude/notifications/sound-enabled"
printf '%s\n' "$sound_file" > "$HOME/.claude/notifications/sound-custom"

case "$(uname -s)" in
    Darwin)
        notification_log="$log_dir/terminal-notifier.log"
        sound_log="$log_dir/afplay.log"
        cat > "$fake_bin/terminal-notifier" <<EOF
#!/bin/bash
if [[ "\${1:-}" == "-help" ]]; then exit 0; fi
printf '%s\n' "\$*" >> "$notification_log"
EOF
        cat > "$fake_bin/afplay" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$sound_log"
EOF
        ;;
    Linux)
        notification_log="$log_dir/notify-send.log"
        sound_log="$log_dir/paplay.log"
        cat > "$fake_bin/notify-send" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$notification_log"
EOF
        cat > "$fake_bin/paplay" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$sound_log"
EOF
        ;;
    *)
        echo "SKIP: unsupported OS for Codex notify test"
        exit 0
        ;;
esac

chmod +x "$fake_bin"/*

fake_path="$fake_bin:/usr/bin:/bin:/usr/sbin:/sbin"

run_codex_notifier "$fake_path" '{"type":"agent-turn-complete","cwd":"/tmp/demo","client":"codex-exec","input-messages":["Run tests"],"last-assistant-message":"All tests passed"}'
run_codex_notifier "$fake_path" '{"type":"request_permissions","cwd":"/tmp/demo","tool":"exec_command"}'
run_codex_notifier "$fake_path" '{"type":"approval_requested","cwd":"/tmp/demo","tool":"exec_command"}'
run_codex_notifier "$fake_path" '{"type":"approval_requested","cwd":"/tmp/demo","tool":"exec_command"}'
run_codex_notifier "$fake_path" '{"type":"agent-turn-complete","cwd":"/tmp/demo","client":"codex-app","last-assistant-message":"Desktop event"}'

write_codex_thread_metadata "desktop-thread" "Codex Desktop"
run_codex_notifier "$fake_path" '{"type":"agent-turn-complete","thread-id":"desktop-thread","cwd":"/tmp/demo","client":"codex-exec","last-assistant-message":"Desktop-backed event"}'

write_codex_thread_metadata "cli-thread" "Codex CLI" "shell"
run_codex_notifier "$fake_path" '{"type":"agent-turn-complete","thread-id":"cli-thread","cwd":"/tmp/demo","client":"codex-exec","last-assistant-message":"CLI event still notifies"}'

wait_for_lines "$notification_log" 5 || fail "expected five Codex notification deliveries"
wait_for_lines "$sound_log" 5 || fail "expected five Codex sound playbacks"
wait_for_lines "$HOME/.claude/logs/notifications.log" 5 || fail "expected five Codex notification log entries"

grep -q "Task Complete - demo" "$notification_log" || fail "Codex completion payload did not map to a stop notification"
grep -q "Input Required - demo" "$notification_log" || fail "Codex permission-like payload did not map to an input-required notification"
[[ $(wc -l < "$notification_log") -eq 5 ]] || fail "desktop-origin Codex events were not suppressed correctly"
[[ $(wc -l < "$sound_log") -eq 5 ]] || fail "desktop-origin Codex sound playback was not suppressed correctly"
[[ $(wc -l < "$HOME/.claude/logs/notifications.log") -eq 5 ]] || fail "desktop-origin Codex log entries were not suppressed correctly"

pass "Codex notifies for CLI sessions and repeated approval events while suppressing desktop-origin duplicates"

# Exercise the same dedicated handlers that Codex invokes, with both JSON
# backends. The wildcard resume hooks must never parse a tool response.
export CODEX_HOME="$HOME/.codex" CODE_NOTIFY_TAIL_SYNC=1
export CLAUDE_HOME="$HOME/.claude" CLAUDE_SETTINGS_HOME="$HOME/.claude"
unset TMUX TMUX_PANE CLAUDE_HOOK_TYPE

rollout="$test_dir/session with spaces.jsonl"
permission_event() {
    printf '{"hook_event_name":"PermissionRequest","session_id":"demo","turn_id":"%s","transcript_path":"%s","tool_name":"%s","tool_input":{"command":"pwd"}}' \
        "$1" "$rollout" "$2" | PATH="$fake_bin:$PATH" bash "$NOTIFIER" notification codex
}
check_auto_review_filter() (
    unset CODE_NOTIFY_CODEX_SUPPRESS_AUTO_REVIEW
    export PATH="$fake_bin:$PATH"
    printf '#!/bin/sh\nexit 0\n' > "$fake_bin/codex"
    chmod +x "$fake_bin/codex"
    local cli="$SCRIPT_DIR/../bin/code-notify"
    local auto='{"type":"turn_context","payload":{"turn_id":"current","approvals_reviewer":"auto_review","approval_policy":"on-request"}}'
    local granular='{"granular":{"sandbox_approval":true,"rules":true,"skill_approval":false,"request_permissions":true,"mcp_elicitations":true}}'
    local policy before
    expect_permission() {
        before=$(wc -l < "$notification_log")
        permission_event "$2" "$3"
        [[ $(wc -l < "$notification_log") -eq $((before + $1)) ]] || fail "expected $1 alert(s) for $2 $3 with $(/bin/cat "$rollout")"
    }
    printf '%s\n' "$auto" > "$rollout"
    expect_permission 1 current Bash
    bash "$cli" alerts | grep -q 'Auto-review filter: off' || fail "default filter state"
    export CODE_NOTIFY_CODEX_SUPPRESS_AUTO_REVIEW=true
    bash "$cli" alerts | grep -q 'Auto-review filter: on' || fail "opt-in filter state"
    bash "$cli" status | grep -q 'Auto-review filter: on' || fail "status filter state"
    expect_permission 0 current Bash
    expect_permission 0 current apply_patch
    expect_permission 1 current mcp__app__access
    expect_permission 1 other Bash
    printf '%s\n' '{"type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"approvals_reviewer":"auto_review","approval_policy":"untrusted"}}}' >> "$rollout"
    expect_permission 1 current Bash
    printf '%s\n' "$auto" '{"type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"approvals_reviewer":"user","approval_policy":"on-request"}}}' > "$rollout"
    expect_permission 1 current Bash
    printf '%s\n' "${auto/auto_review/user}" > "$rollout"
    expect_permission 1 current Bash
    printf '%s\n' '{"type":"turn_context","payload":{"turn_id":"current","approvals_reviewer":"auto_review"}}' > "$rollout"
    expect_permission 1 current Bash
    for policy in '"untrusted"' '"never"' '"unknown"' '"granular"' '{"granular":{}}' 'null'; do
        printf '%s\n' "${auto/\"on-request\"/$policy}" > "$rollout"
        expect_permission 1 current Bash
    done
    printf '%s\n' "${auto/\"on-request\"/$granular}" > "$rollout"
    expect_permission 0 current Bash
    printf '%s\n' 'broken' > "$rollout"
    expect_permission 1 current Bash
    pass "Auto-review filtering requires opt-in, a matching turn and an eligible policy"
)
check_auto_review_filter

blocking='{"hook_event_name":"PreToolUse","tool_name":"request_user_input","cwd":"/tmp/demo","tool_input":{"questions":[{"header":"Color","id":"color","question":"Which color?"}]}}'
background='{"hook_event_name":"PostToolUse","tool_name":"request_user_input_async","cwd":"/tmp/demo","tool_input":{"questions":[{"title":"Which café?"}]},"tool_response":"{\"accepted\":true}"}'

codex_question() {
    printf '%s' "$1" | PATH="$fake_bin:$PATH" bash "$NOTIFIER" Question codex
}

check_codex_hooks() (
    source "$SCRIPT_DIR/../lib/code-notify/core/config.sh"
    if [[ "$1" == python ]]; then
        has_jq() { return 1; }
        command() {
            if [[ "$1" == "-v" && "${2:-}" == jq ]]; then return 1; fi
            builtin command "$@"
        }
        export -f command
    fi
    # Codex can request approval twice for the same command in one turn.
    # Only the second request in this pair asks to leave the sandbox.
    local initial escalated start
    initial='{"hook_event_name":"PermissionRequest","turn_id":"t","tool_name":"Bash","tool_input":{"command":"echo private-marker require_escalated idle_prompt"}}'
    escalated='{"hook_event_name":"PermissionRequest","turn_id":"t","tool_name":"Bash","tool_input":{"command":"echo private-marker require_escalated idle_prompt","sandbox_permissions":"require_escalated"}}'
    start=$(wc -l < "$notification_log")
    approval_notice() {
        printf '%s' "$1" | PATH="$fake_bin:$PATH" bash "$NOTIFIER" notification codex demo
    }
    CODE_NOTIFY_BANNER_WORDING=short approval_notice "$initial"
    tail -1 "$notification_log" | grep -q 'Codex wants to run a command' || fail "missing command request"
    if tail -1 "$notification_log" | grep -q 'outside the sandbox'; then fail "command text implied escalation"; fi
    CODE_NOTIFY_BANNER_WORDING=long approval_notice "$escalated"
    tail -1 "$notification_log" | grep -q 'permission to run a command outside the sandbox' || fail "missing escalation"
    approval_notice "${escalated/Bash/mcp__demo__run}"
    tail -1 "$notification_log" | grep -q 'use an MCP tool' || fail "MCP argument implied escalation"
    approval_notice "${initial/Bash/apply_patch}"
    tail -1 "$notification_log" | grep -q 'edit files' || fail "missing edit request"
    approval_notice "${initial/Bash/unknown}"
    CODE_NOTIFY_BANNER_WORDING=short approval_notice '{"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":"require_escalated"}'
    tail -1 "$notification_log" | grep -q 'Codex wants to run a command' || fail "non-object input lost Bash wording"
    if tail -1 "$notification_log" | grep -q 'outside the sandbox'; then fail "invalid input implied escalation"; fi
    approval_notice '{"agent_id":"worker","hook_event_name":"PermissionRequest","tool_name":"apply_patch"}'
    tail -1 "$notification_log" | grep -q 'edit files' || fail "lost subagent approval"
    [[ $(wc -l < "$notification_log") -eq $((start + 7)) ]] || fail "lost approval notification"
    if grep -q private-marker "$notification_log"; then fail "leaked command text"; fi
    pass "Codex distinguishes approval requests without showing arguments ($1)"

    printf '%s\n' '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"/custom/notify.sh Question codex"}]}]}}' > "$CODEX_HOOKS_FILE"
    set_notify_types 'permission_prompt'
    enable_codex_hooks
    enable_codex_hooks
    is_codex_enabled || fail "question hooks broke Codex status"
    python3 - "$CODEX_HOOKS_FILE" <<'PY'
import json, re, sys
with open(sys.argv[1]) as f:
    hooks = json.load(f)["hooks"]
for event, name in (("PreToolUse", "request_user_input"), ("PostToolUse", "request_user_input_async")):
    matchers = [entry["matcher"] for entry in hooks[event] for h in entry["hooks"]
                if h["command"].endswith(" Question codex") and not h["command"].startswith("/custom/")]
    assert len(matchers) == 1, matchers
    pattern = re.compile(matchers[0])
    assert pattern.search(name) and pattern.search("functions." + name)
    for other in ("Bash", "mcp__tool__" + name, name + "_extra", "request_user_input", "request_user_input_async"):
        if other != name:
            assert not pattern.search(other), (event, other)
assert any(h["command"].endswith(" notification codex")
           for e in hooks["PermissionRequest"] for h in e["hooks"])
PY
    before=$(/bin/cat "$CODEX_HOOKS_FILE")
    count=$(wc -l < "$notification_log")
    codex_question "$blocking"
    codex_question "$background"
    [[ $(wc -l < "$notification_log") -eq $count ]] || fail "disabled question alerted"
    bash "$SCRIPT_DIR/../bin/code-notify" alerts add ask_user >/dev/null
    codex_question "$blocking"
    tail -n 1 "$notification_log" | grep -q 'Which color?' || fail "blocking question missing"
    codex_question "$background"
    tail -n 1 "$notification_log" | grep -q 'Which café?' || fail "async question missing"
    if [[ "$(uname -s)" == Darwin ]]; then
        tail -n 1 "$notification_log" | grep -q -- '-group code-notify-codex-demo-question-' ||
            fail "completion can replace an unanswered async question"
    fi
    codex_question '{"hook_event_name":"PostToolUse","tool_name":"functions.request_user_input_async","tool_input":{"questions":[{"title":"Object response?"}]},"tool_response":{"accepted":true}}'
    tail -n 1 "$notification_log" | grep -q 'Object response?' || fail "object response missing"
    local unreadable="${blocking/\"question\":/\"renamed\":}"
    codex_question "$unreadable"
    tail -n 1 "$notification_log" | grep -q 'Codex needs your input' || fail "unreadable blocking question missing"
    count=$((count + 4))
    codex_question "${unreadable/\{/{\"agent_id\":\"worker\",}"
    codex_question "${blocking/\{/{\"agent_id\":\"worker\",}"
    codex_question "${blocking/PreToolUse/PostToolUse}"
    codex_question "${background/PostToolUse/PreToolUse}"
    codex_question "${background/true/false}"
    codex_question "${background/true/1}"
    codex_question "${background/true/broken}"
    codex_question "${background/request_user_input_async/Bash}"
    codex_question "${background/title/invalid}"
    codex_question 'invalid'
    printf '%s' "$background" | bash "$NOTIFIER" PostToolUse codex
    : > "$HOME/.claude/notifications/disabled"
    codex_question "$background"
    rm "$HOME/.claude/notifications/disabled"
    printf '%s' "$(( $(date +%s) + 60 ))" > "$HOME/.claude/notifications/snooze-until"
    codex_question "$blocking"
    : > "$HOME/.claude/notifications/snooze-until"
    bash "$SCRIPT_DIR/../bin/code-notify" alerts remove ask_user >/dev/null
    codex_question "$background"
    [[ "$(/bin/cat "$CODEX_HOOKS_FILE")" == "$before" ]] || fail "live toggles rewrote hooks"
    [[ $(wc -l < "$notification_log") -eq $count ]] || fail "unexpected question notification"
    set_notify_types 'permission_prompt|ask_user'
    disable_codex_hooks
    grep -q '/custom/notify.sh Question codex' "$CODEX_HOOKS_FILE" || fail "lost unrelated hook"
    [[ $(grep -c ' Question codex' "$CODEX_HOOKS_FILE") -eq 1 ]] || fail "managed question hooks left behind"
    codex_question "$blocking"
    [[ $(wc -l < "$notification_log") -eq $count ]] || fail "stale question bypassed cn off codex"
    pass "Codex question matching, live toggles, acceptance, and cleanup ($1)"
)

if command -v jq >/dev/null 2>&1; then check_codex_hooks jq; fi
check_codex_hooks python

if command -v tmux >/dev/null 2>&1; then
    (
        source "$SCRIPT_DIR/../lib/code-notify/core/config.sh"
        enable_codex_hooks
        socket="$test_dir/tmux"
        tmux -f /dev/null -S "$socket" new-session -d -s questions 'sleep 60'
        trap 'tmux -S "$socket" kill-server 2>/dev/null || true' EXIT
        TMUX="$(tmux -S "$socket" display-message -p '#{socket_path},#{pid},0')"
        TMUX_PANE=$(tmux -S "$socket" display-message -p '#{pane_id}')
        export TMUX TMUX_PANE CODE_NOTIFY_TMUX_AGENT_EXIT_POLL_SECONDS=0
        export CODE_NOTIFY_TMUX_BADGE_VISIBLE=true
        running_state() {
            tmux display-message -p -t "$TMUX_PANE" '#{@code_notify_running}|#{@code_notify_resume_pending}'
        }
        bash "$NOTIFIER" UserPromptSubmit codex
        running=$(running_state)
        [[ "$running" =~ ^[0-9]+\|$ ]] || fail "missing initial running indicator: $running"
        export CODE_NOTIFY_CODEX_SUPPRESS_AUTO_REVIEW=true
        printf '%s\n' '{"type":"turn_context","payload":{"turn_id":"current","approvals_reviewer":"auto_review","approval_policy":"on-request"}}' > "$rollout"
        permission_event current Bash
        [[ $(running_state) == "$running" ]] || fail "automatic review paused the running indicator"
        codex_question "$background"
        [[ $(running_state) == "$running" ]] || fail "async question interrupted the running indicator"
        codex_question "$blocking"
        [[ $(running_state) =~ ^\|[0-9]+$ ]] || fail "blocking question did not pause: $(running_state)"
        printf '%s' "${blocking/PreToolUse/PostToolUse}" | bash "$NOTIFIER" PostToolUse codex
        [[ $(running_state) =~ ^[0-9]+\|$ ]] || fail "answer did not resume: $(running_state)"
        pass "Codex keeps running for async questions and pauses until a blocking answer"

        turn_event() {
            printf '{"hook_event_name":"%s","session_id":"%s","turn_id":"%s"}' "$1" "${3:-session}" "$2" |
                bash "$NOTIFIER" "$1" codex
        }
        child_prompt() {
            printf '%s' '{"hook_event_name":"UserPromptSubmit","agent_id":"worker","turn_id":"child","session_id":"other"}' |
                bash "$NOTIFIER" UserPromptSubmit codex
        }
        parent_state() {
            tmux display-message -p -t "$TMUX_PANE" '#{@code_notify_codex_turn}|#{@code_notify_run_gen}|#{@code_notify_resume_pending}|#{@code_notify_badged_name}|#{window_name}'
        }
        notices=$(wc -l < "$notification_log")
        turn_event UserPromptSubmit first
        parent=$(parent_state)
        child_prompt
        [[ $(parent_state) == "$parent" ]] || fail "subagent changed running turn"
        turn_event UserPromptSubmit second
        turn_event Interrupt first
        turn_event Interrupt second other-session
        printf '{}' | bash "$NOTIFIER" Interrupt codex
        [[ $(running_state) =~ ^[0-9]+\|$ ]] || fail "late interrupt cleared the next turn"
        turn_event Interrupt second
        [[ $(running_state) == '|' ]] || fail "interrupt left the indicator up"
        [[ $(tmux display-message -p '#{@code_notify_settle_pane}|#{@code_notify_idle_watch}|#{@code_notify_queued_prompt}') == '||' ]] ||
            fail "interrupt left a completion or idle watch"
        [[ $(wc -l < "$notification_log") -eq $notices ]] || fail "interrupt sent a notification"

        # Exercise the Python fallback with a paused question.
        command() {
            if [[ "$1" == -v && "${2:-}" == jq ]]; then return 1; fi
            builtin command "$@"
        }
        export -f command
        turn_event UserPromptSubmit third
        codex_question "$blocking"
        [[ $(running_state) =~ ^\|[0-9]+$ ]] || fail "question did not pause"
        parent=$(parent_state)
        [[ -n $(tmux display-message -p '#{@code_notify_badged_name}') ]] || fail "missing question badge"
        CODE_NOTIFY_TMUX_RUNNING=false child_prompt
        [[ $(parent_state) == "$parent" ]] || fail "subagent cleared badge with running disabled"
        child_prompt
        [[ $(parent_state) == "$parent" ]] || fail "subagent cleared paused question"
        turn_event Interrupt second
        [[ $(running_state) =~ ^\|[0-9]+$ ]] || fail "late interrupt cleared an active question"
        turn_event Interrupt third
        printf '%s' "${blocking/PreToolUse/PostToolUse}" | bash "$NOTIFIER" PostToolUse codex
        [[ $(running_state) == '|' ]] || fail "interrupted question resumed"
        [[ -z $(tmux display-message -p '#{@code_notify_badged_name}') ]] || fail "stale question badge"
        printf '%s' '{"hook_event_name":"UserPromptSubmit","agent_id":42}' | bash "$NOTIFIER" UserPromptSubmit codex
        [[ $(running_state) =~ ^[0-9]+\|$ ]] || fail "malformed agent ID skipped pane fallback"
        [[ -z $(tmux display-message -p '#{@code_notify_codex_turn}') ]] || fail "malformed IDs claimed ownership"
        pass "Codex subagent prompts preserve parent turns and waiting badges"
        pass "Codex interrupts silently retire only the matching turn or question"
    )
fi
