#!/bin/bash

# lock_mkdir must have exactly one winner, also with a mkdir that reports
# success to a caller that lost the race (uutils coreutils up to 0.9.0).

set -euo pipefail

ROOT_DIR="$(builtin cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1" >&2; exit 1; }

unset TMUX TMUX_PANE
export HOME="$test_dir/home"
mkdir -p "$HOME" "$test_dir/racy" "$test_dir/silent" "$test_dir/say"
REAL_MKDIR="$(command -v mkdir)"
export REAL_MKDIR

# The stubs build on the system mkdir, which can be a racy one itself, so they
# take only the directory it says it created as success.

# Checks first, creates later, and calls an existing directory a success.
cat > "$test_dir/racy/mkdir" <<'STUB'
#!/bin/bash
verbose=0
case "${1:-}" in
    --version) echo "mkdir (uutils coreutils) 0.8.0"; exit 0 ;;
    -p) exec "$REAL_MKDIR" "$@" ;;
    -v) verbose=1; shift ;;
esac
[[ ! -e "$1" ]] || exit 1
sleep 0.3
if [[ -n "$("$REAL_MKDIR" -v "$1" 2>/dev/null)" ]]; then
    [[ "$verbose" == 0 ]] || echo "mkdir: created directory '$1'"
fi
[[ -d "$1" ]]
STUB
# Accepts -v but prints nothing.
cat > "$test_dir/silent/mkdir" <<'STUB'
#!/bin/bash
[[ "${1:-}" != "--version" ]] || exit 1
[[ "${1:-}" != "-v" ]] || shift
[[ -n "$("$REAL_MKDIR" -v "$1" 2>/dev/null)" ]]
STUB
cat > "$test_dir/say/say" <<'STUB'
#!/bin/bash
shift 2
echo "start $*" >> "$SAY_LOG"
sleep 0.5
echo "end $*" >> "$SAY_LOG"
STUB
chmod +x "$test_dir"/*/mkdir "$test_dir/say/say"

# shellcheck source=lib/code-notify/utils/lock.sh
source "$ROOT_DIR/lib/code-notify/utils/lock.sh"

for kind in system racy silent; do
    (
        [[ "$kind" == system ]] || PATH="$test_dir/$kind:$PATH"
        lock="$test_dir/lock-$kind"
        for i in 1 2 3 4 5 6; do
            ( if lock_mkdir "$lock"; then : > "$test_dir/won-$kind-$i"; fi ) &
        done
        wait
        winners="$(find "$test_dir" -maxdepth 1 -name "won-$kind-*" | wc -l | tr -d ' ')"
        [[ "$winners" == 1 ]] || fail "$kind mkdir: $winners winners"
        if lock_mkdir "$lock"; then fail "$kind mkdir: took a held lock"; fi
        rmdir "$lock"
        lock_mkdir "$lock" || fail "$kind mkdir: could not take a released lock"
        if lock_mkdir "$test_dir/missing/lock"; then fail "$kind mkdir: no parent directory"; fi
    ) || exit 1
done
pass "a lock directory has exactly one winner"

export SAY_LOG="$test_dir/say.log"
(
    PATH="$test_dir/racy:$test_dir/say:$PATH"
    source "$ROOT_DIR/lib/code-notify/utils/tts.sh"
    enable_speech_queue
    speak_notification "message one" "TestVoice" &
    speak_notification "message two" "TestVoice" &
    wait
)
[[ "$(cut -d' ' -f1 "$SAY_LOG" | tr '\n' ' ')" == "start end start end " ]] ||
    fail "queued voices overlapped: $(tr '\n' ';' < "$SAY_LOG")"
pass "the speech queue stays serialized with a racy mkdir"
