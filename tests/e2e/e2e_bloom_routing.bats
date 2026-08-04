#!/usr/bin/env bats
# e2e_bloom_routing.bats — Dim C: スマート切り替えE2Eテスト
# Issue #53 Phase 2 — find_agent_for_model() + karo bloom routing 統合検証
#
# VPS上でのみ実行を想定。tmuxセッション "multiagent" が起動済みで
# 混合CLI設定（ashigaru1-3=Spark, ashigaru4-5=Sonnet, ashigaru6-7=Opus）が
# 必要。
#
# 事前条件:
#   - VPS設定: ashigaru1-3=codex/spark, ashigaru4-5=claude/sonnet, ashigaru6-7=claude/opus
#   - bloom_routing: "manual" または "auto"
#   - 全足軽がアイドル状態（テスト開始前）
#
# 実行方法:
#   bats tests/e2e/e2e_bloom_routing.bats

# 安全化の経緯 (cmd_421 acceptance_criteria 4):
#   TC-BLOOM-004/005は元々、本番tmuxセッション`multiagent`の実足軽ペイン
#   (@agent_id=ashigaru4/5等)へ tmux send-keys で偽の作業コマンドを流し込み
#   「ビジー状態」を作っていた。だがこれらのペインは素のbashではなく稼働中の
#   エージェントCLIそのものであり、send-keysで流した文字列はCLIへの実際の
#   入力(=偽のユーザー発話)として解釈されてしまう。これは本日発生した
#   「足軽1号のpaneへ二重の/clearが飛んだ」事故と同じ型の危険である。
#   → 是正: 本テストファイル専用の隔離tmuxセッションを都度生成し、
#     実在しない架空の@agent_id(ashigaru_isotest*)を付けた素のbashペインに
#     限定してsend-keysを送るよう書き換えた。find_agent_for_model()の候補
#     解決はCLI_ADAPTER_SETTINGSを一時差し替えたテスト専用settings.yamlで
#     行うため、本番の@agent_idと文字列が完全一致することは無く、実ペイン
#     を探索・操作する経路自体が存在しない。隔離セッションはteardown()で
#     必ず破棄する(実在の`multiagent`セッションには一切触れない)。

PROJECT_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"

setup() {
    # tmuxコマンドの存在確認（隔離セッションを自ら作成・破棄するため、
    # 本番セッション`multiagent`の有無には依存しない）
    if ! command -v tmux >/dev/null 2>&1; then
        skip "tmux が無い"
    fi

    # lib/cli_adapter.sh のロード
    export CLI_ADAPTER_PROJECT_ROOT="$PROJECT_ROOT"
    export CLI_ADAPTER_SETTINGS="${PROJECT_ROOT}/config/settings.yaml"
    # shellcheck disable=SC1090
    source "${PROJECT_ROOT}/lib/cli_adapter.sh"
    # shellcheck disable=SC1090
    source "${PROJECT_ROOT}/lib/agent_status.sh" 2>/dev/null || true
}

teardown() {
    # 隔離テストセッション/一時settingsを後始末する。
    # 対象は本テストが自ら作った使い捨てリソースのみ(本番`multiagent`は対象外)。
    _bloomtest_teardown_isolated_pair
}

# ─────────────────────────────────────────────
# 隔離テストヘルパー (TC-BLOOM-004/005専用)
# 本番の`multiagent`セッション・実足軽ペインには一切触れない、
# このテストファイルだけの使い捨てtmuxセッションを組み立てる。
# ─────────────────────────────────────────────

# _bloomtest_setup_isolated_pair
# 使い捨てtmuxセッションに素のbashペインを2つ作り、実在の足軽IDと
# 文字列が絶対に一致しない架空の@agent_idを付ける。
_bloomtest_setup_isolated_pair() {
    BLOOMTEST_SESSION="bloomtest_$$_${BATS_TEST_NUMBER:-0}"
    BLOOMTEST_AGENT_A="ashigaru_isotestA_$$"
    BLOOMTEST_AGENT_B="ashigaru_isotestB_$$"

    tmux new-session -d -s "$BLOOMTEST_SESSION" -n panes -x 80 -y 20
    tmux split-window -h -t "${BLOOMTEST_SESSION}:panes"

    BLOOMTEST_PANE_A="${BLOOMTEST_SESSION}:panes.0"
    BLOOMTEST_PANE_B="${BLOOMTEST_SESSION}:panes.1"

    tmux set-option -p -t "$BLOOMTEST_PANE_A" @agent_id "$BLOOMTEST_AGENT_A"
    tmux set-option -p -t "$BLOOMTEST_PANE_A" @agent_cli "claude"
    tmux set-option -p -t "$BLOOMTEST_PANE_B" @agent_id "$BLOOMTEST_AGENT_B"
    tmux set-option -p -t "$BLOOMTEST_PANE_B" @agent_cli "claude"
}

# _bloomtest_write_settings <recommended_model>
# find_agent_for_model()専用の一時settings.yamlを書き出す。
# cli.agentsには隔離ペインの架空IDしか存在しないため、候補解決が
# 本番の実足軽IDへ触れる経路自体が存在しない。
_bloomtest_write_settings() {
    local recommended="$1"
    BLOOMTEST_SETTINGS_FILE="$(mktemp "${BATS_TMPDIR:-/tmp}/bloomtest_settings.XXXXXX.yaml")"
    cat > "$BLOOMTEST_SETTINGS_FILE" <<YAML
cli:
  agents:
    ${BLOOMTEST_AGENT_A}:
      model: "${recommended}"
    ${BLOOMTEST_AGENT_B}:
      model: "${recommended}"
YAML
}

_bloomtest_teardown_isolated_pair() {
    if [[ -n "${BLOOMTEST_SESSION:-}" ]]; then
        tmux kill-session -t "$BLOOMTEST_SESSION" 2>/dev/null || true
    fi
    if [[ -n "${BLOOMTEST_SETTINGS_FILE:-}" && -f "$BLOOMTEST_SETTINGS_FILE" ]]; then
        rm -f "$BLOOMTEST_SETTINGS_FILE"
    fi
    unset BLOOMTEST_SESSION BLOOMTEST_AGENT_A BLOOMTEST_AGENT_B
    unset BLOOMTEST_PANE_A BLOOMTEST_PANE_B BLOOMTEST_SETTINGS_FILE
}

# ─────────────────────────────────────────────
# TC-BLOOM-001: L1タスク → Spark足軽（ashigaru1/2/3）に振られる
# ─────────────────────────────────────────────
@test "TC-BLOOM-001: L1タスク → Sparkエージェントに振られる" {
    run get_recommended_model 1
    [ "$status" -eq 0 ]
    # L1はSpark (max_bloom=3)が最安
    [[ "$output" == *"spark"* ]] || [[ "$output" == *"codex"* ]]

    recommended="$output"
    run find_agent_for_model "$recommended"
    [ "$status" -eq 0 ]
    # Spark足軽はashigaru1, 2, 3のいずれか
    [[ "$output" =~ ^ashigaru[1-3]$ ]]
}

# ─────────────────────────────────────────────
# TC-BLOOM-002: L5タスク → Sonnet足軽（ashigaru4/5）に振られる
# ─────────────────────────────────────────────
@test "TC-BLOOM-002: L5タスク → Sonnetエージェントに振られる" {
    run get_recommended_model 5
    [ "$status" -eq 0 ]
    [[ "$output" == *"sonnet"* ]]

    recommended="$output"
    run find_agent_for_model "$recommended"
    [ "$status" -eq 0 ]
    [[ "$output" =~ ^ashigaru[4-5]$ ]]
}

# ─────────────────────────────────────────────
# TC-BLOOM-003: L6タスク → Opus足軽（ashigaru6/7）に振られる
# ─────────────────────────────────────────────
@test "TC-BLOOM-003: L6タスク → Opusエージェントに振られる" {
    run get_recommended_model 6
    [ "$status" -eq 0 ]
    [[ "$output" == *"opus"* ]]

    recommended="$output"
    run find_agent_for_model "$recommended"
    [ "$status" -eq 0 ]
    [[ "$output" =~ ^ashigaru[6-7]$ ]]
}

# ─────────────────────────────────────────────
# TC-BLOOM-004: ビジー足軽 + L5タスク → アイドル足軽に振られる
# kill/restart発生なし（ビジーペイン不変確認）
#
# 隔離版: 実足軽ペインへは一切send-keysしない。本ファイル専用の使い捨て
# tmuxセッションに架空@agent_idのbashペインを2つ作り、片方だけをビジー
# に見せかけて、find_agent_for_model()がアイドルの方を選ぶかを検証する。
# ─────────────────────────────────────────────
@test "TC-BLOOM-004: ビジー足軽時、L5タスクはアイドル足軽に振られる" {
    _bloomtest_setup_isolated_pair

    recommended=$(get_recommended_model 5)
    [ -n "$recommended" ]
    _bloomtest_write_settings "$recommended"

    # ペインAだけをビジーに見せかける。宛先は本テストが今作った素の
    # bashペインであり、実在のエージェントCLIではないので、これは
    # 単なる端末出力であって「偽の発話」にはならない。
    tmux send-keys -t "$BLOOMTEST_PANE_A" "printf '%s\n' 'esc to interrupt'" Enter
    sleep 0.3

    busy_rc=0
    agent_is_busy_check "$BLOOMTEST_PANE_A" && true || busy_rc=$?
    if [[ $busy_rc -ne 0 ]]; then
        skip "隔離ペインAをビジー状態にできなかった（busy_rc=${busy_rc}）"
    fi

    # L5タスクのルーティング（隔離settingsに差し替えて実行）
    CLI_ADAPTER_SETTINGS="$BLOOMTEST_SETTINGS_FILE" run find_agent_for_model "$recommended"
    [ "$status" -eq 0 ]

    # ペインAはビジーなのでペインB（アイドル）に振られるべき
    [ "$output" = "$BLOOMTEST_AGENT_B" ] || \
        { echo "期待: ${BLOOMTEST_AGENT_B}, 実際: $output"; return 1; }

    # ペインAがまだビジー表示のまま（kill/restartや上書きされていない）を確認
    still_busy=0
    agent_is_busy_check "$BLOOMTEST_PANE_A" && true || still_busy=$?
    [[ $still_busy -eq 0 ]] || echo "WARNING: 隔離ペインAの状態が変化した（想定外）"
}

# ─────────────────────────────────────────────
# TC-BLOOM-005: ビジー足軽2名 + L5タスク → QUEUE（Codexに降格しない）
#
# 隔離版: TC-004と同じ使い捨てセッションを使い、両ペインをビジーに
# 見せかける。隔離settingsのcli.agentsには架空の2エージェントしか
# 存在しないため、フォールバック候補も尽きて確実にQUEUEへ落ちる
# （本番のように他の実足軽へフォールバックする経路は存在しない）。
# ─────────────────────────────────────────────
@test "TC-BLOOM-005: 足軽全員ビジー時、QUEUEになる（Codexへの降格なし確認）" {
    _bloomtest_setup_isolated_pair

    recommended=$(get_recommended_model 5)
    [ -n "$recommended" ]
    _bloomtest_write_settings "$recommended"

    tmux send-keys -t "$BLOOMTEST_PANE_A" "printf '%s\n' 'esc to interrupt'" Enter
    tmux send-keys -t "$BLOOMTEST_PANE_B" "printf '%s\n' 'esc to interrupt'" Enter
    sleep 0.3

    rc_a=0; agent_is_busy_check "$BLOOMTEST_PANE_A" && true || rc_a=$?
    rc_b=0; agent_is_busy_check "$BLOOMTEST_PANE_B" && true || rc_b=$?

    if [[ $rc_a -ne 0 || $rc_b -ne 0 ]]; then
        skip "隔離ペインのいずれかをビジー状態にできなかった（rc_a=${rc_a}, rc_b=${rc_b}）"
    fi

    # L5タスクのルーティング（隔離settingsには他の候補が存在しないためQUEUE確定）
    CLI_ADAPTER_SETTINGS="$BLOOMTEST_SETTINGS_FILE" run find_agent_for_model "$recommended"
    [ "$status" -eq 0 ]
    [ "$output" = "QUEUE" ] || \
        { echo "期待: QUEUE, 実際: $output"; return 1; }
}

# ─────────────────────────────────────────────
# TC-BLOOM-006: L3タスク → Sonnet足軽には振られない（Codex優先）
# ─────────────────────────────────────────────
@test "TC-BLOOM-006: L3タスクはSpark足軽が優先（Sonnetへのオーバーエンジニアリングなし）" {
    run get_recommended_model 3
    [ "$status" -eq 0 ]

    # L3の推奨モデルはSonnetではなくSpark
    [[ "$output" != *"sonnet"* ]] || { echo "L3でSonnetが推奨された（コスト最適化違反）"; return 1; }
    [[ "$output" == *"spark"* ]] || [[ "$output" == *"codex"* ]]

    recommended="$output"
    run find_agent_for_model "$recommended"
    [ "$status" -eq 0 ]

    # Spark足軽（ashigaru1-3）のみ
    [[ "$output" =~ ^ashigaru[1-3]$ ]]
}
