#!/usr/bin/env bats
# test_watcher_lock.bats — lib/watcher_lock.sh unit tests (cmd_415)
#
# 本番のrun/・本番のtmuxペイン・本番プロセスには一切触れぬ。すべて
# __WATCHER_LOCK_DIR で scratchpad上の写しへ差し替えて試験する。
# 「見張り」役はテスト自身が立てる擬似プロセス(バックグラウンドの
# サブシェル)であり、production の inbox_watcher/stall_watcher/
# watcher_supervisor は起動しない。killもテストが自ら立てた擬似
# プロセスに対してのみ行う(D006はproductionプロセス・tmuxに対する禁とであり、
# テスト自身が生んだ子の後始末はこれに当たらぬ)。
#
# 設計書 context/cmd415_watcher_dedup_design.md §6 の試験表に対応:
#   T-WLOCK-001 (5-2 陰性対照): 誰も握っておらぬ → 正しく握れる
#   T-WLOCK-002 (5-1 陽性対照): 別表記(pane文字列違い)の見張りが1つ在る
#                → 鍵は agent名一つで決まるため、二つ目は握れず退く
#   T-WLOCK-003 (5-3 死後の解放): 握っていた者が終われば、次は握れる
#   T-WLOCK-004 (5-4 二度実行): 生きたまま二度試みても、握れるのは常に1
#   T-WLOCK-005 (鍵が先・仕事は後の配線): inbox_watcher.sh/stall_watcher.sh
#                双方で、flock取得が他の副作用(inbox初期化・state初期化)より
#                前に配線されておることをソース上で確かめる
#   T-WLOCK-006 (SKIP 0件): 本ファイルにbats skipを使わぬことの明示テスト

PROJECT_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
LOCK_LIB="$PROJECT_ROOT/lib/watcher_lock.sh"

setup() {
    TEST_TMP="$(mktemp -d)"
    export __WATCHER_LOCK_DIR="$TEST_TMP/run/watchers"
    HOLDER_PID=""
}

teardown() {
    if [ -n "$HOLDER_PID" ]; then
        kill "$HOLDER_PID" 2>/dev/null || true
        wait "$HOLDER_PID" 2>/dev/null || true
    fi
    rm -rf "$TEST_TMP"
}

# 擬似見張りをバックグラウンドで立て、鍵を握らせる。
# 引数: key meta
# 握れたら $TEST_TMP/<key>.acquired が現れる(確認用)。
start_fake_holder() {
    local key="$1" meta="$2"
    (
        source "$LOCK_LIB"
        if watcher_lock_acquire "$key" "$meta"; then
            touch "$TEST_TMP/${key}.acquired"
            while [ -f "$TEST_TMP/${key}.keep_alive" ]; do
                sleep 0.1
            done
        fi
    ) &
    HOLDER_PID=$!
}

wait_for_file() {
    local f="$1" tries=0
    while [ ! -f "$f" ] && [ "$tries" -lt 50 ]; do
        sleep 0.1
        tries=$((tries + 1))
    done
    [ -f "$f" ]
}

# ---------------------------------------------------------------------------
# T-WLOCK-001 (5-2 陰性対照): 誰も握っておらぬ状態 → 正しく1件握れる
# ---------------------------------------------------------------------------
@test "T-WLOCK-001: negative control — no holder exists, acquire succeeds" {
    source "$LOCK_LIB"
    run watcher_lock_acquire "ashigaru1" "shogun:main"
    [ "$status" -eq 0 ]
    [ -f "$__WATCHER_LOCK_DIR/ashigaru1.status" ]
}

# ---------------------------------------------------------------------------
# T-WLOCK-002 (5-1 陽性対照): 別表記(pane文字列違い)の見張りが1つ在る状態で、
# 同じagent名を指す二つ目を起こす → 二つ目は握れず退く
# ---------------------------------------------------------------------------
@test "T-WLOCK-002: positive control — alt pane notation already held, second attempt fails" {
    : > "$TEST_TMP/ashigaru1.keep_alive"
    start_fake_holder "ashigaru1" "shogun:main"
    wait_for_file "$TEST_TMP/ashigaru1.acquired"

    # 二つ目は「表記の違うpane」を名乗って同じagent名で起こそうとする
    source "$LOCK_LIB"
    run watcher_lock_acquire "ashigaru1" "shogun:main.0"
    [ "$status" -ne 0 ]

    # 一つ目はまだ生きておる(D006: プロセスは落とさぬ。生存確認のみ)
    kill -0 "$HOLDER_PID" 2>/dev/null
    [ "$?" -eq 0 ]

    rm -f "$TEST_TMP/ashigaru1.keep_alive"
}

# ---------------------------------------------------------------------------
# T-WLOCK-003 (5-3 死後の解放): 握っていた者が終わった後は、正しく握れる
# ---------------------------------------------------------------------------
@test "T-WLOCK-003: death releases the lock — next acquire succeeds after holder ends" {
    : > "$TEST_TMP/ashigaru1.keep_alive"
    start_fake_holder "ashigaru1" "shogun:main"
    wait_for_file "$TEST_TMP/ashigaru1.acquired"

    # 保持中はまだ握れぬことを確かめる
    source "$LOCK_LIB"
    run watcher_lock_acquire "ashigaru1" "shogun:main.0"
    [ "$status" -ne 0 ]

    # 見張りを終えさせる(テスト自身が立てた擬似プロセスの後始末。D006はproduction
    # プロセスに対する禁であり、これには当たらぬ)
    rm -f "$TEST_TMP/ashigaru1.keep_alive"
    local tries=0
    while kill -0 "$HOLDER_PID" 2>/dev/null && [ "$tries" -lt 50 ]; do
        sleep 0.1
        tries=$((tries + 1))
    done
    wait "$HOLDER_PID" 2>/dev/null || true
    HOLDER_PID=""

    # 死後、鍵は腐らず解放されておるはず
    run watcher_lock_acquire "ashigaru1" "shogun:main.0"
    [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------------------
# T-WLOCK-004 (5-4 二度実行): 生きたまま続けて二度試みても、握れるのは常に1
# ---------------------------------------------------------------------------
@test "T-WLOCK-004: repeated launch attempts stay idempotent — never more than one holder" {
    : > "$TEST_TMP/ashigaru1.keep_alive"
    start_fake_holder "ashigaru1" "multiagent:agents.0"
    wait_for_file "$TEST_TMP/ashigaru1.acquired"

    source "$LOCK_LIB"
    run watcher_lock_acquire "ashigaru1" "multiagent:agents.0"
    [ "$status" -ne 0 ]
    run watcher_lock_acquire "ashigaru1" "multiagent:agents.0"
    [ "$status" -ne 0 ]

    # 三度試みても、生きておるのは最初の一つだけ
    kill -0 "$HOLDER_PID" 2>/dev/null
    [ "$?" -eq 0 ]

    rm -f "$TEST_TMP/ashigaru1.keep_alive"
}

# ---------------------------------------------------------------------------
# T-WLOCK-005: 「鍵が先、仕事は後」の配線をソース上で確かめる
# inbox_watcher.sh / stall_watcher.sh いずれも、flock取得の行が
# 副作用(inbox初期化・state初期化)の行より前にあること。
# ---------------------------------------------------------------------------
@test "T-WLOCK-005: inbox_watcher.sh acquires the lock before touching the inbox file" {
    local lock_line inbox_init_line
    lock_line=$(grep -n 'watcher_lock_acquire "\$AGENT_ID"' "$PROJECT_ROOT/scripts/inbox_watcher.sh" | head -1 | cut -d: -f1)
    inbox_init_line=$(grep -n 'Initialize inbox if not exists' "$PROJECT_ROOT/scripts/inbox_watcher.sh" | head -1 | cut -d: -f1)
    [ -n "$lock_line" ]
    [ -n "$inbox_init_line" ]
    [ "$lock_line" -lt "$inbox_init_line" ]
}

@test "T-WLOCK-005b: stall_watcher.sh acquires the lock before initializing state" {
    local lock_line state_line
    lock_line=$(grep -n 'watcher_lock_acquire "stall_watcher"' "$PROJECT_ROOT/scripts/stall_watcher.sh" | head -1 | cut -d: -f1)
    state_line=$(grep -n '^STATE_FILE=' "$PROJECT_ROOT/scripts/stall_watcher.sh" | head -1 | cut -d: -f1)
    [ -n "$lock_line" ]
    [ -n "$state_line" ]
    [ "$lock_line" -lt "$state_line" ]
}

# ---------------------------------------------------------------------------
# T-WLOCK-006 (5-6 SKIP 0件): 本ファイルにbats skipを使わぬこと
# ---------------------------------------------------------------------------
@test "T-WLOCK-006: this test file uses no bats 'skip' anywhere (SKIP must be 0)" {
    ! grep -qE '^\s*skip\b' "$BATS_TEST_FILENAME"
}
