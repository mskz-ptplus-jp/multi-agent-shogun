#!/usr/bin/env bats
# test_restart_watchers.bats — restart_watchers.sh /proc ベース同定の陽性対照試験 (cmd_420)
#
# 軍師の設計(context/cmd420_restart_watchers_design.md §6)に基づく。
# 実killは一切行わぬ(D006)。試験自身が起こす無害な短命(sleep 8)プロセスのみを対象とし、
# 後始末も自然消滅を待つのみでkillは用いぬ。
# __RESTART_WATCHERS_TESTING=1 を立てて source することで、本体(STEP1/STEP2)を
# 実行させず内部の同定関数のみを直接叩く(restart_watchers.sh側の穴を利用)。
#
# テスト構成:
#   T-2: 相対パスで起動したwatcherを狭い網(_narrow_net_script)が拾えるか
#        (本件=cmd_420の直接原因の回帰試験)
#   T-4: 何も起こしておらぬ時、_stop_matching が「該当プロセスなし」を正しく出すか
#        (偽陽性が無いことの確認)
#   T-5: inbox_watcher.shを*引数として持つだけ*のbashを狭い網が拾わぬか
#        (cmd_420続き・軍師の実測で発見された誤検出の回帰試験)
#   SKIP 0件の明示

PROJECT_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
RESTART_SCRIPT="$PROJECT_ROOT/scripts/restart_watchers.sh"

@test "T-2: 相対パスで起動したwatcherを狭い網(_narrow_net_script)が拾う(cmd_420回帰試験)" {
    run bash -c '
        set -uo pipefail
        cd "'"$PROJECT_ROOT"'" || exit 1
        export __RESTART_WATCHERS_TESTING=1
        source "'"$RESTART_SCRIPT"'"

        # watcher_supervisor.sh の実際の起こし方(相対パス)を模す
        bash tests/fixtures/fake_inbox_watcher.sh &
        started_pid=$!
        sleep 0.3

        echo "STARTED_PID=${started_pid}"
        _narrow_net_script "fake_inbox_watcher.sh"
    '
    [ "$status" -eq 0 ]

    started_pid=""
    while IFS= read -r line; do
        case "$line" in
            STARTED_PID=*) started_pid="${line#STARTED_PID=}" ;;
        esac
    done <<< "$output"

    [ -n "$started_pid" ]
    echo "$output" | grep -qx "$started_pid"
}

@test "T-2b: 絶対パスで起動したwatcherも狭い網(_narrow_net_script)が拾う(回帰なきことの確認)" {
    run bash -c '
        set -uo pipefail
        cd "'"$PROJECT_ROOT"'" || exit 1
        export __RESTART_WATCHERS_TESTING=1
        source "'"$RESTART_SCRIPT"'"

        bash "'"$PROJECT_ROOT"'/tests/fixtures/fake_inbox_watcher.sh" &
        started_pid=$!
        sleep 0.3

        echo "STARTED_PID=${started_pid}"
        _narrow_net_script "fake_inbox_watcher.sh"
    '
    [ "$status" -eq 0 ]

    started_pid=""
    while IFS= read -r line; do
        case "$line" in
            STARTED_PID=*) started_pid="${line#STARTED_PID=}" ;;
        esac
    done <<< "$output"

    [ -n "$started_pid" ]
    echo "$output" | grep -qx "$started_pid"
}

@test "T-6: stall_watcher.shを狭い網(_narrow_net_script)が拾う(cmd_420続き是正§4-2-1回帰試験)" {
    run bash -c '
        set -uo pipefail
        cd "'"$PROJECT_ROOT"'" || exit 1
        export __RESTART_WATCHERS_TESTING=1
        source "'"$RESTART_SCRIPT"'"

        bash tests/fixtures/stall_watcher.sh &
        started_pid=$!
        sleep 0.3

        echo "STARTED_PID=${started_pid}"
        _narrow_net_script "stall_watcher.sh"
    '
    [ "$status" -eq 0 ]

    started_pid=""
    while IFS= read -r line; do
        case "$line" in
            STARTED_PID=*) started_pid="${line#STARTED_PID=}" ;;
        esac
    done <<< "$output"

    [ -n "$started_pid" ]
    echo "$output" | grep -qx "$started_pid"
}

@test "T-7: idle_watcher.shを狭い網(_narrow_net_script)が拾う(cmd_420続き是正§4-2-1回帰試験)" {
    run bash -c '
        set -uo pipefail
        cd "'"$PROJECT_ROOT"'" || exit 1
        export __RESTART_WATCHERS_TESTING=1
        source "'"$RESTART_SCRIPT"'"

        bash tests/fixtures/idle_watcher.sh &
        started_pid=$!
        sleep 0.3

        echo "STARTED_PID=${started_pid}"
        _narrow_net_script "idle_watcher.sh"
    '
    [ "$status" -eq 0 ]

    started_pid=""
    while IFS= read -r line; do
        case "$line" in
            STARTED_PID=*) started_pid="${line#STARTED_PID=}" ;;
        esac
    done <<< "$output"

    [ -n "$started_pid" ]
    echo "$output" | grep -qx "$started_pid"
}

@test "T-4: 何も起こしておらぬ時、_stop_matching は「該当プロセスなし」を出す(偽陽性なし)" {
    run bash -c '
        set -uo pipefail
        cd "'"$PROJECT_ROOT"'" || exit 1
        export __RESTART_WATCHERS_TESTING=1
        source "'"$RESTART_SCRIPT"'"

        DRY_RUN=1
        _STOP_DETECTION_FAILURE=0
        _STOP_SURVIVORS=0
        _stop_matching "未起動fixture" _narrow_net_script "fake_inbox_watcher_never_started.sh"
    '
    [ "$status" -eq 0 ]
    [[ "$output" == *"該当プロセスなし"* ]]
    [[ "$output" != *"検出漏れ"* ]]
}

@test "T-5: inbox_watcher.shを引数として持つだけのbashを狭い網が拾わぬ(cmd_420続き回帰試験)" {
    run bash -c '
        set -uo pipefail
        cd "'"$PROJECT_ROOT"'" || exit 1
        export __RESTART_WATCHERS_TESTING=1
        source "'"$RESTART_SCRIPT"'"

        # 囮: 中身はsleepに過ぎぬが、argvの要素として"scripts/inbox_watcher.sh"を
        # "引数として"持つだけ(bash -cの構文検査/引数渡しの穴を突く形)。
        # ";  :" が無いと bash が sleep へ直に置き換わり(tail call最適化)、
        # 囮のargvが失われてしまう点に注意。
        bash -c "sleep 12; :" scripts/inbox_watcher.sh &
        decoy_pid=$!
        sleep 0.3

        echo "DECOY_PID=${decoy_pid}"
        _narrow_net_script "inbox_watcher.sh"
    '
    [ "$status" -eq 0 ]

    decoy_pid=""
    while IFS= read -r line; do
        case "$line" in
            DECOY_PID=*) decoy_pid="${line#DECOY_PID=}" ;;
        esac
    done <<< "$output"

    [ -n "$decoy_pid" ]
    ! (echo "$output" | grep -qx "$decoy_pid")
}

@test "SKIP 0件: 本ファイルにbats skipを使わぬことの明示" {
    run bash -c "grep -c '^[[:space:]]*skip' '$BATS_TEST_FILENAME' || true"
    [ "$status" -eq 0 ]
    [ "$output" -eq 0 ]
}
