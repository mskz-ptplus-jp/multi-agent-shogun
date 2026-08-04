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
# cmd_420 是正（2026-08-04、軍師の設計 context/cmd420_restart_watchers_design.md に基づく）:
#   本日の上げ直しで「該当プロセスなし」と誤表示しつつ実際は10件生存しており、新旧20件が
#   併存する事故が起きた。原因は次の二つ（設計書§2・§4）:
#     (a) 停止側の照合が絶対パス文字列（"bash ${SCRIPT_DIR}/scripts/inbox_watcher.sh"）を
#         要求していたが、実際の起動（watcher_supervisor.sh）は相対パスの姿で残り、
#         一件も当たらなかった。
#     (b) 停止対象に親（watcher_supervisor）が含まれておらず、親が生き延びて子を
#         5秒ごとに産み直した所へSTEP2が新規10件を起こし、新旧併存に至った。
#   是正内容:
#     1. 停止側の同定を pgrep（文字列部分一致・観測者自身を数える罠あり）から
#        /proc ベース（argv要素のbasename＋cwd）へ改め、絶対/相対の表記揺れを吸収。
#     2. 「狭い網（正規の起動の形）=0、広い網（名前一致のみ）>0」なら
#        「見つけ方が誤っておる」として警告・非0終了する（型3是正）。
#     3. 親（watcher_supervisor）を停止対象に含め、親→子の順で落とす。
#        親を起こし直せば子は親自身が起こすため、STEP2は個別10件起動から
#        「supervisorを一つ起こす」だけに簡略化した。
#     4. kill後に生存を再確認し、残っておれば列挙して警告する（再killはせぬ）。
#     5. `2>/dev/null`（型1）・killの`|| true`（型2）を外し、エラーを握り潰さぬ。
#     6. `--dry-run`（停止対象PIDの列挙のみ。killも再起動も行わぬ）を追加。
#
# cmd_420 続き是正（2026-08-04 17:05、設計書§4-2-1。criterion2）:
#   上記6は「supervisor・inbox_watcher」のみを決め、stall_watcher.sh・idle_watcher.shの
#   要否を検討漏れとしていた。stall/idleはwatcher_supervisor.shのstart_*_if_missing()が
#   flock保持中なら起こし直さぬ作りのため、停止対象へ含めねば「上げ直しても古いコードが
#   永久に居座る」実害がある。停止順を watcher_supervisor→stall_watcher→idle_watcher→
#   inbox_watcher→inotifywait/fswatch（親→子→孫）に改めた。
#
# Usage:
#   bash scripts/restart_watchers.sh              # 全エージェント（将軍・家老・足軽N名・軍師）
#   bash scripts/restart_watchers.sh karo gunshi   # 指定エージェントのみ（※下記の注記参照）
#   bash scripts/restart_watchers.sh --dry-run     # 停止対象PIDの列挙のみ。killも再起動も行わぬ
#
#   注記: watcher_supervisor は全エージェントの子watcherを一括管理するため、
#         STEP2はエージェント指定の有無によらず supervisor を一つ起こすのみである。
#         結果として、指定した以外のエージェントの watcher も supervisor 自身の
#         巡回により起動される（この点は実行時ログに明記する）。
#
# 環境変数:
#   PANE_BASE_INDEX  tmuxのpane-base-index（既定0）。本スクリプトはtmuxに問い合わせないため、
#                     pane-base-index を 0 以外に設定している環境では明示的に指定すること。
#                     例: PANE_BASE_INDEX=1 bash scripts/restart_watchers.sh
#   __RESTART_WATCHERS_TESTING=1  試験用。設定すると本体（STEP1/STEP2）を実行せず、
#                     関数定義のみ行って戻る（bats試験がsourceして内部関数を直接叩くための穴）。
#
# 安全上の注記:
#   - 停止対象は「watcher_supervisor（親）」「stall_watcher.sh」「idle_watcher.sh」
#     「inbox_watcher.sh」「inotifywait」「fswatch」の6種とし、必ずこの順（親→子→孫）で
#     落とす（設計書§4-2-1。stall/idleはflockで既に生きておれば起こし直さぬ作りのため、
#     停止対象へ含めねば古いコードが永久に居座る）。いずれも /proc/{pid}/cwd が本クローン
#     （$SCRIPT_DIR）と一致するものに厳密に絞る（同一ホスト上の他クローンの watcher
#     プロセスを巻き込まぬための必須の絞り込み。cmd390設計書0-4: 同一ホストに10クローンが現存）。
#   - 停止前に対象PIDをログへ列挙してから kill する（何を落としたかの証跡を残す）。
#   - kill後に生存を再確認する。残っていれば列挙するのみで再killは行わぬ（人へ渡す）。
#   - CLI種別は tmux pane オプションではなく config/settings.yaml から静的に取得する
#     （lib/cli_adapter.sh の get_cli_type）。
#   - 本スクリプトは tmux コマンドを一切実行しない。pane の実在確認も行わない
#     （tmux list-panes すら使わない）。

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$SCRIPT_DIR"

log_info() { echo -e "\033[1;33m【報】\033[0m $1"; }
log_success() { echo -e "\033[1;32m【成】\033[0m $1"; }
log_warn() { echo -e "\033[1;31m【警】\033[0m $1"; }

# ─── /proc ベースのプロセス同定 (cmd_420設計 §3-2) ───
# pgrep -f は用いない: (1) 文字列部分一致ゆえ観測者自身のコマンド行を数える罠がある
# (2026-08-04、将軍・軍師が同日に踏んだ) (2) 絶対/相対パスの表記揺れを吸収できない
# （本件の直接の原因）。argv の各要素の basename を比較することで表記の揺れを吸収する。

# 広い網: argv のいずれかの要素の basename が $1 と一致する全PID（自身を除く）。
# cwdや起こし方は問わない――「見つけ方が誤っておらぬか」を確かめる安全網にのみ用いる。
_broad_net() {
    local target="$1" pid_dir pid arg found
    for pid_dir in /proc/[0-9]*; do
        pid="${pid_dir#/proc/}"
        [ "$pid" = "$$" ] && continue
        [ -r "${pid_dir}/cmdline" ] || continue
        found=0
        while IFS= read -r -d '' arg; do
            if [ "$(basename -- "$arg")" = "$target" ]; then
                found=1
                break
            fi
        done < "${pid_dir}/cmdline" 2>/dev/null
        [ "$found" -eq 1 ] && echo "$pid"
    done
}

# argv[0] の basename を返す（読めなければ空文字列）
_argv0_basename() {
    local pid="$1" cmdline_file="/proc/${pid}/cmdline" arg=""
    [ -r "$cmdline_file" ] || return 1
    IFS= read -r -d '' arg < "$cmdline_file" 2>/dev/null
    basename -- "$arg"
}

# /proc/{pid}/cwd の realpath が本クローン（SCRIPT_DIR）と一致するか
_cwd_matches_here() {
    local pid="$1" cwd
    cwd="$(readlink -f "/proc/${pid}/cwd" 2>/dev/null || echo "")"
    [ -n "$cwd" ] && [ "$cwd" = "$SCRIPT_DIR" ]
}

# 「対象スクリプト名を*引数として持つ*」と「対象スクリプト名を*走らせておる*」を
# 区別する(cmd_420続き是正・軍師の実測で発見された穴)。
# 例: `bash -c 'sleep 12; :' scripts/inbox_watcher.sh` はargvの要素として
#     inbox_watcher.shを"持つ"だけで、実際に走っておるのはsleepである。
# 判定:
#   (1) argvのいずれかに -c または -n が在れば除外する
#       （-c は別コードを走らせる・-n は構文検査のみで、いずれも
#         「対象スクリプトを走らせておる」とは言えぬ）。
#   (2) argv[0]の直後に来る、旗(-で始まらぬ)でない最初の引数のbasenameが
#       対象スクリプト名と一致することを求める(軍師の具申どおり、より
#       厳密な条件)。
_script_argv_matches() {
    local pid="$1" script_name="$2" cmdline_file="/proc/${pid}/cmdline"
    local arg idx=0 first_nonflag=""
    [ -r "$cmdline_file" ] || return 1
    while IFS= read -r -d '' arg; do
        if [ "$idx" -gt 0 ]; then
            case "$arg" in
                -c|-n) return 1 ;;
            esac
            if [ -z "$first_nonflag" ]; then
                case "$arg" in
                    -*) ;;
                    *) first_nonflag="$arg" ;;
                esac
            fi
        fi
        idx=$((idx + 1))
    done < "$cmdline_file" 2>/dev/null
    [ -n "$first_nonflag" ] && [ "$(basename -- "$first_nonflag")" = "$script_name" ]
}

# 狭い網（スクリプト）: bash/sh/dash から起こされ、argv[0]の直後の
# 旗でない最初の引数として対象スクリプト名(basename)を*走らせて*おり、
# cwdが本クローンであるPIDのみ。
# 例: inbox_watcher.sh / watcher_supervisor.sh （絶対/相対いずれの起こし方でも拾う）
_narrow_net_script() {
    local script_name="$1" pid argv0
    while IFS= read -r pid; do
        [ -z "$pid" ] && continue
        argv0="$(_argv0_basename "$pid")" || continue
        case "$argv0" in
            bash|sh|dash) ;;
            *) continue ;;
        esac
        _cwd_matches_here "$pid" || continue
        _script_argv_matches "$pid" "$script_name" && echo "$pid"
    done < <(_broad_net "$script_name")
}

# 狭い網（直接実行バイナリ）: argv[0] 自体が対象名であり、cwdが本クローンであるPIDのみ。
# 例: inotifywait / fswatch （bash経由ではなく直接execされる）
_narrow_net_binary() {
    local bin_name="$1" pid argv0
    while IFS= read -r pid; do
        [ -z "$pid" ] && continue
        argv0="$(_argv0_basename "$pid")" || continue
        [ "$argv0" = "$bin_name" ] || continue
        _cwd_matches_here "$pid" && echo "$pid"
    done < <(_broad_net "$bin_name")
}

_count_lines() {
    local s="$1"
    [ -z "$s" ] && { echo 0; return; }
    printf '%s\n' "$s" | grep -c .
}

# 対象PIDを同定し、ログへ列挙してから停止する（要件2:狭いパターン／3:PID証跡／4:冪等）。
# 是正(cmd_420): 「狭い網0・広い網>0」なら検出漏れの疑いとして警告・非0終了する（型3）。
# kill後に生存を再確認し、残っておれば列挙するのみで再killはせぬ（型5）。
# $1=表示名 $2=狭い網を求める関数名(_narrow_net_script / _narrow_net_binary) $3=対象名
_stop_matching() {
    local label="$1" narrow_fn="$2" target="$3"
    local narrow_pids narrow_count broad_pids broad_count

    narrow_pids="$("$narrow_fn" "$target")"
    narrow_count="$(_count_lines "$narrow_pids")"

    if [ "$narrow_count" -eq 0 ]; then
        broad_pids="$(_broad_net "$target")"
        broad_count="$(_count_lines "$broad_pids")"
        if [ "$broad_count" -gt 0 ]; then
            log_warn "  └─ ${label}: ⚠ 検出漏れの疑い。狭い網=0だが広い網では${broad_count}件見えております（PID: $(echo "$broad_pids" | tr '\n' ' ')）。見つけ方が誤っておる可能性があり、これ以上進みませぬ。"
            _STOP_DETECTION_FAILURE=1
            return 1
        fi
        log_info "  └─ ${label}: 該当プロセスなし"
        return 0
    fi

    log_info "  └─ ${label}: 停止対象PID = $(echo "$narrow_pids" | tr '\n' ' ')"

    if [ "$DRY_RUN" -eq 1 ]; then
        return 0
    fi

    # shellcheck disable=SC2086
    kill $narrow_pids
    local kill_status=$?
    if [ "$kill_status" -ne 0 ]; then
        log_warn "  └─ ${label}: kill が失敗しました（終了コード${kill_status}。権限不足等の可能性）"
    fi

    sleep 1
    local pid survivor_pids=""
    for pid in $narrow_pids; do
        if kill -0 "$pid" 2>/dev/null; then
            survivor_pids="$survivor_pids $pid"
        fi
    done
    if [ -n "$survivor_pids" ]; then
        log_warn "  └─ ${label}: 停止後も生存確認: PID =${survivor_pids}（再killは行いませぬ。人手でご確認ください）"
        _STOP_SURVIVORS=1
    fi
    return 0
}

_restart_watchers_main() {
    DRY_RUN=0
    if [ "${1:-}" = "--dry-run" ]; then
        DRY_RUN=1
        shift
    fi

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
    ALL_AGENTS="shogun karo $_ASHIGARU_IDS_STR gunshi"

    if [ "$#" -gt 0 ]; then
        TARGET_AGENTS="$*"
    else
        TARGET_AGENTS="$ALL_AGENTS"
    fi

    # 未知のagent_idは無視（誤操作防止）
    local _valid_targets="" a
    for a in $TARGET_AGENTS; do
        case " $ALL_AGENTS " in
            *" $a "*) _valid_targets="$_valid_targets $a" ;;
            *) log_warn "未知のagent_id: $a （無視します）" ;;
        esac
    done
    TARGET_AGENTS="$(echo "$_valid_targets" | tr -s ' ')"
    TARGET_AGENTS="${TARGET_AGENTS# }"

    if [ -z "$TARGET_AGENTS" ]; then
        log_warn "対象エージェントがありません。終了します。"
        exit 1
    fi

    _STOP_DETECTION_FAILURE=0
    _STOP_SURVIVORS=0

    log_info "STEP 1: 本クローン（$SCRIPT_DIR）配下のwatcherプロセスを終了（親→子→孫の順）..."
    _stop_matching "watcher_supervisor（親）" _narrow_net_script "watcher_supervisor.sh"
    _stop_matching "stall_watcher.sh" _narrow_net_script "stall_watcher.sh"
    _stop_matching "idle_watcher.sh" _narrow_net_script "idle_watcher.sh"
    _stop_matching "inbox_watcher.sh" _narrow_net_script "inbox_watcher.sh"
    _stop_matching "inotifywait" _narrow_net_binary "inotifywait"
    _stop_matching "fswatch" _narrow_net_binary "fswatch"

    if [ "$DRY_RUN" -eq 1 ]; then
        log_info "（--dry-run のため、ここで終了。killも再起動も行っておりませぬ）"
        [ "$_STOP_DETECTION_FAILURE" -eq 1 ] && exit 2
        exit 0
    fi

    if [ "$_STOP_DETECTION_FAILURE" -eq 1 ]; then
        log_warn "検出漏れの疑いがあるため、STEP2（再起動）には進みませぬ。上記の広い網の結果をご確認の上、手動でご対応ください。"
        exit 2
    fi

    log_info "STEP 2: watcher_supervisorを起動（子（inbox_watcher/stall/idle）は起こし直したsupervisor自身が5秒毎の巡回で起動する）..."
    if [ "$TARGET_AGENTS" != "$ALL_AGENTS" ]; then
        log_warn "  └─ 指定は「${TARGET_AGENTS}」のみだが、supervisorは全エージェント（${ALL_AGENTS}）を一括管理するため、結果として指定以外も含め全員が起動対象になります。"
    fi
    mkdir -p "$SCRIPT_DIR/logs"
    nohup bash "$SCRIPT_DIR/scripts/watcher_supervisor.sh" >> "$SCRIPT_DIR/logs/watcher_supervisor.log" 2>&1 &
    disown
    log_success "  └─ watcher_supervisor 起動要求を送出（既に走っておれば自己排他ロックで自ら退く。cmd_415）"

    if [ "$_STOP_SURVIVORS" -eq 1 ]; then
        log_warn "一部プロセスがkill後も生存しております（上記警告参照。再killは行っておりませぬ）。"
        exit 1
    fi

    log_success "watcher再起動完了。tmuxコマンドは一切実行していません。"
}

if [ "${__RESTART_WATCHERS_TESTING:-0}" != "1" ]; then
    _restart_watchers_main "$@"
fi
