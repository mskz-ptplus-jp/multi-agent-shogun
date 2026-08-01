#!/usr/bin/env bash
# scripts/restart_watchers.sh — inbox_watcher（全エージェント分）の停止＋再起動のみを行う
#
# cmd_390 G1裁定・案B（家老指示により必須成果物へ格上げ・2026-08-01。軍師の追加具申を反映）:
#   本スクリプトは tmux コマンドを一切実行しない（read-only照会も含め不使用）。
#   足軽の至急報告（shutsujin_departure.sh STEP1が固定セッション名で
#   `tmux kill-session -t multiagent`/`-t shogun` を無条件実行し、稼働中の全軍セッションを
#   道連れに落としうる）を受け、tmux操作そのものを本スクリプトから完全排除した。
#
# なぜ必要か: inotifywait はファイル単位で監視するため、queue/inbox がリンク→実体
# ディレクトリ（またはその逆）へ切り替わると旧inodeへの監視は無効化される（cmd390設計書0-4）。
# 生きた通信路の切替（段階5）ではフルスクリプト再実行（案A）は使用禁止（G1改訂）であり、
# 本スクリプトが watcher のみの再起動手段となる。新規クローンの初回セットアップでは
# 従来どおり shutsujin_departure.sh のフル実行で問題ない（稼働中セッションが無いため）。
#
# 軍師の追加具申4点（必須要件）:
#   1. tmux操作を一切含まぬこと（kill-session/kill-server/kill-pane/show-options等いずれも不可）
#   2. 停止対象を inbox_watcher.sh と inotifywait のみに厳密限定（狭いpkillパターン）
#   3. 停止前に対象PIDを列挙してログへ残すこと
#   4. 冪等であること（watcherが既に停止していても正常終了）
#
# Usage:
#   bash scripts/restart_watchers.sh              # 全エージェント（将軍・家老・足軽N名・軍師）
#   bash scripts/restart_watchers.sh karo gunshi   # 指定エージェントのみ
#
# 環境変数:
#   PANE_BASE_INDEX  tmuxのpane-base-index（既定0）。本スクリプトはtmuxに問い合わせないため、
#                     pane-base-index を 0 以外に設定している環境では明示的に指定すること。
#                     例: PANE_BASE_INDEX=1 bash scripts/restart_watchers.sh
#
# 安全上の注記:
#   - pkill 対象は「inbox_watcher.sh」「inotifywait」「fswatch」の3種のみとし、
#     いずれも本クローン（$SCRIPT_DIR の絶対パス）を含むコマンドラインに厳密に絞り込む。
#     同一ホスト上の他クローンの watcher プロセスを巻き込まぬための必須の絞り込みである
#     （cmd390設計書0-4: 同一ホストに10クローンが現存）。
#   - 停止前に対象PIDをログへ列挙してから kill する（何を落としたかの証跡を残す）。
#   - CLI種別は tmux pane オプションではなく config/settings.yaml から静的に取得する
#     （lib/cli_adapter.sh の get_cli_type）。
#   - 本スクリプトは tmux コマンドを一切実行しない。pane の実在確認も行わない
#     （tmux list-panes すら使わない）。存在しない pane を渡された場合、
#     inbox_watcher.sh 自体のnudge送信（tmux send-keys）が失敗するのみで無害。

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$SCRIPT_DIR"

log_info() { echo -e "\033[1;33m【報】\033[0m $1"; }
log_success() { echo -e "\033[1;32m【成】\033[0m $1"; }
log_warn() { echo -e "\033[1;31m【警】\033[0m $1"; }

if [ -f "$SCRIPT_DIR/lib/cli_adapter.sh" ]; then
    # shellcheck source=/dev/null
    source "$SCRIPT_DIR/lib/cli_adapter.sh"
    CLI_ADAPTER_LOADED=true
else
    CLI_ADAPTER_LOADED=false
fi

if [ "$CLI_ADAPTER_LOADED" = true ]; then
    _ASHIGARU_IDS_STR=$(get_ashigaru_ids)
else
    _ASHIGARU_IDS_STR="ashigaru1 ashigaru2 ashigaru3 ashigaru4 ashigaru5 ashigaru6 ashigaru7"
fi
_ASHIGARU_COUNT=$(echo "$_ASHIGARU_IDS_STR" | wc -w | tr -d ' ')
ALL_AGENTS="shogun karo $_ASHIGARU_IDS_STR gunshi"
PANE_BASE="${PANE_BASE_INDEX:-0}"

if [ "$#" -gt 0 ]; then
    TARGET_AGENTS="$*"
else
    TARGET_AGENTS="$ALL_AGENTS"
fi

# 未知のagent_idは無視（誤操作防止）
_valid_targets=""
for a in $TARGET_AGENTS; do
    case " $ALL_AGENTS " in
        *" $a "*) _valid_targets="$_valid_targets $a" ;;
        *) log_warn "未知のagent_id: $a （無視します）" ;;
    esac
done
TARGET_AGENTS="$_valid_targets"

if [ -z "$(echo "$TARGET_AGENTS" | tr -d ' ')" ]; then
    log_warn "対象エージェントがありません。終了します。"
    exit 1
fi

# agent_id → pane target（shutsujin_departure.sh STEP 6.6 と同一の対応関係。
# tmuxには問い合わせず、PANE_BASE_INDEX（既定0）から純粋に算出する）
_pane_target_for() {
    local agent="$1" i=1 a
    case "$agent" in
        shogun) printf 'shogun:main'; return ;;
        karo)   printf 'multiagent:agents.%s' "$PANE_BASE"; return ;;
        gunshi) printf 'multiagent:agents.%s' "$((PANE_BASE + _ASHIGARU_COUNT + 1))"; return ;;
    esac
    for a in $_ASHIGARU_IDS_STR; do
        if [ "$a" = "$agent" ]; then
            printf 'multiagent:agents.%s' "$((PANE_BASE + i))"
            return
        fi
        i=$((i + 1))
    done
}

# 対象PIDを列挙してログに残し、あれば停止する（要件2:狭いパターン／3:PID証跡／4:冪等）
_stop_matching() {
    local label="$1" pattern="$2" pids=""
    pids="$(pgrep -f -- "$pattern" 2>/dev/null || true)"
    if [ -z "$pids" ]; then
        log_info "  └─ ${label}: 該当プロセスなし"
        return 0
    fi
    log_info "  └─ ${label}: 停止対象PID = $(echo "$pids" | tr '\n' ' ')"
    # shellcheck disable=SC2086
    kill $pids 2>/dev/null || true
}

log_info "STEP 1: 本クローン（$SCRIPT_DIR）配下のwatcherプロセスを終了..."
_stop_matching "inbox_watcher.sh" "bash ${SCRIPT_DIR}/scripts/inbox_watcher.sh"
_stop_matching "inotifywait"      "inotifywait.*${SCRIPT_DIR}/queue/inbox"
_stop_matching "fswatch"          "fswatch.*${SCRIPT_DIR}/queue/inbox"
sleep 1

log_info "STEP 2: 対象エージェントのwatcherを再起動..."
mkdir -p "$SCRIPT_DIR/logs"
restarted=0
for agent in $TARGET_AGENTS; do
    pane="$(_pane_target_for "$agent")"
    if [ -z "$pane" ]; then
        log_warn "  └─ ${agent}: pane特定不能のためスキップ"
        continue
    fi
    if [ "$CLI_ADAPTER_LOADED" = true ]; then
        cli="$(get_cli_type "$agent")"
    else
        cli="claude"
    fi
    [ -f "$SCRIPT_DIR/queue/inbox/${agent}.yaml" ] || echo "messages:" > "$SCRIPT_DIR/queue/inbox/${agent}.yaml"
    if [ "$agent" = "shogun" ]; then
        nohup env ASW_DISABLE_ESCALATION=1 ASW_PROCESS_TIMEOUT=0 ASW_DISABLE_NORMAL_NUDGE=0 \
            bash "$SCRIPT_DIR/scripts/inbox_watcher.sh" "$agent" "$pane" "$cli" \
            >> "$SCRIPT_DIR/logs/inbox_watcher_${agent}.log" 2>&1 &
    else
        nohup bash "$SCRIPT_DIR/scripts/inbox_watcher.sh" "$agent" "$pane" "$cli" \
            >> "$SCRIPT_DIR/logs/inbox_watcher_${agent}.log" 2>&1 &
    fi
    disown
    log_success "  └─ ${agent}（${cli}） watcher再起動 → pane ${pane}"
    restarted=$((restarted + 1))
done

log_success "watcher再起動完了（${restarted}エージェント分）。tmuxコマンドは一切実行していません。"
