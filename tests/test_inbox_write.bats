#!/usr/bin/env bats
# test_inbox_write.bats — inbox_write.sh ユニットテスト
# リグレッションテスト仕様書 T-001 ~ T-013 実装
#
# テスト構成:
#   T-001~T-002: 引数バリデーション
#   T-003~T-004: 正常書き込み（新規/追記）
#   T-005: メッセージID一意性
#   T-006~T-007: デフォルト値（type/from）
#   T-008~T-009: Overflow Protection（50件制限）
#   T-010: flock競合時のリトライ
#   T-011: 特殊文字のエスケープ処理
#   T-012: inbox初期化（ディレクトリ自動作成）
#   T-013~T-014: lock directory解放

# --- セットアップ ---

setup_file() {
    export PROJECT_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    export INBOX_WRITE_SCRIPT="$PROJECT_ROOT/scripts/inbox_write.sh"
    export VENV_PYTHON="$PROJECT_ROOT/.venv/bin/python3"

    # スクリプト存在確認（前提条件）
    [ -f "$INBOX_WRITE_SCRIPT" ] || return 1

    # venv python3 + PyYAML存在確認
    "$VENV_PYTHON" -c "import yaml" 2>/dev/null || return 1
}

setup() {
    # テスト毎に独立したtmpディレクトリを作成
    export TEST_TMPDIR="$(mktemp -d "$BATS_TMPDIR/inbox_write_test.XXXXXX")"
    export TEST_INBOX_DIR="$TEST_TMPDIR/queue/inbox"
    mkdir -p "$TEST_INBOX_DIR"

    # inbox_write.shが参照するSCRIPT_DIRをtmpに向けるため、wrapper scriptを作成
    # inbox_write.shはSCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"で解決するため、
    # シンボリックリンクでテスト用ディレクトリを作成
    export TEST_SCRIPT_DIR="$TEST_TMPDIR/scripts"
    mkdir -p "$TEST_SCRIPT_DIR"

    # 元のスクリプトをコピー（SCRIPT_DIRをテスト用に書き換える）
    sed "s|SCRIPT_DIR=\"\$(cd \"\$(dirname \"\${BASH_SOURCE\[0\]}\")/..*|SCRIPT_DIR=\"$TEST_TMPDIR\"|" \
        "$PROJECT_ROOT/scripts/inbox_write.sh" > "$TEST_SCRIPT_DIR/inbox_write.sh"
    chmod +x "$TEST_SCRIPT_DIR/inbox_write.sh"

    # .venvをプロジェクトルートからシンボリックリンク（inbox_write.shが$SCRIPT_DIR/.venv/bin/python3を参照）
    ln -sf "$PROJECT_ROOT/.venv" "$TEST_TMPDIR/.venv"

    # lib/config をシンボリックリンク（inbox_write.shがlib/cli_adapter.shをsourceし、
    # get_ashigaru_ids()がconfig/settings.yamlを参照するため）
    ln -sf "$PROJECT_ROOT/lib" "$TEST_TMPDIR/lib"
    ln -sf "$PROJECT_ROOT/config" "$TEST_TMPDIR/config"

    export TEST_INBOX_WRITE="$TEST_SCRIPT_DIR/inbox_write.sh"
}

teardown() {
    # テスト用tmpディレクトリを削除
    [ -n "$TEST_TMPDIR" ] && [ -d "$TEST_TMPDIR" ] && rm -rf "$TEST_TMPDIR"
}

# =============================================================================
# T-001: 引数バリデーション — target未指定でexit 1
# =============================================================================

@test "T-001: no arguments → exit 1 with Usage message" {
    run bash "$TEST_INBOX_WRITE"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Usage" ]]
}

# =============================================================================
# T-002: 引数バリデーション — content未指定でexit 1
# =============================================================================

@test "T-002: only target, no content → exit 1" {
    run bash "$TEST_INBOX_WRITE" "ashigaru3"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Usage" ]]
}

# =============================================================================
# T-002b: 引数バリデーション — type/from未指定でexit 1
# =============================================================================

@test "T-002b: missing type and from → exit 1" {
    run bash "$TEST_INBOX_WRITE" "ashigaru3" "content only"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Usage" ]]
}

# =============================================================================
# T-002c: 自己送信ガード — from==targetでexit 1
# =============================================================================

@test "T-002c: self-send (from==target) → exit 1 with REJECTED" {
    run bash "$TEST_INBOX_WRITE" "karo" "self message" "cmd_new" "karo"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "REJECTED" ]]
}

# =============================================================================
# T-003: 正常書き込み — 新規inboxファイル作成
# =============================================================================

@test "T-003: normal write to new inbox file → messages array with correct fields" {
    run bash "$TEST_INBOX_WRITE" "ashigaru3" "テストメッセージ" "cmd_new" "shogun"
    [ "$status" -eq 0 ]

    # YAMLファイルが作成されていることを確認
    [ -f "$TEST_INBOX_DIR/ashigaru3.yaml" ]

    # python3でYAML検証
    "$VENV_PYTHON" <<EOF
import yaml, sys

with open('$TEST_INBOX_DIR/ashigaru3.yaml') as f:
    data = yaml.safe_load(f)

# messages配列が存在し、1件あること
assert 'messages' in data, 'messages key not found'
assert len(data['messages']) == 1, f'Expected 1 message, got {len(data["messages"])}'

msg = data['messages'][0]

# 必須フィールドの存在確認
required_fields = ['id', 'from', 'timestamp', 'type', 'content', 'read']
for field in required_fields:
    assert field in msg, f'Field {field} not found in message'

# フィールド値の検証
assert msg['from'] == 'shogun', f'Expected from=shogun, got {msg["from"]}'
assert msg['type'] == 'cmd_new', f'Expected type=cmd_new, got {msg["type"]}'
assert msg['content'] == 'テストメッセージ', f'Expected content=テストメッセージ, got {msg["content"]}'
assert msg['read'] == False, f'Expected read=False, got {msg["read"]}'
assert msg['id'].startswith('msg_'), f'Message ID should start with msg_, got {msg["id"]}'

print('T-003: PASS')
EOF
}

# =============================================================================
# T-004: 正常書き込み — 既存inboxへの追記
# =============================================================================

@test "T-004: append to existing inbox → preserves existing messages, adds new one" {
    # 1件目の書き込み
    bash "$TEST_INBOX_WRITE" "ashigaru3" "メッセージ1" "type1" "sender1"

    # 2件目の書き込み
    run bash "$TEST_INBOX_WRITE" "ashigaru3" "メッセージ2" "type2" "sender2"
    [ "$status" -eq 0 ]

    # python3で検証
    "$VENV_PYTHON" <<EOF
import yaml

with open('$TEST_INBOX_DIR/ashigaru3.yaml') as f:
    data = yaml.safe_load(f)

assert len(data['messages']) == 2, f'Expected 2 messages, got {len(data["messages"])}'

# 順序検証（1件目が先頭）
assert data['messages'][0]['content'] == 'メッセージ1', 'First message mismatch'
assert data['messages'][1]['content'] == 'メッセージ2', 'Second message mismatch'

print('T-004: PASS')
EOF
}

# =============================================================================
# T-005: メッセージID一意性
# =============================================================================

@test "T-005: message ID uniqueness → 2 rapid writes produce different IDs" {
    # 2回連続書き込み
    bash "$TEST_INBOX_WRITE" "ashigaru3" "メッセージA" "test_type" "sender_a"
    bash "$TEST_INBOX_WRITE" "ashigaru3" "メッセージB" "test_type" "sender_b"

    # python3で検証
    "$VENV_PYTHON" <<EOF
import yaml

with open('$TEST_INBOX_DIR/ashigaru3.yaml') as f:
    data = yaml.safe_load(f)

assert len(data['messages']) == 2, 'Expected 2 messages'

id1 = data['messages'][0]['id']
id2 = data['messages'][1]['id']

assert id1 != id2, f'Message IDs should be different: {id1} == {id2}'

print('T-005: PASS')
EOF
}

# =============================================================================
# T-006: デフォルト値 — type未指定でwake_up
# =============================================================================

@test "T-006: missing type/from → exit 1 with Usage message" {
    run bash "$TEST_INBOX_WRITE" "ashigaru3" "デフォルトテスト"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Usage" ]]
}

# =============================================================================
# T-007: カスタムtype/from指定
# =============================================================================

@test "T-007: custom type/from → 4th and 5th args set type and from correctly" {
    run bash "$TEST_INBOX_WRITE" "ashigaru3" "カスタムメッセージ" "custom_type" "custom_sender"
    [ "$status" -eq 0 ]

    # python3で検証
    "$VENV_PYTHON" <<EOF
import yaml

with open('$TEST_INBOX_DIR/ashigaru3.yaml') as f:
    data = yaml.safe_load(f)

msg = data['messages'][0]

assert msg['type'] == 'custom_type', f'Expected type=custom_type, got {msg["type"]}'
assert msg['from'] == 'custom_sender', f'Expected from=custom_sender, got {msg["from"]}'

print('T-007: PASS')
EOF
}

# =============================================================================
# T-008: Overflow Protection — 50件超で古い既読を削除
# =============================================================================

@test "T-008: overflow protection at 50 messages → oldest read messages removed" {
    # 既読メッセージ60件を事前に作成
    "$VENV_PYTHON" <<EOF
import yaml

messages = []
for i in range(60):
    messages.append({
        'id': f'msg_old_{i:03d}',
        'from': 'test_sender',
        'timestamp': f'2026-01-01T00:{i:02d}:00',
        'type': 'test_type',
        'content': f'既読メッセージ {i}',
        'read': True
    })

data = {'messages': messages}

with open('$TEST_INBOX_DIR/ashigaru3.yaml', 'w') as f:
    yaml.dump(data, f, default_flow_style=False, allow_unicode=True, indent=2)
EOF

    # 新規メッセージ1件書き込み
    run bash "$TEST_INBOX_WRITE" "ashigaru3" "新規メッセージ" "test_type" "other_sender"
    [ "$status" -eq 0 ]

    # 検証: 合計50件以下、新規メッセージは存在
    "$VENV_PYTHON" <<EOF
import yaml

with open('$TEST_INBOX_DIR/ashigaru3.yaml') as f:
    data = yaml.safe_load(f)

assert len(data['messages']) <= 50, f'Expected <= 50 messages, got {len(data["messages"])}'

# 新規メッセージが含まれていることを確認
new_msg_found = any(msg['content'] == '新規メッセージ' for msg in data['messages'])
assert new_msg_found, 'New message not found after overflow protection'

print('T-008: PASS')
EOF
}

# =============================================================================
# T-009: Overflow Protection — 未読メッセージは削除されない
# =============================================================================

@test "T-009: overflow preserves unread → unread messages are NOT removed even when over 50" {
    # 未読20件 + 既読40件を事前に作成
    "$VENV_PYTHON" <<EOF
import yaml

messages = []

# 未読20件
for i in range(20):
    messages.append({
        'id': f'msg_unread_{i:03d}',
        'from': 'test_sender',
        'timestamp': f'2026-01-01T00:{i:02d}:00',
        'type': 'test_type',
        'content': f'未読メッセージ {i}',
        'read': False
    })

# 既読40件
for i in range(40):
    messages.append({
        'id': f'msg_read_{i:03d}',
        'from': 'test_sender',
        'timestamp': f'2026-01-01T01:{i:02d}:00',
        'type': 'test_type',
        'content': f'既読メッセージ {i}',
        'read': True
    })

data = {'messages': messages}

with open('$TEST_INBOX_DIR/ashigaru3.yaml', 'w') as f:
    yaml.dump(data, f, default_flow_style=False, allow_unicode=True, indent=2)
EOF

    # 新規メッセージ1件書き込み（未読20→21件になる）
    run bash "$TEST_INBOX_WRITE" "ashigaru3" "新規未読" "test_type" "other_sender"
    [ "$status" -eq 0 ]

    # 検証: 未読21件が全て保持される
    "$VENV_PYTHON" <<EOF
import yaml

with open('$TEST_INBOX_DIR/ashigaru3.yaml') as f:
    data = yaml.safe_load(f)

unread_count = sum(1 for msg in data['messages'] if not msg.get('read', False))

assert unread_count == 21, f'Expected 21 unread messages, got {unread_count}'

# 元の未読メッセージが全て残っていることを確認
for i in range(20):
    found = any(msg['content'] == f'未読メッセージ {i}' for msg in data['messages'])
    assert found, f'Unread message {i} was removed'

print('T-009: PASS')
EOF
}

# =============================================================================
# T-010: flock競合時のリトライ（並行書き込みテスト）
# =============================================================================

@test "T-010: concurrent writes (flock test) → 8 parallel writes all succeed, no data loss" {
    # 並行書き込み用のスクリプトを作成
    cat > "$TEST_TMPDIR/parallel_write.sh" <<'SCRIPT_EOF'
#!/bin/bash
INBOX_WRITE="$1"
AGENT="$2"
ID="$3"
bash "$INBOX_WRITE" "$AGENT" "並行メッセージ $ID" "concurrent" "writer_$ID" 2>/dev/null
SCRIPT_EOF
    chmod +x "$TEST_TMPDIR/parallel_write.sh"

    # 8個の並行書き込みプロセスを起動
    for i in {1..8}; do
        "$TEST_TMPDIR/parallel_write.sh" "$TEST_INBOX_WRITE" "ashigaru3" "$i" &
    done

    # 全プロセスの完了を待つ
    wait

    # 検証: 8件全てが書き込まれていること
    "$VENV_PYTHON" <<EOF
import yaml

with open('$TEST_INBOX_DIR/ashigaru3.yaml') as f:
    data = yaml.safe_load(f)

assert len(data['messages']) == 8, f'Expected 8 messages, got {len(data["messages"])}'

# 全てのIDが異なることを確認
ids = [msg['id'] for msg in data['messages']]
assert len(ids) == len(set(ids)), 'Duplicate message IDs found'

print('T-010: PASS')
EOF
}

# =============================================================================
# T-011: 特殊文字のエスケープ処理
# =============================================================================

@test "T-011: special characters in content → YAML special chars handled safely" {
    # YAML特殊文字を含むメッセージ
    SPECIAL_CONTENT="引用符: \"test\" と 'test'
改行を含む
コロン: key: value
ブレース: {key: value}
配列: [1, 2, 3]"

    run bash "$TEST_INBOX_WRITE" "ashigaru3" "$SPECIAL_CONTENT" "test_type" "other_sender"
    [ "$status" -eq 0 ]

    # 検証: 特殊文字が正しく保存・復元されること
    "$VENV_PYTHON" <<EOF
import yaml

with open('$TEST_INBOX_DIR/ashigaru3.yaml') as f:
    data = yaml.safe_load(f)

msg = data['messages'][0]

expected_content = '''引用符: "test" と 'test'
改行を含む
コロン: key: value
ブレース: {key: value}
配列: [1, 2, 3]'''

assert msg['content'] == expected_content, f'Content mismatch: {msg["content"]}'

print('T-011: PASS')
EOF
}

# =============================================================================
# T-012: inbox初期化 — ディレクトリ自動作成
# =============================================================================

@test "T-012: auto-create inbox directory → missing queue/inbox/ directory is created" {
    # queue/inbox/ ディレクトリを削除
    rm -rf "$TEST_INBOX_DIR"

    # ディレクトリが存在しないことを確認
    [ ! -d "$TEST_INBOX_DIR" ]

    # メッセージ書き込み
    run bash "$TEST_INBOX_WRITE" "ashigaru3" "自動作成テスト" "test_type" "other_sender"
    [ "$status" -eq 0 ]

    # ディレクトリとファイルが作成されていることを確認
    [ -d "$TEST_INBOX_DIR" ]
    [ -f "$TEST_INBOX_DIR/ashigaru3.yaml" ]

    # 内容検証
    "$VENV_PYTHON" <<EOF
import yaml

with open('$TEST_INBOX_DIR/ashigaru3.yaml') as f:
    data = yaml.safe_load(f)

assert len(data['messages']) == 1, 'Expected 1 message after auto-create'

print('T-012: PASS')
EOF
}

@test "T-013: lock directory is released after successful write" {
    run bash "$TEST_INBOX_WRITE" "ashigaru3" "lock release" "test_type" "other_sender"
    [ "$status" -eq 0 ]

    [ ! -d "$TEST_INBOX_DIR/ashigaru3.yaml.lock.d" ]
}

@test "T-014: lock directory is released after python failure" {
    rm -rf "$TEST_TMPDIR/.venv"
    mkdir -p "$TEST_TMPDIR/.venv/bin"
    cat > "$TEST_TMPDIR/.venv/bin/python3" <<'PYFAIL'
#!/usr/bin/env bash
exit 1
PYFAIL
    chmod +x "$TEST_TMPDIR/.venv/bin/python3"

    run bash "$TEST_INBOX_WRITE" "ashigaru3" "lock failure" "test_type" "other_sender"
    [ "$status" -ne 0 ]

    [ ! -d "$TEST_INBOX_DIR/ashigaru3.yaml.lock.d" ]
}

# =============================================================================
# T-015~T-018: 宛先検証 (cmd_391 / F390-1 是正の回帰テスト)
# =============================================================================

@test "T-015: long-option form (--to karo --from ashigaru1 ...) → rejected, no garbage file" {
    run bash "$TEST_INBOX_WRITE" --to karo --from ashigaru1 "msg" "type"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "REJECTED" ]]
    [[ "$output" =~ "long option" || "$output" =~ "flag" ]]

    # ゴミファイル --to.yaml が作られていないこと
    [ ! -f "$TEST_INBOX_DIR/--to.yaml" ]
}

@test "T-016: tmux pane name as target (multiagent:0.0) → rejected, no garbage file" {
    run bash "$TEST_INBOX_WRITE" "multiagent:0.0" "msg" "test_type" "ashigaru1"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "REJECTED" ]]
    [[ "$output" =~ "pane" ]]

    # ゴミファイル multiagent:0.0.yaml が作られていないこと
    [ ! -f "$TEST_INBOX_DIR/multiagent:0.0.yaml" ]
}

@test "T-017: nonexistent ashigaru number (ashigaru99) → rejected, no garbage file" {
    run bash "$TEST_INBOX_WRITE" "ashigaru99" "msg" "test_type" "ashigaru1"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "REJECTED" ]]

    [ ! -f "$TEST_INBOX_DIR/ashigaru99.yaml" ]
}

@test "T-018: known agent_id targets (shogun/karo/gunshi/ashigaruN) → all succeed" {
    for agent in shogun karo gunshi ashigaru1 ashigaru7; do
        run bash "$TEST_INBOX_WRITE" "$agent" "msg to $agent" "test_type" "other_sender"
        [ "$status" -eq 0 ]
        [ -f "$TEST_INBOX_DIR/$agent.yaml" ]
    done
}

@test "T-019: unknown non-flag, non-pane target → rejected with known-agent list in message" {
    run bash "$TEST_INBOX_WRITE" "totally_bogus_agent" "msg" "test_type" "ashigaru1"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "REJECTED" ]]
    [[ "$output" =~ "karo" ]]

    [ ! -f "$TEST_INBOX_DIR/totally_bogus_agent.yaml" ]
}

# =============================================================================
# T-020~T-022: バッククォート注入 (cmd_391 実装対象5 の回帰テスト)
# =============================================================================

@test "T-020: backtick-quoted content → not executed as shell command, stored verbatim" {
    rm -f "$TEST_TMPDIR/injected_marker"
    run bash "$TEST_INBOX_WRITE" "ashigaru3" "code sample: \`touch $TEST_TMPDIR/injected_marker\`" "test_type" "ashigaru1"
    [ "$status" -eq 0 ]

    # 注入されたコマンドが実行されていないこと
    [ ! -f "$TEST_TMPDIR/injected_marker" ]

    "$VENV_PYTHON" <<EOF
import yaml

with open('$TEST_INBOX_DIR/ashigaru3.yaml') as f:
    data = yaml.safe_load(f)

msg = data['messages'][0]
assert '\`touch' in msg['content'], f"Backtick content not preserved verbatim: {msg['content']!r}"
print('T-020: PASS')
EOF
}

@test "T-021: command-substitution-style \$(...) content → not executed, stored verbatim" {
    rm -f "$TEST_TMPDIR/injected_marker2"
    run bash "$TEST_INBOX_WRITE" "ashigaru3" "sub: \$(touch $TEST_TMPDIR/injected_marker2)" "test_type" "ashigaru1"
    [ "$status" -eq 0 ]

    [ ! -f "$TEST_TMPDIR/injected_marker2" ]

    "$VENV_PYTHON" <<EOF
import yaml

with open('$TEST_INBOX_DIR/ashigaru3.yaml') as f:
    data = yaml.safe_load(f)

msg = data['messages'][0]
assert '\$(touch' in msg['content'], f"Command-substitution content not preserved verbatim: {msg['content']!r}"
print('T-021: PASS')
EOF
}

@test "T-022: mixed single/double quotes in content → YAML stays valid, content preserved" {
    export MIXED_CONTENT='say "hello" and also '"'"'goodbye'"'"' with `backtick` and $(sub)'
    run bash "$TEST_INBOX_WRITE" "ashigaru3" "$MIXED_CONTENT" "test_type" "ashigaru1"
    [ "$status" -eq 0 ]

    # 期待値もenv var経由でpythonへ渡す（bash文字列埋め込みで検証コード自体が
    # 壊れるのを避けるため）
    INBOX_FILE="$TEST_INBOX_DIR/ashigaru3.yaml" "$VENV_PYTHON" -c '
import yaml, os

with open(os.environ["INBOX_FILE"]) as f:
    data = yaml.safe_load(f)

msg = data["messages"][0]
expected = os.environ["MIXED_CONTENT"]
actual = msg["content"]
assert actual == expected, "Mixed-quote content mismatch: %r != %r" % (actual, expected)
print("T-022: PASS")
'
}

# =============================================================================
# T-023: cli_adapter.sh 非致命化 (cmd_391 実装対象6 の回帰テスト)
# =============================================================================

@test "T-023: cli_adapter.sh unreadable → send to known agent still succeeds (rc=0)" {
    # setup()で張ったlibシンボリックリンクを外し、cli_adapter.shを読めない状態にする
    rm -f "$TEST_TMPDIR/lib"

    run bash "$TEST_INBOX_WRITE" "ashigaru3" "fallback send" "test_type" "ashigaru1"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "WARNING" ]]
    [ -f "$TEST_INBOX_DIR/ashigaru3.yaml" ]

    # フォールバック下でも未知宛先は引き続き拒否される
    run bash "$TEST_INBOX_WRITE" "ashigaru99" "should reject" "test_type" "ashigaru1"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "REJECTED" ]]
}

# =============================================================================
# T-024~T-035 (cmd399設計 §6-1 V-01~V-12): --body-file / --body-stdin
# =============================================================================

@test "T-024 (V-01): --body-file with backticks → stored verbatim, not evaluated" {
    rm -f "$TEST_TMPDIR/injected_marker_v01"
    printf 'code sample: `touch %s/injected_marker_v01`' "$TEST_TMPDIR" > "$TEST_TMPDIR/body_v01.txt"

    run bash "$TEST_INBOX_WRITE" "ashigaru3" --body-file "$TEST_TMPDIR/body_v01.txt" "test_type" "ashigaru1"
    [ "$status" -eq 0 ]
    [ ! -f "$TEST_TMPDIR/injected_marker_v01" ]

    "$VENV_PYTHON" <<EOF
import yaml
with open('$TEST_INBOX_DIR/ashigaru3.yaml') as f:
    data = yaml.safe_load(f)
msg = data['messages'][0]
assert '\`touch' in msg['content'], f"backtick not preserved verbatim: {msg['content']!r}"
print('T-024: PASS')
EOF
}

@test "T-025 (V-02): --body-file with \$(...) and \$VAR → stored verbatim, not expanded" {
    rm -f "$TEST_TMPDIR/injected_marker_v02"
    printf 'sub: $(touch %s/injected_marker_v02) and $HOME literally' "$TEST_TMPDIR" > "$TEST_TMPDIR/body_v02.txt"

    run bash "$TEST_INBOX_WRITE" "ashigaru3" --body-file "$TEST_TMPDIR/body_v02.txt" "test_type" "ashigaru1"
    [ "$status" -eq 0 ]
    [ ! -f "$TEST_TMPDIR/injected_marker_v02" ]

    "$VENV_PYTHON" <<EOF
import yaml
with open('$TEST_INBOX_DIR/ashigaru3.yaml') as f:
    data = yaml.safe_load(f)
msg = data['messages'][0]
assert '\$(touch' in msg['content'], f"command substitution not preserved verbatim: {msg['content']!r}"
assert '\$HOME' in msg['content'], f"\$VAR not preserved verbatim: {msg['content']!r}"
print('T-025: PASS')
EOF
}

@test "T-026 (V-03): --body-file with trailing newline+space → byte-exact (regresses \$(cat) pitfall)" {
    printf 'body with trailing newline and space \n \n' > "$TEST_TMPDIR/body_v03.txt"
    EXPECTED_BYTES=$(wc -c < "$TEST_TMPDIR/body_v03.txt" | tr -d ' ')

    run bash "$TEST_INBOX_WRITE" "ashigaru3" --body-file "$TEST_TMPDIR/body_v03.txt" "test_type" "ashigaru1"
    [ "$status" -eq 0 ]

    INBOX_FILE="$TEST_INBOX_DIR/ashigaru3.yaml" SRC_FILE="$TEST_TMPDIR/body_v03.txt" "$VENV_PYTHON" -c '
import yaml, os
with open(os.environ["INBOX_FILE"]) as f:
    data = yaml.safe_load(f)
msg = data["messages"][0]
with open(os.environ["SRC_FILE"], "rb") as bf:
    expected = bf.read()
actual = msg["content"].encode("utf-8")
assert actual == expected, f"byte mismatch: expected {expected!r}, got {actual!r}"
print("T-026: PASS")
'
}

@test "T-027 (V-04): --body-file with multiple lines → newlines preserved" {
    printf 'line1\nline2\nline3' > "$TEST_TMPDIR/body_v04.txt"

    run bash "$TEST_INBOX_WRITE" "ashigaru3" --body-file "$TEST_TMPDIR/body_v04.txt" "test_type" "ashigaru1"
    [ "$status" -eq 0 ]

    "$VENV_PYTHON" <<EOF
import yaml
with open('$TEST_INBOX_DIR/ashigaru3.yaml') as f:
    data = yaml.safe_load(f)
msg = data['messages'][0]
assert msg['content'] == 'line1\nline2\nline3', f"multiline mismatch: {msg['content']!r}"
print('T-027: PASS')
EOF
}

@test "T-028 (V-05): --body-file with mixed quotes and backslash → all preserved" {
    printf '%s' 'say "hello" and '"'"'goodbye'"'"' with \backslash\' > "$TEST_TMPDIR/body_v05.txt"

    run bash "$TEST_INBOX_WRITE" "ashigaru3" --body-file "$TEST_TMPDIR/body_v05.txt" "test_type" "ashigaru1"
    [ "$status" -eq 0 ]

    INBOX_FILE="$TEST_INBOX_DIR/ashigaru3.yaml" SRC_FILE="$TEST_TMPDIR/body_v05.txt" "$VENV_PYTHON" -c '
import yaml, os
with open(os.environ["INBOX_FILE"]) as f:
    data = yaml.safe_load(f)
msg = data["messages"][0]
with open(os.environ["SRC_FILE"], "rb") as bf:
    expected = bf.read().decode("utf-8")
actual = msg["content"]
assert actual == expected, "mismatch: expected %r, got %r" % (expected, actual)
print("T-028: PASS")
'
}

@test "T-029 (V-06a): --body-stdin with backticks/\$(...)/quotes → byte-exact via heredoc" {
    run bash "$TEST_INBOX_WRITE" "ashigaru3" --body-stdin "test_type" "ashigaru1" <<'BODYEOF'
backtick `touch marker` and sub $(touch marker2) and "double" and 'single'
BODYEOF
    [ "$status" -eq 0 ]

    "$VENV_PYTHON" <<EOF
import yaml
with open('$TEST_INBOX_DIR/ashigaru3.yaml') as f:
    data = yaml.safe_load(f)
msg = data['messages'][0]
expected = "backtick \`touch marker\` and sub \$(touch marker2) and \"double\" and 'single'\n"
assert msg['content'] == expected, f"stdin mismatch: {msg['content']!r}"
print('T-029: PASS')
EOF
}

@test "T-030 (V-06b): --body-stdin with trailing newline → byte-exact (regresses \$(cat) pitfall)" {
    run bash "$TEST_INBOX_WRITE" "ashigaru3" --body-stdin "test_type" "ashigaru1" <<'BODYEOF'
line with trailing blank line follows

BODYEOF
    [ "$status" -eq 0 ]

    "$VENV_PYTHON" <<EOF
import yaml
with open('$TEST_INBOX_DIR/ashigaru3.yaml') as f:
    data = yaml.safe_load(f)
msg = data['messages'][0]
expected = "line with trailing blank line follows\n\n"
assert msg['content'] == expected, f"stdin trailing-newline mismatch: {msg['content']!r}"
print('T-030: PASS')
EOF
}

@test "T-031 (V-07): --body-file with unreadable path → exit non-zero, dedicated hint, no inbox created" {
    run bash "$TEST_INBOX_WRITE" "ashigaru3" --body-file "$TEST_TMPDIR/does_not_exist.txt" "test_type" "ashigaru1"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "--body-file" ]]
    [ ! -f "$TEST_INBOX_DIR/ashigaru3.yaml" ]
}

@test "T-032 (V-08): --body-file with no path argument → exit non-zero" {
    run bash "$TEST_INBOX_WRITE" "ashigaru3" --body-file "test_type" "ashigaru1"
    [ "$status" -ne 0 ]
}

@test "T-033 (V-09): positional (legacy) call still succeeds unchanged (backward-compat regression)" {
    run bash "$TEST_INBOX_WRITE" "ashigaru3" "legacy positional message" "test_type" "ashigaru1"
    [ "$status" -eq 0 ]

    "$VENV_PYTHON" <<EOF
import yaml
with open('$TEST_INBOX_DIR/ashigaru3.yaml') as f:
    data = yaml.safe_load(f)
msg = data['messages'][0]
assert msg['content'] == 'legacy positional message'
print('T-033: PASS')
EOF
}

@test "T-034 (V-10): --body-file with unknown target → rejected by existing target validation, no garbage file" {
    printf 'hello' > "$TEST_TMPDIR/body_v10.txt"
    run bash "$TEST_INBOX_WRITE" "ashigaru99" --body-file "$TEST_TMPDIR/body_v10.txt" "test_type" "ashigaru1"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "REJECTED" ]]
    [ ! -f "$TEST_INBOX_DIR/ashigaru99.yaml" ]
}

@test "T-035 (V-11): --body-file with self-send (from==target) → rejected" {
    printf 'hello' > "$TEST_TMPDIR/body_v11.txt"
    run bash "$TEST_INBOX_WRITE" "karo" --body-file "$TEST_TMPDIR/body_v11.txt" "test_type" "karo"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "REJECTED" ]]
}

@test "T-036 (V-12): --body-file with empty file → exit non-zero (G399-3), no inbox message added" {
    : > "$TEST_TMPDIR/body_empty.txt"
    run bash "$TEST_INBOX_WRITE" "ashigaru3" --body-file "$TEST_TMPDIR/body_empty.txt" "test_type" "ashigaru1"
    [ "$status" -ne 0 ]

    if [ -f "$TEST_INBOX_DIR/ashigaru3.yaml" ]; then
        "$VENV_PYTHON" <<EOF
import yaml
with open('$TEST_INBOX_DIR/ashigaru3.yaml') as f:
    data = yaml.safe_load(f)
assert len(data.get('messages', [])) == 0, "empty body must not create a message"
print('T-036: PASS')
EOF
    fi
}

@test "T-037: --body-stdin with empty stdin → exit non-zero (G399-3 applied symmetrically)" {
    run bash "$TEST_INBOX_WRITE" "ashigaru3" --body-stdin "test_type" "ashigaru1" < /dev/null
    [ "$status" -ne 0 ]
}

@test "T-040 (cmd_399-C / gunshi QC399B-1): --body-stdin leaves no temp file behind on success" {
    # gunshi's measurement method: empty TMPDIR, send, count files after.
    # inbox_write.sh's mktemp honors $TMPDIR, so a leaked capture file
    # would land here. Pre-fix, the EXIT trap installed for cleanup was
    # overwritten by `trap _release_lock EXIT` inside the retry loop and
    # then disarmed by `trap - EXIT` right after, so it never ran on the
    # normal success path and this file was left behind.
    export TMPDIR="$TEST_TMPDIR/tmpdir_probe_success"
    mkdir -p "$TMPDIR"

    run bash "$TEST_INBOX_WRITE" "ashigaru3" --body-stdin "test_type" "ashigaru1" <<'BODYEOF'
cmd_399-C temp file cleanup regression body
BODYEOF
    [ "$status" -eq 0 ]

    leftover_count=$(find "$TMPDIR" -maxdepth 1 -type f | wc -l)
    [ "$leftover_count" -eq 0 ]
}

@test "T-041 (cmd_399-C): --body-stdin leaves no temp file behind when rejected after capture" {
    # --body-stdin captures stdin into the temp file BEFORE target
    # validation runs (so a slow subprocess can't drain stdin first).
    # An unknown target still triggers that capture, then exits 1 via the
    # REJECTED path — cleanup must fire here too, not just on success.
    export TMPDIR="$TEST_TMPDIR/tmpdir_probe_reject"
    mkdir -p "$TMPDIR"

    run bash "$TEST_INBOX_WRITE" "ashigaru99" --body-stdin "test_type" "ashigaru1" <<'BODYEOF'
this send should be rejected before ever reaching python
BODYEOF
    [ "$status" -ne 0 ]
    [[ "$output" =~ "REJECTED" ]]

    leftover_count=$(find "$TMPDIR" -maxdepth 1 -type f | wc -l)
    [ "$leftover_count" -eq 0 ]
}

@test "T-038 (G399-2): successful --body-file write prints msg_id and byte count to stdout" {
    printf 'hello world' > "$TEST_TMPDIR/body_v38.txt"
    EXPECTED_BYTES=$(wc -c < "$TEST_TMPDIR/body_v38.txt" | tr -d ' ')

    run bash "$TEST_INBOX_WRITE" "ashigaru3" --body-file "$TEST_TMPDIR/body_v38.txt" "test_type" "ashigaru1"
    [ "$status" -eq 0 ]
    [[ "$output" =~ msg_[0-9] ]]
    [[ "$output" =~ " $EXPECTED_BYTES" ]]
}

@test "T-039 (cmd_399-B / gunshi QC399A-1): --body-stdin retries safely when attempt 1's python fails" {
    # Reproduces the exact scenario from the QC finding: attempt 1's python
    # call drains stdin then fails for an unrelated reason; attempt 2 must
    # still see the full body, not an already-drained stdin. Pre-fix, this
    # made attempt 2+ report the misleading "ERROR: body is empty" instead
    # of the true attempt-1 failure reason.
    rm -f "$TEST_TMPDIR/.venv"
    mkdir -p "$TEST_TMPDIR/.venv/bin"
    COUNTER_FILE="$TEST_TMPDIR/py_attempt_count"
    echo 0 > "$COUNTER_FILE"
    cat > "$TEST_TMPDIR/.venv/bin/python3" <<WRAP
#!/usr/bin/env bash
count=\$(cat "$COUNTER_FILE")
count=\$((count + 1))
echo "\$count" > "$COUNTER_FILE"
if [ "\$count" -eq 1 ]; then
    # Drain whatever is left on our stdin (mirrors the real python process
    # consuming sys.stdin before failing) then simulate an unrelated error.
    cat >/dev/null 2>&1 || true
    echo "SIMULATED FIRST-ATTEMPT FAILURE (unrelated to body content)" >&2
    exit 1
fi
exec "$VENV_PYTHON" "\$@"
WRAP
    chmod +x "$TEST_TMPDIR/.venv/bin/python3"

    BODY="cmd_399-B regression body"
    run bash "$TEST_INBOX_WRITE" "ashigaru3" --body-stdin "test_type" "ashigaru1" <<BODYEOF
$BODY
BODYEOF

    [ "$status" -eq 0 ]
    [ "$(cat "$COUNTER_FILE")" -ge 2 ]
    [[ ! "$output" =~ "body is empty" ]]

    "$VENV_PYTHON" <<EOF
import yaml
with open('$TEST_INBOX_DIR/ashigaru3.yaml') as f:
    data = yaml.safe_load(f)
msg = data['messages'][0]
assert msg['content'] == "$BODY\n", f"content mismatch after retry: {msg['content']!r}"
print('T-039: PASS')
EOF
}
