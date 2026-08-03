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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$SCRIPT_DIR"

source "$SCRIPT_DIR/lib/agent_registry.sh"
source "$SCRIPT_DIR/lib/watcher_lock.sh"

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
    nohup bash scripts/inbox_watcher.sh "$agent" "$pane" "$cli" >> "$log_file" 2>&1 &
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
    nohup bash "$SCRIPT_DIR/scripts/stall_watcher.sh" >> "$SCRIPT_DIR/logs/stall_watcher.log" 2>&1 &
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [START] stall_watcher launch attempted PID=$! (self-excludes via flock if already alive)" >&2
}

# ─── cmd_415 §2-2: 重複見張りの検知(知らせるのみ・止めぬ・D006) ───
# flockの仕掛けそのものが重複を生まぬはずだが、「生まれぬはず」を信じ切らず、
# 安全網として実プロセス数を数える。他クローンを巻き込まぬため、pgrepの
# 命中に加えて /proc/{pid}/cwd が本プロジェクトの絶対パスと一致するものだけを
# 数える(argvが相対パスで記録される場合があり、文字列一致だけでは他クローン
# を巻き込みうるため。cwdはプロセスの実際の起点であり、記法の揺れに依らぬ)。
DUP_CHECK_INTERVAL_TICKS="${DUP_CHECK_INTERVAL_TICKS:-12}"  # 5秒巡回×12 ≈ 60秒に1回
DUP_NOTIFY_COOLDOWN_SEC="${DUP_NOTIFY_COOLDOWN_SEC:-1800}"  # 連投防止: 30分

count_project_inbox_watchers() {
    local agent="$1"
    local cnt=0
    local pid cwd
    while IFS= read -r pid; do
        [ -z "$pid" ] && continue
        cwd=$(readlink -f "/proc/${pid}/cwd" 2>/dev/null || echo "")
        [ "$cwd" = "$SCRIPT_DIR" ] && cnt=$((cnt + 1))
    done < <(pgrep -f "inbox_watcher.sh ${agent} " 2>/dev/null)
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
    _tick=$((_tick + 1))
    if [ "$((_tick % DUP_CHECK_INTERVAL_TICKS))" -eq 0 ]; then
        check_watcher_duplicates || true
    fi
    sleep 5
done
