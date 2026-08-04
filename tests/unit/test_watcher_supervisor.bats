#!/usr/bin/env bats
# test_watcher_supervisor.bats — watcher_supervisor.sh unit tests (cmd_415 rewrite)
#
# cmd_415により、「既に居るか」の判定はpane文字列/pgrepから
# watcher_lock_is_held (flockベース、agent名一つが主キー) へ移った。
# supervisor 自身はもう「確かめてから起こす」を行わず、ただ起こす
# だけでよい(子が自ら退く)。ここでの watcher_lock_is_held チェックは
# 無駄なforkを避ける早見にすぎず、正しさの根拠ではない。
#
# Test cases:
#   T-WS-001: pane does not exist → returns 0, no watcher started
#   T-WS-002: watcher_lock_is_held=held(別pane表記でも) → 二つ目は起こさぬ
#   T-WS-003: watcher_lock_is_held=not held → watcher is started
#   T-WS-004: stall_watcher lock held → not launched again
#   T-WS-005: stall_watcher lock not held → launched via nohup
#   T-WS-006 (cmd_415 §2-2): 重複2件以上を検知 → 家老へinbox_write。killは一切せぬ
#   T-WS-007 (cmd_415 §2-2): 重複なし(1件のみ) → 知らせを送らぬ
#   T-WS-008: SKIP 0件

PROJECT_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
SUPERVISOR_SCRIPT="$PROJECT_ROOT/scripts/watcher_supervisor.sh"

setup() {
    TEST_TMP="$(mktemp -d)"
    mkdir -p "$TEST_TMP/scripts"
    mkdir -p "$TEST_TMP/queue/inbox"
    mkdir -p "$TEST_TMP/logs"

    # Mock inbox_watcher.sh — records launch args
    cat > "$TEST_TMP/scripts/inbox_watcher.sh" << 'MOCK'
#!/bin/bash
echo "$@" >> "$(dirname "$0")/../watcher_launched.log"
sleep 60
MOCK
    chmod +x "$TEST_TMP/scripts/inbox_watcher.sh"

    # Mock inbox_write.sh — records calls (for duplicate-notification tests)
    cat > "$TEST_TMP/scripts/inbox_write.sh" << 'MOCK'
#!/bin/bash
echo "ARGS: $@" >> "$(dirname "$0")/../inbox_write_calls.log"
if [ "$2" = "--body-file" ]; then
    echo "BODY:" >> "$(dirname "$0")/../inbox_write_calls.log"
    cat "$3" >> "$(dirname "$0")/../inbox_write_calls.log"
fi
MOCK
    chmod +x "$TEST_TMP/scripts/inbox_write.sh"

    MOCK_PANE_EXISTS=0

    # 本番では watcher_supervisor.sh 冒頭の watcher_lock_acquire
    # (lib/watcher_lock.sh) が WATCHER_LOCK_FD を必ず有効なfdへ
    # 割り当ててから start_watcher_if_missing 等を呼ぶ。ここでも同じ
    # 前提を再現する(未設定のままだと `{WATCHER_LOCK_FD}>&-` が
    # "ambiguous redirect" で落ち、nohup 呼び出しそのものが起きぬ)。
    exec {WATCHER_LOCK_FD}>>"$TEST_TMP/dummy_watcher_lock_fd.lock"
}

teardown() {
    rm -rf "$TEST_TMP"
}

# Load only the requested function definition(s) from the script, skipping the
# top-level `set -euo pipefail` / source / main-loop lines that would otherwise
# run when eval'd standalone.
extract_fn() {
    local fn="$1"
    awk -v fn="^${fn}\\\\(\\\\)" '$0 ~ fn{p=1} p{print} /^\}$/{if(p){p=0}}' "$SUPERVISOR_SCRIPT"
}

# ---------------------------------------------------------------------------
# T-WS-001: pane does not exist → function returns 0, no watcher started
# ---------------------------------------------------------------------------
@test "T-WS-001: pane does not exist returns 0 and does not start watcher" {
    (
        pane_exists() { return 1; }
        ensure_inbox_file() { :; }
        watcher_lock_is_held() { return 1; }

        watcher_started=0
        nohup() { watcher_started=1; }

        eval "$(extract_fn start_watcher_if_missing)"

        start_watcher_if_missing "ashigaru1" "multiagent:agents.1" "/tmp/test_ws_001.log"
        result=$?

        [ "$result" -eq 0 ]
        [ "$watcher_started" -eq 0 ]
    )
}

# ---------------------------------------------------------------------------
# T-WS-002: watcher_lock_is_held=held (別pane表記を名乗っても) → 起こさぬ
# ---------------------------------------------------------------------------
@test "T-WS-002: lock already held (even under a different pane notation) skips launch" {
    local launched_log="$TEST_TMP/watcher_launched.log"

    (
        pane_exists() { return 0; }
        ensure_inbox_file() { touch "$TEST_TMP/queue/inbox/${1}.yaml"; }

        # 別pane表記で起こそうとしても、鍵は agent名だけで判ずる → held=真
        watcher_lock_is_held() { return 0; }

        nohup_called=0
        nohup() { nohup_called=1; echo "$@" >> "$launched_log"; }

        eval "$(extract_fn start_watcher_if_missing)"

        start_watcher_if_missing "ashigaru1" "multiagent:agents.1.alt-notation" "/tmp/test_ws_002.log"

        [ ! -f "$launched_log" ]
    )
}

# ---------------------------------------------------------------------------
# T-WS-003: watcher_lock_is_held=not held → inbox_watcher launched
# ---------------------------------------------------------------------------
@test "T-WS-003: lock not held causes inbox_watcher to be launched" {
    local launched_log="$TEST_TMP/watcher_launched.log"

    (
        pane_exists() { return 0; }
        ensure_inbox_file() { touch "$TEST_TMP/queue/inbox/${1}.yaml"; }
        watcher_lock_is_held() { return 1; }

        tmux() {
            echo "codex"
        }

        nohup() {
            echo "launched: $*" >> "$launched_log"
        }

        eval "$(extract_fn start_watcher_if_missing)"

        start_watcher_if_missing "ashigaru4_$$_test" "multiagent:agents.4" "$launched_log"
    )

    [ -f "$launched_log" ]
    grep -q "launched:" "$launched_log"
}

# ---------------------------------------------------------------------------
# T-WS-004: stall_watcher lock held → not launched again
# ---------------------------------------------------------------------------
@test "T-WS-004: stall_watcher lock already held does not start a duplicate" {
    (
        SCRIPT_DIR="$TEST_TMP"
        watcher_lock_is_held() { return 0; }
        nohup() { echo "launched: $*" >> "$TEST_TMP/stall_launched.log"; }

        eval "$(extract_fn start_stall_watcher_if_missing)"

        start_stall_watcher_if_missing

        [ ! -f "$TEST_TMP/stall_launched.log" ]
    )
}

# ---------------------------------------------------------------------------
# T-WS-005: stall_watcher lock not held → launched via nohup
# ---------------------------------------------------------------------------
@test "T-WS-005: stall_watcher lock not held is launched" {
    (
        SCRIPT_DIR="$TEST_TMP"
        watcher_lock_is_held() { return 1; }
        nohup() { echo "launched: $*" >> "$TEST_TMP/stall_launched.log"; }

        eval "$(extract_fn start_stall_watcher_if_missing)"

        start_stall_watcher_if_missing

        [ -f "$TEST_TMP/stall_launched.log" ]
        grep -q "stall_watcher.sh" "$TEST_TMP/stall_launched.log"
    )
}

# ---------------------------------------------------------------------------
# T-WS-006 (cmd_415 §2-2): 重複2件以上を検知 → 家老へ知らせ。killせぬ(D006)
# ---------------------------------------------------------------------------
@test "T-WS-006: duplicate watchers detected notifies karo and never kills" {
    (
        SCRIPT_DIR="$TEST_TMP"
        DUP_NOTIFY_COOLDOWN_SEC=1800
        agent_registry_multiagent_agents() { echo "ashigaru1"; }
        count_project_inbox_watchers() { echo 2; }
        kill_called=0
        kill() { kill_called=1; }
        pkill() { kill_called=1; }

        eval "$(extract_fn notify_karo_duplicate)"
        eval "$(extract_fn check_watcher_duplicates)"

        check_watcher_duplicates

        [ -f "$TEST_TMP/inbox_write_calls.log" ]
        grep -q "karo" "$TEST_TMP/inbox_write_calls.log"
        grep -q "ashigaru1" "$TEST_TMP/inbox_write_calls.log"
        [ "$kill_called" -eq 0 ]
    )
}

# ---------------------------------------------------------------------------
# T-WS-007 (cmd_415 §2-2): 重複なし(1件のみ) → 知らせを送らぬ
# ---------------------------------------------------------------------------
@test "T-WS-007: no duplicate (single live watcher) never notifies" {
    (
        SCRIPT_DIR="$TEST_TMP"
        DUP_NOTIFY_COOLDOWN_SEC=1800
        agent_registry_multiagent_agents() { echo "ashigaru1"; }
        count_project_inbox_watchers() { echo 1; }

        eval "$(extract_fn notify_karo_duplicate)"
        eval "$(extract_fn check_watcher_duplicates)"

        check_watcher_duplicates

        [ ! -f "$TEST_TMP/inbox_write_calls.log" ]
    )
}

# ---------------------------------------------------------------------------
# T-WS-008: SKIP 0件
# ---------------------------------------------------------------------------
@test "T-WS-008: this test file uses no bats 'skip' anywhere (SKIP must be 0)" {
    ! grep -qE '^\s*skip\b' "$BATS_TEST_FILENAME"
}
