#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
# lib/watcher_lock.sh — 見張り(watcher)の自己排他制御 (cmd_415)
#
# 設計: context/cmd415_watcher_dedup_design.md
#
# 同一性の判定を pane文字列/pgrep から切り離し、
# 「run/watchers/{key}.lock を flock で握れておるか」だけで判ずる。
# pane の書き方(絶対パス/相対パス、"main"/"main.0")が割れても、
# 鍵の主キーは agent 名(または stall_watcher のような固定名)一つ
# だけであり、揺れの影響を受けぬ。
#
# 使い方(呼び出し側の冒頭、ログ/inbox に触れる前に置くこと。
# 「鍵が先、仕事は後」——退くはずの二つ目に余計な仕事をさせぬため):
#
#   source "$SCRIPT_DIR/lib/watcher_lock.sh"
#   if ! watcher_lock_acquire "$AGENT_ID" "$PANE_TARGET"; then
#       echo "[SKIP] ${AGENT_ID} の見張りは既に走っておる。退く。" >&2
#       exit 0
#   fi
#
# 握れば、本プロセスが生きておる限り fd を開いたまま保つ。
# プロセスが死ねば OS が自動で flock を解く——腐った鍵は残らぬ。
#
# fd 番号は bash 4.1+ の動的割り当て({fd}>>file)を用いる。
# 固定番号(例: fd 9)を書き下さぬため、watcher_supervisor.sh の
# 起動ロック等、既存コードの fd 使用と構造的に衝突し得ぬ
# (申し送り1への応え——一度確かめた上で、番号そのものを持たぬ道を選んだ)。
#
# 試験用オーバーライド: __WATCHER_LOCK_DIR を設定すると、本番の
# run/watchers の代わりにそこを見る(scratchpad上の写しで試験する時用)。
# ═══════════════════════════════════════════════════════════════

# watcher_lock_dir — ロック/状態ファイルを置くディレクトリを返す(作成もする)
watcher_lock_dir() {
    local base="${__WATCHER_LOCK_DIR:-${SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}/run/watchers}"
    mkdir -p "$base" 2>/dev/null || true
    printf '%s\n' "$base"
}

# watcher_lock_acquire <key> [meta]
#   key : ロックの主キー。agent名、または stall_watcher のような固定名。
#   meta: status ファイルへ書く任意の文字列(pane表記など。省略可、記録のみで判定には使わぬ)。
# 戻り値: 0=握れた(以後 fd は本プロセス終了まで開いたまま)。1=既に握られておる(退くべき)。
watcher_lock_acquire() {
    local key="$1"
    local meta="${2:-}"
    [ -n "$key" ] || return 1

    local lock_dir lock_file
    lock_dir="$(watcher_lock_dir)"
    lock_file="${lock_dir}/${key}.lock"

    # 動的fd割り当て。変数名は key ごとに変えずとも、bash は呼び出しごとに
    # 新しいfd番号を払い出すため、複数のロックを同一プロセス内で
    # 同時に握っても構わない(本ライブラリの用途では1プロセス1ロックのみ使う)。
    exec {WATCHER_LOCK_FD}>>"$lock_file" || return 1

    if ! flock -n "$WATCHER_LOCK_FD"; then
        exec {WATCHER_LOCK_FD}>&- 2>/dev/null || true
        unset WATCHER_LOCK_FD
        return 1
    fi

    printf '%s\t%s\t%s\n' "$$" "$meta" "$(date +%s)" > "${lock_dir}/${key}.status" 2>/dev/null || true
    return 0
}

# watcher_lock_release <key> — 明示的に手放す(通常は使わぬ。プロセス終了で
# OSが自動的に解くため。試験でプロセスを終えずに解放したい場合にのみ使う)。
watcher_lock_release() {
    if [ -n "${WATCHER_LOCK_FD:-}" ]; then
        exec {WATCHER_LOCK_FD}>&- 2>/dev/null || true
        unset WATCHER_LOCK_FD
    fi
}

# watcher_lock_is_held <key>
#   戻り値: 0=誰かが握っておる(生存中)。1=誰も握っておらぬ(死んでおる/未起動)。
#   確かめるのみ。起こしも止めもせぬ(D006に触れぬ)。
watcher_lock_is_held() {
    local key="$1"
    local lock_dir lock_file
    lock_dir="$(watcher_lock_dir)"
    lock_file="${lock_dir}/${key}.lock"
    [ -f "$lock_file" ] || return 1

    # 別のfdで非ブロッキング取得を試みる。取れれば誰も握っておらぬということ。
    # サブシェルを抜ければfdは自動で閉じ、取得した鍵も即座に手放される。
    if ( exec {__probe_fd}>>"$lock_file" && flock -n "$__probe_fd" ) 2>/dev/null; then
        return 1
    fi
    return 0
}
