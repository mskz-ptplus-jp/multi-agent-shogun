#!/usr/bin/env bats
# test_confirm_wait_guard.bats — confirm_wait_guard unit tests (cmd_415b)
#
# 設計: context/cmd415b_confirm_wait_nudge_design.md
#
# 本番のtmux・queueには一切触れぬ。tmuxは関数差し替え(export -f)で
# 擬似化し、capture-paneの応答をMOCK_CAPTURE_PANE/MOCK_CAPTURE_RCで、
# send-keysの成否をMOCK_SENDKEYS_RCで、それぞれ制御する。inbox_write.sh
# も擬似スクリプトへ __CONFIRM_GUARD_INBOX_WRITE で差し替え、家老への
# 知らせが実際に飛んだかをログで確かめる。settings.yamlも
# __CONFIRM_GUARD_SETTINGS_FILE で試験用の写しに差し替える。
# (agent_selfwatch.bats・test_stall_watcher.bats と同じ手)
#
# テスト構成 (設計書§4の4-1〜4-9に対応):
#   4-1 (陽性対照)     : 番号つき選択肢+カーソル → send-keysが送られぬ
#   4-2 (陰性対照)     : 通常プロンプト → send-keysが通常どおり送られる
#   4-3 (問いかけ型)   : 番号無しでも問いかけ文言だけで止まる
#   4-4 (紛らわしい出力): 「1. 総代会」「2. 理事会」のような箇条書きでは
#                        止まらぬこと(誤検知の否定)
#   4-5 (取れぬ時)     : capture-pane失敗・空で「危うい」側へ倒れる
#   4-6 (経路すべて)   : send-keysを打つ経路(通常・エスカレーション
#                        C-u/clear/Enter)が漏れなくsafe_send_keysを通る
#   4-7 (連投防止)     : 連続で打てぬ間、家老への知らせは間隔内に一度
#   4-8 (kill switch)  : enabled: falseで検査ごと止まる
#   4-9 (SKIP 0件)     : 本ファイルにbats skipを使わぬことの明示テスト
#
# 4-1と4-2は対で、4-4は誤検知の否定として特に落とすなとの申し送り。

setup_file() {
    export PROJECT_ROOT
    PROJECT_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
    export WATCHER_SCRIPT="$PROJECT_ROOT/scripts/inbox_watcher.sh"
    [ -f "$WATCHER_SCRIPT" ] || return 1
}

setup() {
    TEST_TMP="$(mktemp -d)"
    export TEST_TMP

    export MOCK_LOG="$TEST_TMP/tmux_calls.log"
    : > "$MOCK_LOG"

    export INBOX_WRITE_LOG="$TEST_TMP/inbox_write_calls.log"

    FAKE_INBOX_WRITE="$TEST_TMP/inbox_write.sh"
    cat > "$FAKE_INBOX_WRITE" << 'MOCK'
#!/bin/bash
echo "ARGS: $@" >> "$INBOX_WRITE_LOG"
if [ "$2" = "--body-file" ]; then
    echo "BODY:" >> "$INBOX_WRITE_LOG"
    cat "$3" >> "$INBOX_WRITE_LOG"
fi
MOCK
    chmod +x "$FAKE_INBOX_WRITE"
    export __CONFIRM_GUARD_INBOX_WRITE="$FAKE_INBOX_WRITE"

    export SETTINGS_FILE="$TEST_TMP/settings.yaml"
    export __CONFIRM_GUARD_SETTINGS_FILE="$SETTINGS_FILE"
    write_settings   # defaults (enabled=true, notify_after=3, interval=1800, lines=12)

    HARNESS="$TEST_TMP/harness.sh"
    export HARNESS
    cat > "$HARNESS" << 'HARN'
#!/bin/bash
AGENT_ID="test_agent"
PANE_TARGET="test:0.0"
CLI_TYPE="claude"
SCRIPT_DIR="$PROJECT_ROOT"

tmux() {
    echo "tmux $*" >> "$MOCK_LOG"
    if echo "$*" | grep -q "capture-pane"; then
        printf '%s' "${MOCK_CAPTURE_PANE:-}"
        return "${MOCK_CAPTURE_RC:-0}"
    fi
    if echo "$*" | grep -q "send-keys"; then
        echo "SEND-KEYS: $*" >> "$MOCK_LOG"
        return "${MOCK_SENDKEYS_RC:-0}"
    fi
    return 0
}
timeout() { shift; "$@"; }
export -f tmux timeout

export __INBOX_WATCHER_TESTING__=1
source "$WATCHER_SCRIPT"
# 本番のprocess_unread()が毎巡回行うのと同じ読み込み(kill switch即時反映)
eval "$(load_confirm_wait_guard_config)"
HARN
    chmod +x "$HARNESS"
}

teardown() {
    rm -rf "$TEST_TMP"
}

write_settings() {
    local enabled="${1:-true}" notify_after="${2:-3}" notify_interval="${3:-1800}" capture_lines="${4:-12}"
    cat > "$SETTINGS_FILE" << YAML
confirm_wait_guard:
  enabled: ${enabled}
  capture_lines: ${capture_lines}
  notify_after: ${notify_after}
  notify_interval_sec: ${notify_interval}
YAML
}

count_sendkeys() {
    grep -c "SEND-KEYS:" "$MOCK_LOG" 2>/dev/null
}

@test "4-1: positive control — numbered options with cursor → pane_awaits_confirmation blocks, safe_send_keys does not send" {
    MOCK_CAPTURE_PANE=$'Do you want to proceed?\n❯ 1. Yes\n  2. No'
    export MOCK_CAPTURE_PANE

    run bash -c "source '$HARNESS'; pane_awaits_confirmation"
    [ "$status" -eq 0 ]   # 0 = confirm-wait と見た

    run bash -c "source '$HARNESS'; safe_send_keys Enter"
    [ "$status" -eq 1 ]
    [ "$(count_sendkeys)" -eq 0 ]
}

@test "4-2: negative control — normal prompt → pane_awaits_confirmation does not block, safe_send_keys sends normally" {
    MOCK_CAPTURE_PANE=$'╭──────────────╮\n│ >            │\n╰──────────────╯'
    export MOCK_CAPTURE_PANE

    run bash -c "source '$HARNESS'; pane_awaits_confirmation"
    [ "$status" -eq 1 ]   # 1 = 確認待ちではない

    run bash -c "source '$HARNESS'; safe_send_keys inbox1"
    [ "$status" -eq 0 ]
    [ "$(count_sendkeys)" -eq 1 ]
}

@test "4-3: question phrase alone (no numbered options) still blocks" {
    MOCK_CAPTURE_PANE="Do you want to proceed?"
    export MOCK_CAPTURE_PANE

    run bash -c "source '$HARNESS'; pane_awaits_confirmation"
    [ "$status" -eq 0 ]

    MOCK_CAPTURE_PANE="よろしいですか"
    run bash -c "source '$HARNESS'; pane_awaits_confirmation"
    [ "$status" -eq 0 ]
}

@test "4-4: misleading plain bullet list (numbered, no cursor, no question phrase) does NOT block — false-positive rejection" {
    MOCK_CAPTURE_PANE=$'総会・理事会等の構成一覧\n1. 総代会\n2. 理事会\n3. 監事会\n4. 常勤理事会'
    export MOCK_CAPTURE_PANE

    run bash -c "source '$HARNESS'; pane_awaits_confirmation"
    [ "$status" -eq 1 ]   # 1 = 確認待ちではない(誤検知せぬ)

    run bash -c "source '$HARNESS'; safe_send_keys inbox2"
    [ "$status" -eq 0 ]
    [ "$(count_sendkeys)" -eq 1 ]
}

@test "4-5a: capture-pane failure (nonzero rc) falls to the unsafe-favoring side (blocks)" {
    MOCK_CAPTURE_RC=1
    export MOCK_CAPTURE_RC
    unset MOCK_CAPTURE_PANE

    run bash -c "source '$HARNESS'; pane_awaits_confirmation"
    [ "$status" -eq 0 ]

    run bash -c "source '$HARNESS'; safe_send_keys inbox1"
    [ "$status" -eq 1 ]
    [ "$(count_sendkeys)" -eq 0 ]
}

@test "4-5b: capture-pane empty output falls to the unsafe-favoring side (blocks)" {
    MOCK_CAPTURE_PANE=""
    export MOCK_CAPTURE_PANE

    run bash -c "source '$HARNESS'; pane_awaits_confirmation"
    [ "$status" -eq 0 ]
}

@test "4-5c: set -e does not kill the caller when capture-pane fails (production mode, no __INBOX_WATCHER_TESTING__)" {
    # 本番相当(set -euo pipefail有効)でも、capture-pane失敗時にwatcherごと
    # 落ちぬことを確かめる(代入文のset -e落とし穴の回帰防止)。
    MOCK_CAPTURE_RC=1
    export MOCK_CAPTURE_RC
    unset MOCK_CAPTURE_PANE

    run bash -c "
set -euo pipefail
source '$HARNESS'
pane_awaits_confirmation || true
echo REACHED
"
    [ "$status" -eq 0 ]
    [[ "$output" == *"REACHED"* ]]
}

@test "4-6a: no raw tmux send-keys call sites remain outside the safe_send_keys passthrough itself" {
    run bash -c "grep -vE '^[[:space:]]*#' '$WATCHER_SCRIPT' | grep -c 'tmux send-keys'"
    [ "$status" -eq 0 ]
    [ "$output" -eq 1 ]
}

@test "4-6b: escalation path (send_wakeup_with_escape: Escape+C-u/clear+Enter) is guarded too" {
    MOCK_CAPTURE_PANE=$'Do you want to proceed?\n❯ 1. Yes\n  2. No'
    export MOCK_CAPTURE_PANE
    export CLI_TYPE_OVERRIDE=copilot

    run bash -c "
source '$HARNESS'
get_effective_cli_type() { echo copilot; }
agent_has_self_watch() { return 1; }
agent_is_busy() { return 1; }
send_wakeup_with_escape 3
"
    [ "$status" -eq 0 ]
    [ "$(count_sendkeys)" -eq 0 ]
}

@test "4-6c: send_cli_command('/clear' via claude passthrough) is guarded too" {
    MOCK_CAPTURE_PANE=$'Do you want to proceed?\n❯ 1. Yes\n  2. No'
    export MOCK_CAPTURE_PANE

    run bash -c "
source '$HARNESS'
get_effective_cli_type() { echo claude; }
agent_is_busy() { return 1; }
send_cli_command /clear
"
    [ "$status" -eq 0 ]
    [ "$(count_sendkeys)" -eq 0 ]
}

@test "4-7: anti-spam — repeated skips notify karo once within notify_interval_sec" {
    write_settings true 2 1800 12
    MOCK_CAPTURE_PANE=$'Do you want to proceed?\n❯ 1. Yes\n  2. No'
    export MOCK_CAPTURE_PANE

    run bash -c "
source '$HARNESS'
safe_send_keys inbox1 || true
safe_send_keys inbox1 || true
safe_send_keys inbox1 || true
safe_send_keys inbox1 || true
"
    [ "$status" -eq 0 ]
    [ -f "$INBOX_WRITE_LOG" ]
    local n
    n=$(grep -c "^ARGS:" "$INBOX_WRITE_LOG")
    [ "$n" -eq 1 ]
    grep -q "karo" "$INBOX_WRITE_LOG"
}

@test "4-8: kill switch — enabled: false disables the guard entirely" {
    write_settings false 3 1800 12
    MOCK_CAPTURE_PANE=$'Do you want to proceed?\n❯ 1. Yes\n  2. No'
    export MOCK_CAPTURE_PANE

    run bash -c "source '$HARNESS'; pane_awaits_confirmation"
    [ "$status" -eq 1 ]   # 検査ごと素通し → 確認待ちとは見ぬ

    run bash -c "source '$HARNESS'; safe_send_keys inbox1"
    [ "$status" -eq 0 ]
    [ "$(count_sendkeys)" -eq 1 ]
}

@test "4-9: this test file uses no bats 'skip' anywhere (SKIP must be 0)" {
    ! grep -qE '^\s*skip\b' "$BATS_TEST_FILENAME"
}
