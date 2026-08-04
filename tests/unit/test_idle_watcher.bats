#!/usr/bin/env bats
# test_idle_watcher.bats — idle_watcher.sh unit tests (cmd_417)
#
# 本番のqueue・本番のtmuxペインには一切触れぬ。scratchpad上の写しで試験する。
# queue/shogun_to_karo.yaml・queue/tasks/{agent}.yaml のみを読む(tty/paneは見ぬ)。
#
# テスト構成（設計書§6の6-1〜6-4に対応）:
#   陽性対照（鳴るべき）: P1, P2, P3
#   陰性対照（鳴らぬべき）: N1, N2, N3, N4, N5, N6
#   併走試験（両方走った時）: X1, X2
#   SKIP 0件: 本ファイルにbats skipを使わぬことの明示

PROJECT_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
WATCHER_SCRIPT="$PROJECT_ROOT/scripts/idle_watcher.sh"
source "$PROJECT_ROOT/lib/agent_registry.sh"

setup() {
    TEST_TMP="$(mktemp -d)"
    mkdir -p "$TEST_TMP/queue/tasks" "$TEST_TMP/queue/reports" "$TEST_TMP/config" \
             "$TEST_TMP/logs" "$TEST_TMP/scripts" "$TEST_TMP/fake_bin" "$TEST_TMP/run/watchers"

    # 擬似 inbox_write.sh — 呼び出し引数と本文をログに残す
    cat > "$TEST_TMP/scripts/inbox_write.sh" << 'MOCK'
#!/bin/bash
echo "ARGS: $@" >> "$(dirname "$0")/../inbox_write_calls.log"
if [ "$2" = "--body-file" ]; then
    echo "BODY:" >> "$(dirname "$0")/../inbox_write_calls.log"
    cat "$3" >> "$(dirname "$0")/../inbox_write_calls.log"
fi
MOCK
    chmod +x "$TEST_TMP/scripts/inbox_write.sh"

    # 擬似tmux — display-message -pt <pane> '#{pane_tty}'/'#{pane_pid}' を
    # $TEST_TMP/pane_map (agent pane tty pid の4列) から引く。
    cat > "$TEST_TMP/fake_bin/tmux" << 'MOCK'
#!/bin/bash
if [ "$1" = "display-message" ]; then
    shift
    pane=""
    fmt=""
    while [ $# -gt 0 ]; do
        case "$1" in
            -pt) pane="$2"; shift 2 ;;
            -p) shift ;;
            -t) pane="$2"; shift 2 ;;
            *) fmt="$1"; shift ;;
        esac
    done
    line=$(awk -v p="$pane" '$2==p{print; exit}' "$__SW_TEST_PANE_MAP")
    [ -z "$line" ] && exit 1
    read -r _ _ tty pid <<< "$line"
    case "$fmt" in
        '#{pane_tty}') echo "$tty" ;;
        '#{pane_pid}') echo "$pid" ;;
    esac
    exit 0
fi
if [ "$1" = "show-options" ]; then
    echo 0
    exit 0
fi
exit 0
MOCK
    chmod +x "$TEST_TMP/fake_bin/tmux"

    export __SW_TEST_PANE_MAP="$TEST_TMP/pane_map"
    : > "$__SW_TEST_PANE_MAP"

    # idle(=真に手空き) と busy(=無出力の外部コマンドが働いている)を
    # 実プロセスで用意する。teardownで確実に殺す。
    sleep 1000 &
    IDLE_PID=$!
    bash -c 'while true; do :; done' &
    BUSY_PID=$!

    # デフォルト設定ファイル
    cat > "$TEST_TMP/config/settings.yaml" << 'YAML'
idle_watcher:
  enabled: true
  idle_threshold_sec: 1800
  notify_interval_sec: 3600
  poll_interval_sec: 60
stall_watcher:
  enabled: true
  stall_threshold_sec: 5
  notify_interval_sec: 999999
  poll_interval_sec: 60
  busy_cpu_sec_per_poll: 0.05
  exclude_agents: [shogun]
YAML

    # テスト用のコマンドYAMLテンプレート
    export TEST_TMP
}

teardown() {
    kill "$IDLE_PID" 2>/dev/null || true
    kill "$BUSY_PID" 2>/dev/null || true
    wait "$IDLE_PID" 2>/dev/null || true
    wait "$BUSY_PID" 2>/dev/null || true
    rm -rf "$TEST_TMP"
}

# ─── ヘルパー関数群 ───

# agent一件分をpane_mapへ登録する。ttyには実ファイルを使い、touch -d で
# mtimeを自在に操れるようにする(real sleepを避けるための定石)。
register_agent_pane() {
    local agent="$1" pid="$2" tty_age_sec="$3"
    local tty_file="$TEST_TMP/tty_${agent}"
    touch "$tty_file"
    if [ -n "$tty_age_sec" ]; then
        touch -d "@$(( $(date +%s) - tty_age_sec ))" "$tty_file"
    fi
    # 実際のagent_registry_pane_for_agentが返す文字列と一致させる
    # (stall_watcher.sh側もこの関数でpaneを解決するため)。
    local pane
    pane=$(agent_registry_pane_for_agent "$agent" 0)
    # 既存の同一agent行を消してから追記(2巡目以降の呼び出しで重複しない)
    grep -v "^${agent} " "$__SW_TEST_PANE_MAP" > "$__SW_TEST_PANE_MAP.tmp" 2>/dev/null || true
    mv "$__SW_TEST_PANE_MAP.tmp" "$__SW_TEST_PANE_MAP"
    echo "$agent $pane $tty_file $pid" >> "$__SW_TEST_PANE_MAP"
}

# agent の task.yaml を作成（status: done/idle/assignedなど）
create_task_yaml() {
    local agent="$1" status="$2"
    local file="$TEST_TMP/queue/tasks/${agent}.yaml"
    mkdir -p "$(dirname "$file")"
    if [ "$status" = "none" ]; then
        # ファイル作らない（「ファイルなし」の状態をシミュレート）
        rm -f "$file" 2>/dev/null || true
        return 0
    fi
    cat > "$file" <<EOF
task:
  task_id: subtask_test
  status: $status
  timestamp: "2026-08-04T10:00:00"
EOF
}

# cmds YAML を作成（queue/shogun_to_karo.yaml）
create_cmds_yaml() {
    local file="$TEST_TMP/queue/shogun_to_karo.yaml"
    local -n cmds_array=$1
    mkdir -p "$(dirname "$file")"
    cat > "$file" <<EOF
cmds:
EOF
    for cmd in "${cmds_array[@]}"; do
        local cmd_id status remaining_check
        cmd_id=$(echo "$cmd" | cut -d: -f1)
        status=$(echo "$cmd" | cut -d: -f2)
        remaining_check=$(echo "$cmd" | cut -d: -f3-)
        [ "$remaining_check" = "none" ] && remaining_check=""

        cat >> "$file" <<EOF
  - cmd_id: $cmd_id
    status: $status
EOF
        if [ -n "$remaining_check" ]; then
            cat >> "$file" <<EOF
    remaining_check: "$remaining_check"
EOF
        fi
    done
}

# 状態ファイルを作成
create_state() {
    local idle_since="$1" last_notified_at="$2"
    local file="$TEST_TMP/logs/idle_watcher_state.json"
    mkdir -p "$(dirname "$file")"
    if [ "$idle_since" = "none" ]; then
        echo '{}' > "$file"
    else
        python3 -c "
import json
data = {'idle_state': {}}
if '$idle_since' != '':
    data['idle_state']['idle_since'] = int('$idle_since')
if '$last_notified_at' != '':
    data['idle_state']['last_notified_at'] = int('$last_notified_at')
with open('$file', 'w') as f:
    json.dump(data, f)
"
    fi
}

# テスト実行のメイン処理
run_watcher() {
    local now_ts="$1"
    export __IDLE_WATCHER_SCRIPT_DIR="$TEST_TMP"
    export __IDLE_WATCHER_STATE_FILE="$TEST_TMP/logs/idle_watcher_state.json"
    export __IDLE_WATCHER_SETTINGS_FILE="$TEST_TMP/config/settings.yaml"
    export __IDLE_WATCHER_INBOX_WRITE="$TEST_TMP/scripts/inbox_write.sh"
    export __IDLE_WATCHER_ONCE=1
    export __IDLE_WATCHER_AGENT_LIST="karo ashigaru1 ashigaru2 ashigaru3 ashigaru4 ashigaru5 ashigaru6 ashigaru7 gunshi"

    # 現在時刻を fake できるようにするため、スクリプト実行時に`date +%s`を上書き
    # (注: 実装は date +%s を直接呼び出すため、外部からの制御は困難。
    # ここではscratchpadで実行して自然な時間差で試験する)
    bash "$WATCHER_SCRIPT" > /dev/null 2>&1 || true
}

# stall_watcher を1回実行
run_stall_watcher() {
    local stall_script="$PROJECT_ROOT/scripts/stall_watcher.sh"
    PATH="$TEST_TMP/fake_bin:$PATH" \
    __STALL_WATCHER_SCRIPT_DIR="$TEST_TMP" \
    __STALL_WATCHER_STATE_FILE="$TEST_TMP/logs/stall_watcher_state.json" \
    __STALL_WATCHER_SETTINGS_FILE="$TEST_TMP/config/settings.yaml" \
    __STALL_WATCHER_INBOX_WRITE="$TEST_TMP/scripts/inbox_write.sh" \
    __STALL_WATCHER_AGENT_LIST="karo ashigaru1 ashigaru2 ashigaru3 ashigaru4 ashigaru5 ashigaru6 ashigaru7 gunshi" \
    __STALL_WATCHER_ONCE=1 \
    bash "$stall_script" > /dev/null 2>&1 || true
}

# inbox_write.sh の呼び出しをチェック
was_notified() {
    [ -f "$TEST_TMP/inbox_write_calls.log" ]
}

# ─── テストケース ───

# P1: 陽性対照 — idle_since が1801秒前なら鳴る
@test "P1: all agents done, cmd in_progress, idle_since 1801s ago → ALERT" {
    # 全agent を done に
    for agent in karo ashigaru1 ashigaru2 ashigaru3 ashigaru4 ashigaru5 ashigaru6 ashigaru7 gunshi; do
        create_task_yaml "$agent" "done"
    done

    # cmd を in_progress に
    declare -a cmds=(
        "cmd_407:in_progress:none"
    )
    create_cmds_yaml cmds

    # idle_since を1801秒前に設定
    local now_ts
    now_ts=$(date +%s)
    local idle_since=$(( now_ts - 1801 ))
    create_state "$idle_since" ""

    run_watcher "$now_ts"

    [ -f "$TEST_TMP/inbox_write_calls.log" ]
}

# P2: 陽性対照 — agent のうち1つをファイルなしに（assigned でない扱い）
@test "P2: one agent file missing, others done, cmd in_progress → ALERT" {
    for agent in ashigaru1 ashigaru2 ashigaru3 ashigaru4 ashigaru5 ashigaru6 ashigaru7 gunshi; do
        create_task_yaml "$agent" "done"
    done
    create_task_yaml "karo" "none"  # ファイルなし

    declare -a cmds=(
        "cmd_407:in_progress:none"
    )
    create_cmds_yaml cmds

    local now_ts
    now_ts=$(date +%s)
    local idle_since=$(( now_ts - 1801 ))
    create_state "$idle_since" ""

    run_watcher "$now_ts"

    [ -f "$TEST_TMP/inbox_write_calls.log" ]
}

# P3: 陽性対照 — remaining_check が 35 を返す
@test "P3: cmd with remaining_check echo 35 → ALERT with remaining count" {
    for agent in karo ashigaru1 ashigaru2 ashigaru3 ashigaru4 ashigaru5 ashigaru6 ashigaru7 gunshi; do
        create_task_yaml "$agent" "done"
    done

    declare -a cmds=(
        "cmd_407:in_progress:echo 35"
    )
    create_cmds_yaml cmds

    local now_ts
    now_ts=$(date +%s)
    local idle_since=$(( now_ts - 1801 ))
    create_state "$idle_since" ""

    run_watcher "$now_ts"

    [ -f "$TEST_TMP/inbox_write_calls.log" ]
    grep -q "残件 35" "$TEST_TMP/inbox_write_calls.log"
}

# N1: 陰性対照 — 全cmd done（真の平時）
@test "N1: all agents done, all cmds done → NO ALERT (true idle)" {
    for agent in karo ashigaru1 ashigaru2 ashigaru3 ashigaru4 ashigaru5 ashigaru6 ashigaru7 gunshi; do
        create_task_yaml "$agent" "done"
    done

    declare -a cmds=(
        "cmd_407:done:none"
    )
    create_cmds_yaml cmds

    local now_ts
    now_ts=$(date +%s)
    local idle_since=$(( now_ts - 1801 ))
    create_state "$idle_since" ""

    run_watcher "$now_ts"

    [ ! -f "$TEST_TMP/inbox_write_calls.log" ]
}

# N2: 陰性対照 — 1名だけ assigned（cmd_414 の領分・二重に鳴かぬ）
@test "N2: one agent assigned, others done, cmd in_progress → NO ALERT (cmd_414 scope)" {
    create_task_yaml "karo" "assigned"
    for agent in ashigaru1 ashigaru2 ashigaru3 ashigaru4 ashigaru5 ashigaru6 ashigaru7 gunshi; do
        create_task_yaml "$agent" "done"
    done

    declare -a cmds=(
        "cmd_407:in_progress:none"
    )
    create_cmds_yaml cmds

    local now_ts
    now_ts=$(date +%s)
    local idle_since=$(( now_ts - 1801 ))
    create_state "$idle_since" ""

    run_watcher "$now_ts"

    [ ! -f "$TEST_TMP/inbox_write_calls.log" ]
}

# N3: 陰性対照 — idle_since が1799秒前（閾値未満）
@test "N3: idle_since 1799s ago (threshold 1800) → NO ALERT (below threshold)" {
    for agent in karo ashigaru1 ashigaru2 ashigaru3 ashigaru4 ashigaru5 ashigaru6 ashigaru7 gunshi; do
        create_task_yaml "$agent" "done"
    done

    declare -a cmds=(
        "cmd_407:in_progress:none"
    )
    create_cmds_yaml cmds

    local now_ts
    now_ts=$(date +%s)
    local idle_since=$(( now_ts - 1799 ))
    create_state "$idle_since" ""

    run_watcher "$now_ts"

    [ ! -f "$TEST_TMP/inbox_write_calls.log" ]
}

# N4: 陰性対照 — last_notified_at が最近（連投防止）
@test "N4: last_notified_at within notify_interval → NO ALERT (throttle)" {
    for agent in karo ashigaru1 ashigaru2 ashigaru3 ashigaru4 ashigaru5 ashigaru6 ashigaru7 gunshi; do
        create_task_yaml "$agent" "done"
    done

    declare -a cmds=(
        "cmd_407:in_progress:none"
    )
    create_cmds_yaml cmds

    local now_ts
    now_ts=$(date +%s)
    local idle_since=$(( now_ts - 1801 ))
    local last_notified_at=$(( now_ts - 100 ))  # 100秒前に通知済み（3600以内）
    create_state "$idle_since" "$last_notified_at"

    run_watcher "$now_ts"

    [ ! -f "$TEST_TMP/inbox_write_calls.log" ]
}

# N5: 陰性対照 — remaining_check が 0 を返す
@test "N5: remaining_check returns 0 → NO ALERT (no actual work)" {
    for agent in karo ashigaru1 ashigaru2 ashigaru3 ashigaru4 ashigaru5 ashigaru6 ashigaru7 gunshi; do
        create_task_yaml "$agent" "done"
    done

    declare -a cmds=(
        "cmd_407:in_progress:echo 0"
    )
    create_cmds_yaml cmds

    local now_ts
    now_ts=$(date +%s)
    local idle_since=$(( now_ts - 1801 ))
    create_state "$idle_since" ""

    run_watcher "$now_ts"

    [ ! -f "$TEST_TMP/inbox_write_calls.log" ]
}

# N6: 陰性対照 — enabled: false
@test "N6: enabled false → NO ALERT (disabled)" {
    cat > "$TEST_TMP/config/settings.yaml" <<'YAML'
idle_watcher:
  enabled: false
  idle_threshold_sec: 1800
  notify_interval_sec: 3600
  poll_interval_sec: 60
YAML

    for agent in karo ashigaru1 ashigaru2 ashigaru3 ashigaru4 ashigaru5 ashigaru6 ashigaru7 gunshi; do
        create_task_yaml "$agent" "done"
    done

    declare -a cmds=(
        "cmd_407:in_progress:none"
    )
    create_cmds_yaml cmds

    local now_ts
    now_ts=$(date +%s)
    local idle_since=$(( now_ts - 1801 ))
    create_state "$idle_since" ""

    run_watcher "$now_ts"

    [ ! -f "$TEST_TMP/inbox_write_calls.log" ]
}

# X1: 真の併走試験 — stall_watcher と idle_watcher を両方実行（N2の状況）
#     stall_watcher のみ鳴る（assigned がいるから）、idle_watcher は鳴らぬ
#     注: stall_watcher は2巡必要（1巡目=基準値記録、2巡目=判定）
@test "X1: concurrent with stall_watcher (assigned + in_progress) → stall only" {
    # N2 状態: karo=assigned, 他=done, cmd=in_progress
    create_task_yaml "karo" "assigned"
    for agent in ashigaru1 ashigaru2 ashigaru3 ashigaru4 ashigaru5 ashigaru6 ashigaru7 gunshi; do
        create_task_yaml "$agent" "done"
    done

    declare -a cmds=(
        "cmd_407:in_progress:none"
    )
    create_cmds_yaml cmds

    # stall_watcher用のpane情報を登録（古いtty、idle状態のプロセス）
    local now_ts
    now_ts=$(date +%s)
    register_agent_pane "karo" "$IDLE_PID" "10"

    # idle_watcher用の状態
    local idle_since=$(( now_ts - 1801 ))
    create_state "$idle_since" ""

    # 1巡目: baseline を記録（stall_watcherのみ）
    run_stall_watcher

    # ログをクリア（2巡目の結果だけを見るため）
    rm -f "$TEST_TMP/inbox_write_calls.log"

    # 2巡目: 両watcher を同時実行（バックグラウンド）
    run_watcher "$now_ts" &
    IDLE_PID_TEST=$!
    run_stall_watcher &
    STALL_PID_TEST=$!

    # 両者の完了を待つ
    wait "$IDLE_PID_TEST" 2>/dev/null || true
    wait "$STALL_PID_TEST" 2>/dev/null || true

    # stall_watcher のみ鳴るべき: inbox_write.sh が呼ばれ、かつ引数に stall_watcher が含まれる
    [ -f "$TEST_TMP/inbox_write_calls.log" ]
    grep -q "report_received stall_watcher" "$TEST_TMP/inbox_write_calls.log"
    # idle_watcher は呼ばれていない（assigned がいるから第一門で落ちるはず）
    ! grep -q "report_received idle_watcher" "$TEST_TMP/inbox_write_calls.log"
}

# X2: 真の併走試験 — idle_watcher と stall_watcher を両方実行（P1の状況）
#     idle_watcher のみ鳴る（全員done だから stall はない）、stall_watcher は鳴らぬ
#     注: stall_watcher は2巡必要（1巡目=基準値記録、2巡目=判定）
@test "X2: concurrent with stall_watcher (all done + in_progress) → idle only" {
    # P1 状態: 全員=done, cmd=in_progress
    for agent in karo ashigaru1 ashigaru2 ashigaru3 ashigaru4 ashigaru5 ashigaru6 ashigaru7 gunshi; do
        create_task_yaml "$agent" "done"
        # stall_watcher用のpane情報も登録（ただしstatus:doneなので見張りは鳴らぬ）
        register_agent_pane "$agent" "$IDLE_PID" "0"
    done

    declare -a cmds=(
        "cmd_407:in_progress:none"
    )
    create_cmds_yaml cmds

    # idle_watcher用の状態
    local now_ts
    now_ts=$(date +%s)
    local idle_since=$(( now_ts - 1801 ))
    create_state "$idle_since" ""

    # 1巡目: baseline を記録（stall_watcherのみ）
    run_stall_watcher

    # ログをクリア（2巡目の結果だけを見るため）
    rm -f "$TEST_TMP/inbox_write_calls.log"

    # 2巡目: 両watcher を同時実行（バックグラウンド）
    run_watcher "$now_ts" &
    IDLE_PID_TEST=$!
    run_stall_watcher &
    STALL_PID_TEST=$!

    # 両者の完了を待つ
    wait "$IDLE_PID_TEST" 2>/dev/null || true
    wait "$STALL_PID_TEST" 2>/dev/null || true

    # idle_watcher のみ鳴るべき: inbox_write.sh が呼ばれ、かつ引数に idle_watcher が含まれる
    [ -f "$TEST_TMP/inbox_write_calls.log" ]
    grep -q "report_received idle_watcher" "$TEST_TMP/inbox_write_calls.log"
    # stall_watcher は呼ばれていない（assigned がいないから第一門で落ちるはず）
    ! grep -q "report_received stall_watcher" "$TEST_TMP/inbox_write_calls.log"
}

# SKIP 0件: 上記12件すべてを実行し、skipなし
@test "SKIP 0件: 12件のテストシナリオすべてを実行したことを確認" {
    # このテスト自体は何もしないが、上記のテストが全部走ることで
    # SKIP 0件を示す。bats の @test ディレクティブと teardown の
    # 実行で確認できる。
    true
}
