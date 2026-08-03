#!/usr/bin/env bash
# inbox_write.sh — メールボックスへのメッセージ書き込み（排他ロック付き）
# Usage: bash scripts/inbox_write.sh <target_agent> <content> <type> <from>
#        bash scripts/inbox_write.sh <target_agent> --body-file <path> <type> <from>
#        bash scripts/inbox_write.sh <target_agent> --body-stdin <type> <from> <<'EOF'
#        （本文）
#        EOF
# Example: bash scripts/inbox_write.sh karo "足軽5号、任務完了" report_received ashigaru5
#
# --body-file / --body-stdin は本文を一切シェルに解釈させぬ受け口である
# (cmd_399設計: context/cmd399_body_delivery_design.md)。記号やコード片を
# 含む本文はこちらを使うこと。含まぬ短い本文は従来どおりでよい。

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="$1"

# 本文の受け取り方は3通り: 位置引数(従来)・--body-file・--body-stdin。
# いずれも読み取り自体はpython側で行う(bashの$(cat)は末尾改行を削るため
# 使わない。cmd399設計 §3-2 の落とし穴)。
BODY_MODE="arg"
CONTENT=""
BODY_PATH=""

case "$2" in
    --body-file)
        BODY_MODE="file"
        BODY_PATH="$3"
        TYPE="$4"
        FROM="$5"
        ;;
    --body-stdin)
        BODY_MODE="stdin"
        TYPE="$3"
        FROM="$4"
        ;;
    *)
        CONTENT="$2"
        TYPE="$3"
        FROM="$4"
        ;;
esac

INBOX="$SCRIPT_DIR/queue/inbox/${TARGET}.yaml"
LOCKFILE="${INBOX}.lock"
LOCK_DIR="${LOCKFILE}.d"

# Single EXIT trap, installed once, here, covering every exit path (usage
# errors, validation rejects, retry-loop success/failure). bash traps do not
# stack — a later `trap ... EXIT` replaces this one instead of adding to it,
# so nothing else in this script may call `trap ... EXIT` or `trap - EXIT`
# after this point (cmd_399-C: a prior version set a cleanup trap here AND
# again inside the retry loop, and cleared it at the end of each retry
# attempt, so on the normal success path the cleanup trap never ran — the
# --body-stdin temp file was left behind on every send).
STDIN_TMP_FILE=""

_release_lock() {
    if command -v flock &>/dev/null; then
        exec 200>&-
    fi
    rmdir "$LOCK_DIR" 2>/dev/null || true
}

_cleanup() {
    _release_lock
    [ -n "$STDIN_TMP_FILE" ] && rm -f "$STDIN_TMP_FILE"
    return 0
}
trap _cleanup EXIT

# Validate arguments
if [ -z "$TARGET" ] || [ -z "$TYPE" ] || [ -z "$FROM" ]; then
    echo "Usage: inbox_write.sh <target_agent> <content> <type> <from>" >&2
    echo "       inbox_write.sh <target_agent> --body-file <path> <type> <from>" >&2
    echo "       inbox_write.sh <target_agent> --body-stdin <type> <from> <<'EOF' ... EOF" >&2
    exit 1
fi
if [ "$BODY_MODE" = "arg" ] && [ -z "$CONTENT" ]; then
    echo "Usage: inbox_write.sh <target_agent> <content> <type> <from>" >&2
    exit 1
fi
if [ "$BODY_MODE" = "file" ] && [ -z "$BODY_PATH" ]; then
    echo "[inbox_write] --body-file requires a path argument" >&2
    exit 1
fi

# --body-stdin: capture stdin ONCE into a temp file, then treat it as
# --body-file from here on. Standard input can only be read once, and this
# must happen before ANY subprocess is invoked below (e.g. cli_adapter.sh's
# get_ashigaru_ids(), which shells out to python via `$(...)` without
# redirecting stdin) — such a subprocess inherits our stdin and can drain it
# before we get to read it ourselves. Capturing first, before target
# validation, closes that gap. It also makes the retry loop further below
# safe to re-read the body as many times as it wants: the old code let the
# retry loop's python re-read sys.stdin on every attempt, so if attempt 1
# failed for any reason, attempts 2-3 saw an already-drained stdin and
# misreported "body is empty" — masking attempt 1's real error
# (cmd_399-B / gunshi QC399A-1).
if [ "$BODY_MODE" = "stdin" ]; then
    STDIN_TMP_FILE="$(mktemp)" || {
        echo "[inbox_write] ERROR: mktemp failed while capturing --body-stdin" >&2
        exit 1
    }
    # Cleanup (rm -f "$STDIN_TMP_FILE") is handled by the single _cleanup
    # trap installed above — do not add another EXIT trap here (see note).
    # Redirect-form cat, NOT $(cat) — command substitution strips trailing
    # newlines (cmd399 design doc §3-2 pitfall).
    cat > "$STDIN_TMP_FILE"
    BODY_MODE="file"
    BODY_PATH="$STDIN_TMP_FILE"
fi

# Target validation: reject unknown agent_id BEFORE any file/dir is touched.
# (bug fixed here: mkdir/file-init used to run before this check, creating
#  garbage inbox files like --to.yaml or multiagent:0.0.yaml)
#
# This layer must stay Guaranteed even if cli_adapter.sh (a best-effort,
# inbox_watcher-only component) is missing or broken, so sourcing it is
# non-fatal under `set -e` and falls back to a static agent list.
_ASHIGARU_FALLBACK="ashigaru1 ashigaru2 ashigaru3 ashigaru4 ashigaru5 ashigaru6 ashigaru7"
if [ -r "$SCRIPT_DIR/lib/cli_adapter.sh" ] && source "$SCRIPT_DIR/lib/cli_adapter.sh" 2>/dev/null && command -v get_ashigaru_ids &>/dev/null; then
    _ashigaru_ids="$(get_ashigaru_ids 2>/dev/null)" || _ashigaru_ids=""
    if [ -z "$_ashigaru_ids" ]; then
        echo "[inbox_write] WARNING: get_ashigaru_ids() returned empty; falling back to default ashigaru list." >&2
        _ashigaru_ids="$_ASHIGARU_FALLBACK"
    fi
else
    echo "[inbox_write] WARNING: cli_adapter.sh unavailable; falling back to default ashigaru list." >&2
    _ashigaru_ids="$_ASHIGARU_FALLBACK"
fi
KNOWN_AGENTS="shogun karo gunshi $_ashigaru_ids"
unset _ashigaru_ids _ASHIGARU_FALLBACK
_target_valid=1
for _known in $KNOWN_AGENTS; do
    if [ "$_known" = "$TARGET" ]; then
        _target_valid=0
        break
    fi
done
if [ "$_target_valid" -ne 0 ]; then
    case "$TARGET" in
        -*)
            echo "[inbox_write] REJECTED: '$TARGET' looks like a flag, but this script does not accept long options." >&2
            echo "[inbox_write] Usage: inbox_write.sh <target_agent> <content> <type> <from> (positional args only)" >&2
            ;;
        *:*)
            echo "[inbox_write] REJECTED: '$TARGET' looks like a tmux pane name, not an agent_id." >&2
            echo "[inbox_write] Pass an agent_id (e.g. karo, ashigaru2), not a pane target." >&2
            ;;
        *)
            echo "[inbox_write] REJECTED: unknown agent_id '$TARGET'." >&2
            echo "[inbox_write] Known agents: $KNOWN_AGENTS" >&2
            ;;
    esac
    exit 1
fi
unset _target_valid _known

# Self-send guard: reject messages where sender == target
if [ "$FROM" = "$TARGET" ]; then
    echo "[inbox_write] REJECTED: self-send detected (from=$FROM, target=$TARGET)" >&2
    exit 1
fi

# --body-file: validate the path is readable before touching the inbox.
if [ "$BODY_MODE" = "file" ] && [ ! -r "$BODY_PATH" ]; then
    echo "[inbox_write] REJECTED: --body-file: cannot read '$BODY_PATH'" >&2
    exit 1
fi

# Initialize inbox if not exists
# dangling symlink recovery: queue/inbox が壊れたシンボリックリンクならリンク先を再生成
_inbox_parent="$(dirname "$INBOX")"
if [ -L "$_inbox_parent" ] && [ ! -d "$_inbox_parent" ]; then
    mkdir -p "$(readlink "$_inbox_parent")"
fi
if [ ! -f "$INBOX" ]; then
    mkdir -p "$_inbox_parent"
    echo "messages: []" > "$INBOX"
fi

# Generate unique message ID (timestamp + 4 random bytes).
# Use `od` instead of `xxd` because `od` is available on both GNU/Linux and macOS runners by default.
MSG_ID="msg_$(date +%Y%m%d_%H%M%S)_$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
TIMESTAMP=$(date "+%Y-%m-%dT%H:%M:%S")

# Cross-process lock: mkdir coordinates with OpenCode tools; flock is added when available.
# (LOCK_DIR and _release_lock are defined near the top of this script,
# alongside the single EXIT trap — see the note there.)

_acquire_lock() {
    local i=0
    while ! mkdir "$LOCK_DIR" 2>/dev/null; do
        sleep 0.1
        i=$((i + 1))
        [ $i -ge 50 ] && return 1  # 5s timeout
    done

    if command -v flock &>/dev/null; then
        exec 200>"$LOCKFILE"
        flock -w 5 200 || {
            rmdir "$LOCK_DIR" 2>/dev/null
            return 1
        }
    fi
    return 0
}

# Atomic write with lock (3 retries)
attempt=0
max_attempts=3

while [ $attempt -lt $max_attempts ]; do
    if _acquire_lock; then
        # All shell values are passed via environment variables, and the
        # python code string is single-quoted (no bash expansion inside
        # single quotes), so backticks / $(...) inside CONTENT etc. can
        # never be evaluated as shell command substitution here.
        if TARGET="$TARGET" CONTENT="$CONTENT" TYPE="$TYPE" FROM="$FROM" \
           MSG_ID="$MSG_ID" TIMESTAMP="$TIMESTAMP" INBOX="$INBOX" \
           BODY_MODE="$BODY_MODE" BODY_PATH="$BODY_PATH" \
           "$SCRIPT_DIR/.venv/bin/python3" -c '
import yaml, sys, os

INBOX = os.environ["INBOX"]
MSG_ID = os.environ["MSG_ID"]
FROM = os.environ["FROM"]
TIMESTAMP = os.environ["TIMESTAMP"]
TYPE = os.environ["TYPE"]
BODY_MODE = os.environ.get("BODY_MODE", "arg")

try:
    # Read the body. Deliberately NOT done in bash: a bash command
    # substitution such as CONTENT="$(cat "$path")" strips all trailing
    # newlines, which silently corrupts the message (cmd399 design doc,
    # context/cmd399_body_delivery_design.md, section 3-2).
    if BODY_MODE == "file":
        with open(os.environ["BODY_PATH"], "rb") as bf:
            body_bytes = bf.read()
    else:
        body_bytes = os.environ["CONTENT"].encode("utf-8")

    if len(body_bytes) == 0:
        print("ERROR: body is empty", file=sys.stderr)
        sys.exit(1)

    CONTENT = body_bytes.decode("utf-8")

    # Load existing inbox
    with open(INBOX) as f:
        data = yaml.safe_load(f)

    # Initialize if needed
    if not data:
        data = {}
    if not data.get("messages"):
        data["messages"] = []

    # Add new message
    new_msg = {
        "id": MSG_ID,
        "from": FROM,
        "timestamp": TIMESTAMP,
        "type": TYPE,
        "content": CONTENT,
        "read": False
    }
    data["messages"].append(new_msg)

    # Overflow protection: keep max 50 messages
    if len(data["messages"]) > 50:
        msgs = data["messages"]
        unread = [m for m in msgs if not m.get("read", False)]
        read = [m for m in msgs if m.get("read", False)]
        # Keep all unread + newest 30 read messages
        data["messages"] = unread + read[-30:]

    # Atomic write: tmp file + rename (prevents partial reads)
    import tempfile
    tmp_fd, tmp_path = tempfile.mkstemp(dir=os.path.dirname(INBOX), suffix=".tmp")
    try:
        with os.fdopen(tmp_fd, "w") as f:
            yaml.dump(data, f, default_flow_style=False, allow_unicode=True, indent=2)
        os.replace(tmp_path, INBOX)
    except Exception:
        os.unlink(tmp_path)
        raise

    print(f"{MSG_ID} {len(body_bytes)}")

except Exception as e:
    print(f"ERROR: {e}", file=sys.stderr)
    sys.exit(1)
'; then
            STATUS=0
        else
            STATUS=$?
        fi
        # Release the lock now so a retry (on failure) can re-acquire it.
        # Do NOT `trap - EXIT` here — that would disarm the single cleanup
        # trap installed near the top of this script and leave the
        # --body-stdin temp file behind on the success path (cmd_399-C).
        # _release_lock is idempotent (rmdir ... || true; closing an
        # already-closed fd 200 is a no-op), so the cleanup trap calling it
        # again at EXIT is harmless.
        _release_lock
        [ $STATUS -eq 0 ] && exit 0
        attempt=$((attempt + 1))
        [ $attempt -lt $max_attempts ] && sleep 1
    else
        # Lock timeout
        attempt=$((attempt + 1))
        if [ $attempt -lt $max_attempts ]; then
            echo "[inbox_write] Lock timeout for $INBOX (attempt $attempt/$max_attempts), retrying..." >&2
            sleep 1
        else
            echo "[inbox_write] Failed to acquire lock after $max_attempts attempts for $INBOX" >&2
            exit 1
        fi
    fi
done
