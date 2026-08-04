#!/usr/bin/env bash
set -euo pipefail

# Keep inbox watchers alive in a persistent tmux-hosted shell.
# This script is designed to run forever.
#
# cmd_415: 同一性の判定は run/watchers/{agent}.lock の flock のみに拠る。
# pane文字列やpgrepでの「既に居るか」判定は、pane表記の揺れ(絶対/相対パス、
# main/main.0)によって同じ見張りを別物と見誤る事故の当人であったため、
# 起動の可否判断には一切用いぬ(context/cmd415_watcher_dedup_design.md §1)。
#
# 正しさの根拠は inbox_watcher.sh / stall_watcher.sh 自身の flock にある
# ——確かめてから起こすまでの隙間が無く、二重に起こしても子が自ら退く
# (冪等性が仕掛けとして保証される)。ここでの watcher_lock_is_held は
# 「無駄なforkを避ける早見」にすぎず、万一その早見が競合で外れても
# (「居ない」と見えたのに実は居た)、起こる害は「すぐ死ぬ子が一つ生まれる」
# だけであり実害は無い(設計書§2-1の費用評価と同じ理屈)。
#
# 数えて*検める*時も同じである。`pgrep -f`は観測者自身の
# コマンド行を数えてしまう(2026-08-04、将軍・軍師が同日に
# この罠へ落ちた実例あり)。正しくは`/proc/{pid}/cmdline`を読み、
# argvの要素として当該スクリプトを持ち、かつcwdが本リポジトリ
# であるものだけを数えよ。

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$SCRIPT_DIR"

source "$SCRIPT_DIR/lib/agent_registry.sh"
source "$SCRIPT_DIR/lib/watcher_lock.sh"

# ─── 鍵が先、仕事は後 (cmd_415)。本プロセス自身も自己排他の対象とする ───
if ! watcher_lock_acquire "watcher_supervisor"; then
    echo "[$(date '+%F %T')] [SKIP] watcher_supervisor は既に走っておる。退く。" >&2
    exit 0
fi

mkdir -p logs queue/inbox run/watchers

get_multiagent_pane_base() {
    if [ -n "${SHOGUN_PANE_BASE:-}" ]; then
        echo "$SHOGUN_PANE_BASE"
        return 0
    fi
    tmux show-options -gv pane-base-index 2>/dev/null || echo 0
}

ensure_inbox_file() {
    local agent="$1"
    if [ ! -f "queue/inbox/${agent}.yaml" ]; then
        printf 'messages: []\n' > "queue/inbox/${agent}.yaml"
    fi
}

pane_exists() {
    local pane="$1"
    tmux list-panes -a -F "#{session_name}:#{window_name}.#{pane_index}" 2>/dev/null | grep -qx "$pane"
}

start_watcher_if_missing() {
    local agent="$1"
    local pane="$2"
    local log_file="$3"
    local cli

    ensure_inbox_file "$agent"
    if ! pane_exists "$pane"; then
        return 0
    fi

    if watcher_lock_is_held "$agent"; then
        return 0
    fi

    cli=$(tmux show-options -p -t "$pane" -v @agent_cli 2>/dev/null || echo "codex")
    nohup bash scripts/inbox_watcher.sh "$agent" "$pane" "$cli" >> "$log_file" 2>&1 {WATCHER_LOCK_FD}>&- &
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [START] inbox_watcher launch attempted for ${agent} pane=${pane} PID=$! (self-excludes via flock if a watcher for this agent is already alive)" >&2
}

watcher_specs() {
    local pane_base
    local agent
    pane_base=$(get_multiagent_pane_base)

    while IFS= read -r agent; do
        [ -z "$agent" ] && continue
        local pane
        if ! pane=$(agent_registry_pane_for_agent "$agent" "$pane_base"); then
            continue
        fi
        printf '%s\t%s\tlogs/inbox_watcher_%s.log\n' "$agent" "$pane" "$agent"
    done < <(agent_registry_agents)
}

start_all_watchers() {
    local agent pane log_file
    while IFS=$'\t' read -r agent pane log_file; do
        start_watcher_if_missing "$agent" "$pane" "$log_file"
    done < <(watcher_specs)
}

# cmd_414: 滞り見張り。inbox_watcher.shと違い agent 単位ではなく単一の
# 常駐プロセスゆえ、pane単位の start_watcher_if_missing とは別扱いとする。
start_stall_watcher_if_missing() {
    if watcher_lock_is_held "stall_watcher"; then
        return 0
    fi
    nohup bash "$SCRIPT_DIR/scripts/stall_watcher.sh" >> "$SCRIPT_DIR/logs/stall_watcher.log" 2>&1 {WATCHER_LOCK_FD}>&- &
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [START] stall_watcher launch attempted PID=$! (self-excludes via flock if already alive)" >&2
}

# cmd_417: 全軍手空き空転見張り。stall_watcher と同じく agent 単位ではなく
# 単一の常駐プロセス。起動の可否判断は watcher_lock_is_held による早見(cmd_415)。
# ──【注】主ループから呼ぶ(178行目)。起動そのものはD006に
# 当たらぬ(何も落とさぬゆえ)。ただし本呼び出しが効くのは、
# 殿が watcher_supervisor を上げ直された時からである(OBS-2)。
# 上げ直しはプロセスを落とす操作を含むゆえ、殿の御手による。
start_idle_watcher_if_missing() {
    if watcher_lock_is_held "idle_watcher"; then
        return 0
    fi
    nohup bash "$SCRIPT_DIR/scripts/idle_watcher.sh" >> "$SCRIPT_DIR/logs/idle_watcher.log" 2>&1 {WATCHER_LOCK_FD}>&- &
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [START] idle_watcher launch attempted PID=$! (self-excludes via flock if already alive)" >&2
}

# ─── cmd_415 §2-2: 重複見張りの検知(知らせるのみ・止めぬ・D006) ───
# flockの仕掛けそのものが重複を生まぬはずだが、「生まれぬはず」を信じ切らず、
# 安全網として実プロセス数を数える。他クローンを巻き込まぬため、/proc/{pid}/cmdline
# のargv要素を直接照合し、かつ /proc/{pid}/cwd が本プロジェクトの絶対パスと
# 一致するものだけを数える(pgrep -fは観測者自身のコマンド行まで拾う罠が
# あるため用いぬ。cmd_417実装直後に家老が実例で発見・是正した。詳細は
# count_project_inbox_watchers関数のコメントを見よ)。
DUP_CHECK_INTERVAL_TICKS="${DUP_CHECK_INTERVAL_TICKS:-12}"  # 5秒巡回×12 ≈ 60秒に1回
DUP_NOTIFY_COOLDOWN_SEC="${DUP_NOTIFY_COOLDOWN_SEC:-1800}"  # 連投防止: 30分

# cmd_417の重複検知自体がpgrep -fの罠に落ちた実例(2026-08-04、家老が発見・
# 検証済み)を受け、pgrep -fによる文字列一致をやめ、/proc/*/cmdlineの
# argv要素を直接照合する形へ改めた(context/cmd420_restart_watchers_design.md
# §3-2と同じ考え方: (a) argv[0]のbasenameがbash/sh/dash、(b) いずれかの
# argv要素のbasenameがinbox_watcher.shに一致し、その直後の要素がagent名と
# 完全一致、(c) cwdがSCRIPT_DIRに一致——の三条件をすべて満たすものだけを数える)。
count_project_inbox_watchers() {
    local agent="$1"
    local cnt=0
    local cmdline_file pid interp arg_basename found_script found_agent i cwd
    local args
    for cmdline_file in /proc/[0-9]*/cmdline; do
        [ -r "$cmdline_file" ] || continue
        pid="${cmdline_file#/proc/}"
        pid="${pid%/cmdline}"

        args=()
        while IFS= read -r -d '' arg; do
            args+=("$arg")
        done < "$cmdline_file"
        [ "${#args[@]}" -lt 3 ] && continue

        interp=$(basename -- "${args[0]}")
        case "$interp" in
            bash|sh|dash) ;;
            *) continue ;;
        esac

        found_script=0
        found_agent=0
        for ((i = 1; i < ${#args[@]}; i++)); do
            arg_basename=$(basename -- "${args[$i]}" 2>/dev/null || echo "")
            if [ "$arg_basename" = "inbox_watcher.sh" ]; then
                found_script=1
                if [ "$((i + 1))" -lt "${#args[@]}" ] && [ "${args[$((i + 1))]}" = "$agent" ]; then
                    found_agent=1
                fi
                break
            fi
        done
        [ "$found_script" -eq 1 ] && [ "$found_agent" -eq 1 ] || continue

        cwd=$(readlink -f "/proc/${pid}/cwd" 2>/dev/null || echo "")
        [ "$cwd" = "$SCRIPT_DIR" ] && cnt=$((cnt + 1))
    done
    echo "$cnt"
}

notify_karo_duplicate() {
    local agent="$1" count="$2"
    local body_file
    body_file="$(mktemp "${TMPDIR:-/tmp}/watcher_supervisor_dup_${agent}_XXXXXX.txt")"
    cat > "$body_file" <<EOF
【見張りの重複疑い】${agent} の inbox_watcher プロセスが ${count} 件、
本プロジェクト配下(${SCRIPT_DIR})で生きておる。

flockによる自己排他制御(cmd_415)が効いておるはずの場面で複数生きて
おるということは、鍵の仕掛けを経ぬ起動があった可能性がある。
プロセスを終了する操作は一切行わぬ(D006)。tmux capture-pane等でのご確認
とご判断をお願いしたい。
EOF
    bash "$SCRIPT_DIR/scripts/inbox_write.sh" karo --body-file "$body_file" report_received watcher_supervisor
    rm -f "$body_file"
}

check_watcher_duplicates() {
    local dup_state_dir="$SCRIPT_DIR/run/watchers"
    mkdir -p "$dup_state_dir"
    local now agent count marker last
    now=$(date +%s)
    while IFS= read -r agent; do
        [ -z "$agent" ] && continue
        count=$(count_project_inbox_watchers "$agent")
        if [ "$count" -gt 1 ]; then
            marker="${dup_state_dir}/_dup_notified_${agent}"
            last=0
            [ -f "$marker" ] && last=$(stat -c %Y "$marker" 2>/dev/null || echo 0)
            if [ "$((now - last))" -ge "$DUP_NOTIFY_COOLDOWN_SEC" ]; then
                notify_karo_duplicate "$agent" "$count"
                touch "$marker"
            fi
        fi
    done < <(agent_registry_multiagent_agents)
}

if [ "${1:-}" = "--print-watchers" ]; then
    watcher_specs
    exit 0
fi

_tick=0
while true; do
    start_all_watchers
    start_stall_watcher_if_missing
    start_idle_watcher_if_missing
    _tick=$((_tick + 1))
    if [ "$((_tick % DUP_CHECK_INTERVAL_TICKS))" -eq 0 ]; then
        check_watcher_duplicates || true
    fi
    sleep 5
done
