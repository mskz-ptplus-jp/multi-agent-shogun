---
name: inbox-write
description: 別エージェントのinboxにメッセージを送信する。agent-to-agent通信の唯一の手段。
---

他のエージェントにメッセージを送るには、必ずこのスキルを使うこと。
tmux send-keys で直接メッセージを送ることは禁止。

## 使い方

```bash
bash scripts/inbox_write.sh <target_agent> --body-file <path_to_body_file> <type> <from>
```

本文はまずファイルへ書き(Claude Codeエージェントなら Write ツールでよい。シェルを一切通らぬ)、
そのパスを渡すこと。バッククォート・`$(...)`・`$VAR`・引用符が本文中にあっても
シェルに晒されないため壊れない。

### type 一覧

| type | 用途 |
|------|------|
| `cmd_new` | 新規コマンド（shogun→karo） |
| `task_assigned` | タスク割り当て（karo→ashigaru） |
| `report_received` | 作業完了報告（ashigaru→karo/gunshi） |
| `clear_command` | セッションリセット指示 |
| `model_switch` | モデル切り替え指示 |

### 例

```bash
bash scripts/inbox_write.sh karo --body-file /tmp/body.txt cmd_new shogun
bash scripts/inbox_write.sh ashigaru3 --body-file /tmp/body.txt task_assigned karo
bash scripts/inbox_write.sh gunshi --body-file /tmp/body.txt report_received ashigaru5
```

(`/tmp/body.txt`にはそれぞれ「cmd_048を書いた。実行せよ。」「タスクYAMLを読んで作業開始せよ。」
「足軽5号、任務完了。品質チェックを仰ぎたし。」を書いておく。)
