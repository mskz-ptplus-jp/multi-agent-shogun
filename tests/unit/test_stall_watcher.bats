#!/usr/bin/env bats
# test_stall_watcher.bats — stall_watcher.sh unit tests (cmd_414)
#
# 本番のqueue・本番のtmuxペインには一切触れぬ(scratchpad上の写し・
# 擬似paneで試験する、という申し送り通り)。tmuxはPATH差し替えの
# 擬似バイナリに置き換え、pane_tty/pane_pidを固定応答させる。
# pane_pidには実際のプロセス(idle= `sleep`, busy= 無出力の
# spin-loop)を割り当て、第四門(CPU増分)を実測ベースで検証する。
#
# テスト構成 (設計書§5の5-1〜5-5に対応。番号はT-STALL-xxx):
#   T-STALL-001 (5-1 陽性対照): assigned・未報告・pty古い・pane_pid休止
#                → 1巡目は基準値記録のみ・2巡目で実際に鳴る
#   T-STALL-002 (5-2 正常時)  : status: done → 鳴らぬ
#   T-STALL-003 (5-3a 長時間作業・出力あり): pty新しい → 鳴らぬ(第三門)
#   T-STALL-004 (5-3b 長時間作業・無出力): pty古いがCPU使用中の子あり
#                → 鳴らぬ(第四門)
#   T-STALL-005 (5-4 連投防止): 同一task_idでの再通知は抑止・
#                task_idが変われば即座に鳴る
#   T-STALL-006 (報告済みで第二門): assignedのままだがreportに
#                当該task_idのentryあり → 鳴らぬ
#   T-STALL-007 (enabled: false): 他の全条件が陽性対照と同一でも
#                enabled falseなら丸ごと鳴らぬ
#   T-STALL-008 (SKIP 0件): 本ファイルにbats skipを使わぬことの明示テスト
#
# 5-1と5-3を対で見よ、との申し送り通り、T-STALL-001とT-STALL-004を
# 対にして確認する。

PROJECT_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
WATCHER_SCRIPT="$PROJECT_ROOT/scripts/stall_watcher.sh"
source "$PROJECT_ROOT/lib/agent_registry.sh"

setup() {
    TEST_TMP="$(mktemp -d)"
    mkdir -p "$TEST_TMP/queue/tasks" "$TEST_TMP/queue/reports" "$TEST_TMP/config" \
             "$TEST_TMP/logs" "$TEST_TMP/scripts" "$TEST_TMP/fake_bin"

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
    # 実プロセスで用意する。tearddownで確実に殺す。
    sleep 1000 &
    IDLE_PID=$!
    bash -c 'while true; do :; done' &
    BUSY_PID=$!
}

teardown() {
    kill "$IDLE_PID" 2>/dev/null || true
    kill "$BUSY_PID" 2>/dev/null || true
    wait "$IDLE_PID" 2>/dev/null || true
    wait "$BUSY_PID" 2>/dev/null || true
    rm -rf "$TEST_TMP"
}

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

write_task_yaml() {
    local agent="$1" task_id="$2" status="$3"
    cat > "$TEST_TMP/queue/tasks/${agent}.yaml" << YAML
task:
  task_id: ${task_id}
  status: ${status}
YAML
}

write_settings() {
    local stall_thr="${1:-5}" notify_interval="${2:-999999}" busy_cpu="${3:-0.05}" enabled="${4:-true}"
    cat > "$TEST_TMP/config/settings.yaml" << YAML
stall_watcher:
  enabled: ${enabled}
  stall_threshold_sec: ${stall_thr}
  notify_interval_sec: ${notify_interval}
  poll_interval_sec: 60
  busy_cpu_sec_per_poll: ${busy_cpu}
  exclude_agents: [shogun]
YAML
}

run_watcher_once() {
    local agent="$1"
    PATH="$TEST_TMP/fake_bin:$PATH" \
    __STALL_WATCHER_SCRIPT_DIR="$TEST_TMP" \
    __STALL_WATCHER_STATE_FILE="$TEST_TMP/logs/state.json" \
    __STALL_WATCHER_SETTINGS_FILE="$TEST_TMP/config/settings.yaml" \
    __STALL_WATCHER_INBOX_WRITE="$TEST_TMP/scripts/inbox_write.sh" \
    __STALL_WATCHER_AGENT_LIST="$agent" \
    __STALL_WATCHER_ONCE=1 \
    run bash "$WATCHER_SCRIPT"
}

@test "T-STALL-001: positive control — assigned+unreported+quiet pty+idle child, notifies on 2nd poll" {
    write_settings 5 999999 0.05 true
    write_task_yaml ashigaru1 subtask_test001 assigned
    register_agent_pane ashigaru1 "$IDLE_PID" 100   # ptyは100秒静か(閾値5秒超)

    run_watcher_once ashigaru1
    [ "$status" -eq 0 ]
    [ ! -f "$TEST_TMP/inbox_write_calls.log" ]   # 1巡目: CPU基準値の記録のみ

    sleep 1.2   # 2巡目までの実経過(CPU増分比較のため)
    register_agent_pane ashigaru1 "$IDLE_PID" 100  # ptyは変わらず静かなまま
    run_watcher_once ashigaru1
    [ "$status" -eq 0 ]
    [ -f "$TEST_TMP/inbox_write_calls.log" ]
    grep -q "karo" "$TEST_TMP/inbox_write_calls.log"
    grep -q "subtask_test001" "$TEST_TMP/inbox_write_calls.log"
}

@test "T-STALL-002: normal — status done never notifies" {
    write_settings 5 999999 0.05 true
    write_task_yaml ashigaru2 subtask_test002 done
    register_agent_pane ashigaru2 "$IDLE_PID" 100

    run_watcher_once ashigaru2
    [ "$status" -eq 0 ]
    [ ! -f "$TEST_TMP/inbox_write_calls.log" ]

    sleep 1.2
    register_agent_pane ashigaru2 "$IDLE_PID" 100
    run_watcher_once ashigaru2
    [ "$status" -eq 0 ]
    [ ! -f "$TEST_TMP/inbox_write_calls.log" ]
}

@test "T-STALL-003: long legitimate work with fresh output — gate3 excludes, never notifies" {
    write_settings 5 999999 0.05 true
    write_task_yaml ashigaru3 subtask_test003 assigned
    register_agent_pane ashigaru3 "$IDLE_PID" 1   # ptyは1秒前(閾値5秒未満)

    run_watcher_once ashigaru3
    [ "$status" -eq 0 ]
    [ ! -f "$TEST_TMP/inbox_write_calls.log" ]

    sleep 1.2
    register_agent_pane ashigaru3 "$IDLE_PID" 1
    run_watcher_once ashigaru3
    [ "$status" -eq 0 ]
    [ ! -f "$TEST_TMP/inbox_write_calls.log" ]
}

@test "T-STALL-004: long silent external command (busy child, quiet pty) — gate4 suppresses" {
    write_settings 5 999999 0.05 true
    write_task_yaml ashigaru4 subtask_test004 assigned
    register_agent_pane ashigaru4 "$BUSY_PID" 100   # ptyは静かだが子はCPUを食っている

    run_watcher_once ashigaru4
    [ "$status" -eq 0 ]
    [ ! -f "$TEST_TMP/inbox_write_calls.log" ]

    sleep 1.2
    register_agent_pane ashigaru4 "$BUSY_PID" 100
    run_watcher_once ashigaru4
    [ "$status" -eq 0 ]
    [ ! -f "$TEST_TMP/inbox_write_calls.log" ]
}

@test "T-STALL-005: anti-spam — same task_id suppressed, different task_id notifies again" {
    write_settings 5 999999 0.05 true
    write_task_yaml ashigaru5 subtask_test005a assigned
    register_agent_pane ashigaru5 "$IDLE_PID" 100

    run_watcher_once ashigaru5   # baseline
    sleep 1.2
    register_agent_pane ashigaru5 "$IDLE_PID" 100
    run_watcher_once ashigaru5   # 1st notify
    [ -f "$TEST_TMP/inbox_write_calls.log" ]
    grep -q "subtask_test005a" "$TEST_TMP/inbox_write_calls.log"
    local first_count
    first_count=$(grep -c "ARGS:" "$TEST_TMP/inbox_write_calls.log")

    sleep 1.2
    register_agent_pane ashigaru5 "$IDLE_PID" 100
    run_watcher_once ashigaru5   # same task_id, within notify_interval_sec → suppressed
    local second_count
    second_count=$(grep -c "ARGS:" "$TEST_TMP/inbox_write_calls.log")
    [ "$second_count" -eq "$first_count" ]

    # task_idが変わった(新たな滞り) → 即座に鳴ってよい
    write_task_yaml ashigaru5 subtask_test005b assigned
    register_agent_pane ashigaru5 "$IDLE_PID" 100
    run_watcher_once ashigaru5   # baseline for new task_id
    sleep 1.2
    register_agent_pane ashigaru5 "$IDLE_PID" 100
    run_watcher_once ashigaru5   # notifies for new task_id
    grep -q "subtask_test005b" "$TEST_TMP/inbox_write_calls.log"
}

@test "T-STALL-006: already reported (gate2) — never notifies despite quiet pty" {
    write_settings 5 999999 0.05 true
    write_task_yaml ashigaru6 subtask_test006 assigned
    cat > "$TEST_TMP/queue/reports/ashigaru6_report.yaml" << YAML
task_id: subtask_test006
status: done
YAML
    register_agent_pane ashigaru6 "$IDLE_PID" 100

    run_watcher_once ashigaru6
    sleep 1.2
    register_agent_pane ashigaru6 "$IDLE_PID" 100
    run_watcher_once ashigaru6
    [ "$status" -eq 0 ]
    [ ! -f "$TEST_TMP/inbox_write_calls.log" ]
}

@test "T-STALL-007: enabled=false disables the whole watcher (kill switch)" {
    write_settings 5 999999 0.05 false
    write_task_yaml ashigaru7 subtask_test007 assigned
    register_agent_pane ashigaru7 "$IDLE_PID" 100

    run_watcher_once ashigaru7
    sleep 1.2
    register_agent_pane ashigaru7 "$IDLE_PID" 100
    run_watcher_once ashigaru7
    [ "$status" -eq 0 ]
    [ ! -f "$TEST_TMP/inbox_write_calls.log" ]
}

@test "T-STALL-008: this test file uses no bats 'skip' anywhere (SKIP must be 0)" {
    ! grep -qE '^\s*skip\b' "$BATS_TEST_FILENAME"
}
