#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
# stop_hook_inbox.sh — Claude Code Stop Hook for inbox delivery
# ═══════════════════════════════════════════════════════════════
# When a Claude Code agent finishes its turn and is about to go idle,
# this hook:
#   1. Analyzes last_assistant_message to detect task completion/error
#   2. Auto-notifies karo via inbox_write (background, non-blocking)
#   3. Checks the agent's inbox for unread messages
#   4. If unread messages exist, BLOCKs the stop and feeds them back
#
# Usage: Registered as a Stop hook in .claude/settings.json
#   The hook receives JSON on stdin; outputs JSON to stdout.
#
# Environment:
#   TMUX_PANE — used to identify which agent is running
#   __STOP_HOOK_SCRIPT_DIR — override for testing (default: auto-detect)
#   __STOP_HOOK_AGENT_ID  — override for testing (default: from tmux)
# ═══════════════════════════════════════════════════════════════

set -euo pipefail

SCRIPT_DIR="${__STOP_HOOK_SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

# ─── Read stdin (hook input JSON) ───
INPUT=$(cat)

# ─── Identify agent ───
if [ -n "${__STOP_HOOK_AGENT_ID+x}" ]; then
    AGENT_ID="$__STOP_HOOK_AGENT_ID"
elif [ -n "${TMUX_PANE:-}" ]; then
    AGENT_ID=$(tmux display-message -t "$TMUX_PANE" -p '#{@agent_id}' 2>/dev/null || true)
else
    AGENT_ID=""
fi

# If we can't identify the agent, approve (exit 0 with no output = approve)
if [ -z "$AGENT_ID" ]; then
    exit 0
fi

# Shogun is the Lord's conversation pane — skip stop hook entirely
if [ "$AGENT_ID" = "shogun" ]; then
    exit 0
fi

# ─── Define inbox path early (used in multiple places below) ───
INBOX="$SCRIPT_DIR/queue/inbox/${AGENT_ID}.yaml"

# ─── Infinite loop prevention ───
# When stop_hook_active=true, the agent is already continuing from a
# previous Stop hook block. Allow it to stop this time to prevent loops.
STOP_HOOK_ACTIVE=$(echo "$INPUT" | python3 -c "import sys,json; print(json.load(sys.stdin).get('stop_hook_active', False))" 2>/dev/null || echo "False")
if [ "$STOP_HOOK_ACTIVE" = "True" ]; then
    # Agent is going idle (exit 0) regardless of unread count.
    # ALWAYS create the idle flag so inbox_watcher knows the agent is idle
    # and can send nudges. Previously, removing the flag here when unread > 0
    # caused a deadlock: agent idle but watcher thinks busy → no nudge → stuck.
    FLAG="${IDLE_FLAG_DIR:-/tmp}/shogun_idle_${AGENT_ID}"
    touch "$FLAG"
    # When stop_hook_active=True, the first block already delivered the inbox
    # message to the agent. Check if the agent processed it (UNREAD decreased).
    UNREAD_COUNT=$(grep -c 'read: false' "$INBOX" 2>/dev/null || true)
    if [ "${UNREAD_COUNT:-0}" -gt 0 ]; then
        # Agent did not process the inbox yet. EXIT 0 here to avoid:
        #   (a) 55s inotifywait → timeout → "Stop hook error occurred"
        #   (b) infinite block loop (block → active → block → ...)
        # inbox_watcher will re-deliver a fresh nudge via the idle flag.
        exit 0
    fi
    # UNREAD=0: agent processed its inbox. Wait for new incoming messages.
    # stop_hook_active=True 時も inotifywait 待機（連続処理ループ対応）
    # タイムアウト(55秒)でexit 0 → ループは有限回で終了
    WATCH_TARGETS_ACTIVE=("$INBOX")
    if [ "$AGENT_ID" = "shogun" ]; then
        WATCH_TARGETS_ACTIVE+=("$SCRIPT_DIR/dashboard.md")
    fi
    if command -v inotifywait &>/dev/null; then
        inotifywait -e close_write -e moved_to \
            --timeout 55 \
            "${WATCH_TARGETS_ACTIVE[@]}" 2>/dev/null || true
    fi
    UNREAD_COUNT=$(grep -c 'read: false' "$INBOX" 2>/dev/null || true)
    if [ "${UNREAD_COUNT:-0}" -eq 0 ]; then
        exit 0
    fi
    # New messages arrived during inotifywait → fall through to block
fi

# ─── Analyze last_assistant_message (v2.1.47+) ───
# Shogun skips karo notification (shogun doesn't report to karo)
# but still falls through to inbox check below.
LAST_MSG=$(echo "$INPUT" | python3 -c "import sys,json; print(json.load(sys.stdin).get('last_assistant_message', ''))" 2>/dev/null || echo "")

if [ -n "$LAST_MSG" ]; then
    NOTIFY_TYPE=""
    NOTIFY_CONTENT=""

    # Completion detection (日本語 + 英語)
    if echo "$LAST_MSG" | grep -qiE '任務完了|完了でござる|報告YAML.*更新|report.*updated|task completed|タスク完了'; then
        NOTIFY_TYPE="report_completed"
        NOTIFY_CONTENT="${AGENT_ID}、タスク完了。report確認されたし。"
    # Error detection (require verb+context to avoid false positives)
    elif echo "$LAST_MSG" | grep -qiE 'エラー.*中断|失敗.*中断|見つからない.*中断|abort|error.*abort|failed.*stop'; then
        NOTIFY_TYPE="error_report"
        NOTIFY_CONTENT="${AGENT_ID}、エラーで停止。確認されたし。"
    fi

    # Send notification to karo (background, non-blocking)
    # Shogun doesn't report to karo — skip notification
    if [ -n "$NOTIFY_TYPE" ] && [ "$AGENT_ID" != "shogun" ]; then
        bash "$SCRIPT_DIR/scripts/inbox_write.sh" karo \
            "$NOTIFY_CONTENT" \
            "$NOTIFY_TYPE" "$AGENT_ID" &
    fi
fi

# ─── Check inbox for unread messages ───
INBOX="$SCRIPT_DIR/queue/inbox/${AGENT_ID}.yaml"

if [ ! -f "$INBOX" ]; then
    exit 0
fi

# Count unread messages using grep (fast, no python dependency)
UNREAD_COUNT=$(grep -c 'read: false' "$INBOX" 2>/dev/null || true)

# ─── Karo stall detection (subtask_401b, QC401B-1/2で修正) ───
# karo限定: inboxに未読が無くても「待機の足軽がいる」かつ「未了(pending
# またはin_progress)のcmdがある」場合、応答終了をblockして配布漏れが
# 無いか検めさせる。未読メッセージがある場合はそちらの中身を返すのが
# 優先ゆえ、この検査はUNREAD_COUNT==0の場合に限り行う(QC401B-2: 未読
# チェックの後ろに置くことで、未読の中身が停滞理由に埋もれて消える
# 事故を防ぐ)。stop_hook_active=true の時は既存のinboxチェックと同じ
# 理屈で素通りさせる(無限ループ防止: 1回blockした後、karoが「本当に
# 配る仕事が無い」と判断して再度停止しようとした時にまでblockし続ける
# とデッドロックになる)。
if [ "$AGENT_ID" = "karo" ] && [ "$STOP_HOOK_ACTIVE" != "True" ] && [ "${UNREAD_COUNT:-0}" -eq 0 ]; then
    IDLE_ASHIGARU_COUNT=0
    for i in 1 2 3 4 5 6 7; do
        TASK_FILE="$SCRIPT_DIR/queue/tasks/ashigaru${i}.yaml"
        if [ ! -f "$TASK_FILE" ]; then
            IDLE_ASHIGARU_COUNT=$((IDLE_ASHIGARU_COUNT + 1))
        elif grep -qE '^[[:space:]]*status:[[:space:]]*done[[:space:]]*$' "$TASK_FILE" 2>/dev/null; then
            IDLE_ASHIGARU_COUNT=$((IDLE_ASHIGARU_COUNT + 1))
        fi
    done

    # QC401B-1: pendingだけでなくin_progressも「未了」として合算する。
    # 家老は着手と同時にin_progressへ移すため、pendingが0でも実際には
    # 未了のcmdが残っていることがほとんど(doneのみ除く)。
    UNFINISHED_CMD_COUNT=$(grep -cE '^[[:space:]]*status:[[:space:]]*(pending|in_progress)[[:space:]]*$' "$SCRIPT_DIR/queue/shogun_to_karo.yaml" 2>/dev/null || true)
    UNFINISHED_CMD_COUNT="${UNFINISHED_CMD_COUNT:-0}"

    if [ "$IDLE_ASHIGARU_COUNT" -gt 0 ] && [ "$UNFINISHED_CMD_COUNT" -gt 0 ]; then
        REASON="待機の足軽が${IDLE_ASHIGARU_COUNT}名おり、未了(pending/in_progress)のcmdが${UNFINISHED_CMD_COUNT}件残っておる。配れる仕事が無いか検めよ。無ければそのまま終えてよい"
        __STOP_HOOK_KARO_STALL_REASON="$REASON" python3 -c "
import json, os
print(json.dumps({'decision': 'block', 'reason': os.environ['__STOP_HOOK_KARO_STALL_REASON']}, ensure_ascii=False))
" 2>/dev/null || echo "{\"decision\":\"block\",\"reason\":\"${REASON}\"}"
        exit 0
    fi
fi

# ─── Own-status staleness check (subtask_407c49, karo以外の全agent対象) ───
# 実作業も報告(queue/reports/{agent}_report.yaml)も済んでいるのに、自分の
# queue/tasks/{agent}.yaml の status が assigned/in_progress のまま残ると、
# 家老側の集計(上のkaro stall detectionのIDLE_ASHIGARU_COUNT等)がこれを
# 「作業中」と誤認し、次の仕事が回らない(subtask_407c48の根本原因)。
# 報告済み(該当task_idかつstatus: doneのentryがreportに在る)なのにstatus
# が古いままの時に限りblockする。まだ報告していない通常の作業途中では
# 鳴らさない(status未検出・報告未検出ならOWN_STALE_TASK_IDは空のまま)。
if [ "$AGENT_ID" != "karo" ] && [ "$STOP_HOOK_ACTIVE" != "True" ]; then
    OWN_TASK_FILE="$SCRIPT_DIR/queue/tasks/${AGENT_ID}.yaml"
    OWN_REPORT_FILE="$SCRIPT_DIR/queue/reports/${AGENT_ID}_report.yaml"
    if [ -f "$OWN_TASK_FILE" ] && [ -f "$OWN_REPORT_FILE" ]; then
        OWN_STALE_TASK_ID=$(__STOP_HOOK_OWN_TASK_FILE="$OWN_TASK_FILE" __STOP_HOOK_OWN_REPORT_FILE="$OWN_REPORT_FILE" python3 -c "
import os, yaml

task_file = os.environ['__STOP_HOOK_OWN_TASK_FILE']
report_file = os.environ['__STOP_HOOK_OWN_REPORT_FILE']

try:
    with open(task_file, 'r') as f:
        task_data = yaml.safe_load(f)
    task = (task_data or {}).get('task', {}) or {}
    task_id = task.get('task_id')
    status = task.get('status')
except Exception:
    task_id, status = None, None

if not task_id or status not in ('assigned', 'in_progress'):
    print('')
else:
    reported_done = False
    try:
        with open(report_file, 'r') as f:
            docs = list(yaml.safe_load_all(f))
        for doc in docs:
            if isinstance(doc, dict) and doc.get('task_id') == task_id and doc.get('status') == 'done':
                reported_done = True
                break
    except Exception:
        reported_done = False
    print(task_id if reported_done else '')
" 2>/dev/null || echo "")
        if [ -n "$OWN_STALE_TASK_ID" ]; then
            REASON="タスク${OWN_STALE_TASK_ID}は既にgunshiへ報告済み(queue/reports/${AGENT_ID}_report.yamlにstatus: doneのentryあり)だが、queue/tasks/${AGENT_ID}.yamlのstatusがassigned/in_progressのまま残っておる。まずstatusをdoneへ改めよ"
            __STOP_HOOK_OWN_STALE_REASON="$REASON" python3 -c "
import json, os
print(json.dumps({'decision': 'block', 'reason': os.environ['__STOP_HOOK_OWN_STALE_REASON']}, ensure_ascii=False))
" 2>/dev/null || echo "{\"decision\":\"block\",\"reason\":\"${REASON}\"}"
            exit 0
        fi
    fi
fi

FLAG="${IDLE_FLAG_DIR:-/tmp}/shogun_idle_${AGENT_ID}"
if [ "${UNREAD_COUNT:-0}" -eq 0 ]; then
    touch "$FLAG"
    # inotifywait で inbox 変更を最大55秒待機
    # dashboard.md も監視（shogunの場合のみ）
    WATCH_TARGETS=("$INBOX")
    if [ "$AGENT_ID" = "shogun" ]; then
        WATCH_TARGETS+=("$SCRIPT_DIR/dashboard.md")
    fi
    if command -v inotifywait &>/dev/null; then
        inotifywait -e close_write -e moved_to \
            --timeout 55 \
            "${WATCH_TARGETS[@]}" 2>/dev/null || true
    else
        # inotifywait not available: fall through to exit 0
        :
    fi
    # 待機後に再チェック
    UNREAD_COUNT=$(grep -c 'read: false' "$INBOX" 2>/dev/null || true)
    if [ "${UNREAD_COUNT:-0}" -eq 0 ]; then
        exit 0
    fi
    # 未読あり → fall through to block response below
fi
# NOTE: Do NOT rm -f the flag here. The old logic removed the flag when
# unread > 0 and blocked the stop, expecting the re-fired stop_hook
# (with stop_hook_active=True) to restore it. But if the agent processes
# the unread messages and then the second stop_hook doesn't fire or
# stop_hook_active isn't set, the flag is permanently lost → deadlock.
# Instead, keep the flag alive. The watcher will see the agent as idle
# and send a nudge, which is the correct behavior — the agent IS idle
# between the block response and the next turn.
# The flag will be removed naturally when the agent starts its next turn
# (Claude Code removes it via the busy detection mechanism).

# ─── Extract unread message summaries and build block JSON ───
# Use a single python3 call with env vars to avoid shell quoting issues.
# The old approach embedded $SUMMARY in triple-quotes, which broke when
# inbox content contained quotes or special characters.
__STOP_HOOK_INBOX="$INBOX" __STOP_HOOK_AGENT_ID_OUT="$AGENT_ID" \
__STOP_HOOK_UNREAD_COUNT="$UNREAD_COUNT" \
python3 -c "
import json, os, yaml

inbox = os.environ['__STOP_HOOK_INBOX']
agent_id = os.environ['__STOP_HOOK_AGENT_ID_OUT']
count = int(os.environ['__STOP_HOOK_UNREAD_COUNT'])

summary = ''
try:
    with open(inbox, 'r') as f:
        data = yaml.safe_load(f)
    msgs = data.get('messages', []) if data else []
    unread = [m for m in msgs if not m.get('read', True)]
    parts = []
    for m in unread[:5]:
        frm = m.get('from', '?')
        typ = m.get('type', '?')
        content = str(m.get('content', ''))[:80]
        parts.append(f'[{frm}/{typ}] {content}')
    summary = ' | '.join(parts)
except Exception:
    summary = f'inbox未読{count}件あり'

reason = f'inbox未読{count}件あり。queue/inbox/{agent_id}.yamlを読んで処理せよ。内容: {summary}'
print(json.dumps({'decision': 'block', 'reason': reason}, ensure_ascii=False))
" 2>/dev/null || echo "{\"decision\":\"block\",\"reason\":\"inbox未読${UNREAD_COUNT}件あり。queue/inbox/${AGENT_ID}.yamlを読んで処理せよ。\"}"
