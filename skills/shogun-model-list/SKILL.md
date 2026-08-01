---
name: shogun-model-list
description: >
  All AI CLI tools × available models × required subscriptions × Bloom max capability.
  Reference table for choosing which models to use in multi-agent-shogun.
  Trigger: "model list", "what models", "model comparison", "which models can I use",
  "モデル一覧", "モデル比較", "どのモデルが使える"
---

# /shogun-model-list — Model Capability Reference

## Overview

Displays a complete reference table of all AI CLI tools, models, required subscriptions,
and maximum Bloom cognitive level per model. Use this before configuring `capability_tiers`
in `config/settings.yaml`.

## When to Use

- "What models can I use with my subscription?"
- "Which model handles L5 tasks?"
- "Compare Claude vs Codex model tiers"
- "Show me all models" / "モデル一覧"
- Before running `/shogun-bloom-config` to understand the landscape

## Instructions

Output the reference tables below directly to the user. No tool calls required.

---

## Bloom's Taxonomy — Quick Reference

| Level | Category | Task Examples |
|-------|----------|---------------|
| L1 | Remember | File copy, template apply, data format |
| L2 | Understand | Summarize, explain, translate |
| L3 | Apply | Implement known patterns, generate boilerplate |
| L4 | Analyze | Debug, code review, root cause analysis |
| L5 | Evaluate | Architecture review, design trade-off judgment |
| L6 | Create | Novel architecture, requirements design, strategy |

---

## Claude Code (Anthropic)

Claude 5世代（Sonnet 5 / Opus 5 / Fable 5）+ Haiku 4.5 が現行ラインナップ（2026-08-01時点）。
出典: platform.claude.com/docs/en/about-claude/pricing、anthropic.com/news/claude-sonnet-5、
claude.com/pricing（いずれも一次情報、2026-08-01取得）。

> **claude-mythos-5** という Project Glasswing 参加者限定モデルが別途存在する（本環境での利用可否は未確認のため、下表には正式収載せず本注記に留める）。

### Subscription Plans

| Plan | Monthly | Sonnet 5 | Opus 5 | Fable 5 | Haiku 4.5 | Extended Thinking |
|------|---------|----------|--------|---------|-----------|--------------------|
| Free | $0 | ✓ (デフォルト) | ✗ | ✗ | ✓ | 未確認（一次資料でプラン別の可否を断定できず） |
| Pro | $20/月（年払い$17/月） | ✓ (デフォルト) | ✓ | △ 2026-07-20よりクレジット制（$100分の一度きり付与後はAPI従量課金） | ✓ | ✓ |
| Max 5x | $100/月 | ✓ | ✓ | ✓（通常利用枠の50%） | ✓ | ✓ |
| Max 20x | $200/月 | ✓ | ✓ | ✓（通常利用枠の50%） | ✓ | ✓ |

> **プラン差別化の変更点**: 旧世代（Opus 4.6時代）はPro/Max全プランで主要モデルが横並びだったが、
> Fable 5（Mythos-class最上位）に限り「Maxはサブスク内包・Proはクレジット消化後API従量」という
> プラン間差別化が新規導入された。Sonnet 5 / Opus 5 / Haiku 4.5 は従来通り横並び。

### Claude Models × Bloom Capability

| Model | Bloom Max | Best For | Notes |
|-------|-----------|----------|-------|
| `claude-haiku-4-5-20251001` | **L3** | High-volume L1-L3 tasks, fast responses | $1/$5/M; SWE-bench 73.3%（変更なし）; extended thinking available |
| `claude-sonnet-5` | **L5** | Code review, analysis, orchestration | $2/$10/M（導入価格、2026-08-31まで）→$3/$15/M（2026-09-01以降）; SWE-bench Pro 63.2%（Sonnet 4.6比 +5.1pt）, Terminal-Bench 2.1 80.4%, OSWorld-Verified 81.2%, HLE(with tools) 57.4%; 1Mコンテキスト |
| `claude-opus-5` | **L6** | Novel design, strategy, architecture | $5/$25/M（Opus 4.8から据え置き）; 具体的ベンチマーク数値は一次資料未公開（定性的に「非連続的な性能向上」「Fable 5に近い性能を半額で」と記述）; 1Mコンテキスト（デフォルト最大）、max output 128K、thinkingデフォルトON |
| `claude-fable-5` | **L6超**（Mythos-class、Bloom L6内の最上位という別枠扱い） | 最高難度タスク、長期地平のエージェント作業・深い推論 | $10/$50/M; Mythos-classの一般公開初弾。二次情報ではSWE-bench Pro 80.3%・Verified ~95%との報告あり（一次資料未確認）。Opus 4.8比+10%超（一部指標、二次情報）。サイバーセキュリティ・研究生物学の領域は対象外（安全分類器が作動しrefusalで拒否されうる） |

> **Fast mode**（研究プレビュー、Opus 5のみAPI限定）: **$10/MTok input, $50/MTok output**
> （一次資料 `pricing` ページの正式表記。二次情報の一部に「$10/$25」という誤記があるため要注意）。
>
> 参考: Claude 4.7以降＋Mythos系は新トークナイザーを使用し、同じテキストでも旧世代比+約30%トークン数になる（出力量比較時の注意点）。

### Fixed Agent Assignments (Recommended)

| Agent | Recommended Model | settings.yaml 設定値（bare alias） | Bloom Use | Reason |
|-------|------------------|-----------------------------------|-----------|--------|
| Shogun (You) | `claude-opus-5` | `opus` | L6 | Strategic decisions, final review. 価格据え置きで性能向上のためコスト増なしでアップグレード可能。 |
| Karo (Manager) | `claude-sonnet-5` | `sonnet` | L4-L5 | Task orchestration; Terminal-Bench/OSWorldなど実行系タスクで4.6比大幅改善、「交通整理」役割に合致。2026-09-01以降は$3/$15/Mに単価上昇する点は運用コストとして留意。 |
| Gunshi (Strategist) | `claude-opus-5`（予算許容時のみ、深いQC/アーキテクチャ評価で `claude-fable-5` をオプション検討） | `opus` | L5-L6 | Deep QC, architecture evaluation. Fable 5は$10/$50と高額かつPro相当プランはクレジット制限があるため常用は非推奨。 |
| Ashigaru 1–7 | Configured via `capability_tiers` | — | L1-L3 | Workers — routed by Bloom level. Haiku 4.5に変更が無いため既存ルーティングへの影響は小さい。 |

> **注意（`lib/cli_adapter.sh` 整合性・足軽2号監査より発見、cmd_394（足軽4号）にて解消済み）**:
> - 旧問題: `normalize_opencode_model()` の `opus`/`sonnet` エイリアスおよび `claude-opus-5`/
>   `claude-sonnet-5`/`claude-fable-5` の明示ID指定が、`cli: opencode` 経路で `anthropic/claude-opus-4-6`
>   等の旧世代へハードコード変換されていた（`claude-opus-5`等向けのcase未追加のため）。
> - 旧問題: `cli: cursor` のデフォルトモデルも `claude-sonnet-4-6`（旧世代）がハードコードされていた。
> - **cmd_394で解消**: `lib/cli_adapter.sh` の `normalize_opencode_model()` に `claude-opus-5`/
>   `claude-sonnet-5`/`claude-fable-5` のcaseを追加（`opus`/`sonnet`エイリアスもClaude 5世代へ更新）。
>   Cursor既定モデルも `claude-sonnet-5` へ更新。裏取り一次情報: OpenRouter (`openrouter.ai/anthropic`)
>   および models.dev（OpenCodeが参照するモデルレジストリ）で `anthropic/claude-opus-5` 等のID形式を、
>   Cursor公式ドキュメント（`cursor.com/docs/models/claude-opus-5`等）でbare ID `claude-sonnet-5`等を
>   確認済み（2026-08-01）。Claude Code経路（bare alias `opus`/`sonnet`の素通し）は変更なし。
> - **新規発見（本タスクの射程外・要別途対応）**: `lib/cli_adapter.sh` 冒頭の
>   `CLI_ADAPTER_ALLOWED_CLIS` が2行連続で再代入されており（1行目に`cursor`を含む版、2行目に
>   `antigravity`を含む版）、2行目が1行目を上書きするため `cursor` が実行時に許可リストから
>   欠落し、`get_cli_type()` が常に `cursor` を無効と判定して `claude` にフォールバックする
>   （＝Cursor既定モデルの本修正は現状 到達不能）。本タスクの射程（L51-76, L469-473）外のため
>   修正は見送り、家老へ別途報告。
> - **新規発見その2（同じく射程外・要別途対応）**: `scripts/build_instructions.sh` 内に
>   `normalize_opencode_model()` の Python 再実装（同名関数、L444-458付近）が存在し、
>   こちらは今回のcmd_394で更新していないため `opus`/`sonnet` エイリアスが依然
>   `anthropic/claude-opus-4-6`/`anthropic/claude-sonnet-4-6`（旧世代）にハードコード変換される。
>   `build_instructions.sh` 経由で生成されるOpenCode向け設定は本タスク後も旧世代のまま。
>   本タスクの射程外のため修正は見送り、家老へ別途報告。

---

## OpenAI Codex CLI

> ⚠️ **鮮度不明**（2026-08-01時点、足軽2号監査）: 複数の二次情報源（cloudzero.com, verdent.ai,
> uibakery.io 等）から、(1) 課金体系がメッセージ単位からトークン/クレジット単位へ移行した可能性、
> (2) Pro プランが Pro 5x/20x に分割された可能性、(3) `gpt-5.4` 系等のより新しい世代が存在する可能性、
> (4) 対象プランが Business/Edu/Enterprise まで拡大した可能性、が示唆されている。ただし一次情報源
> （help.openai.com）へのアクセスが本環境から HTTP 403 で失敗し裏取りできなかったため、**捏造回避の
> 原則に従い下表の数値・モデル名は現行維持とし、「要更新の疑いあり」という所見のみ記載する**。
> 次工程で公式ドキュメントを直接確認のうえ書き換えることを推奨。

### Subscription Plans

| Plan | Monthly | Spark | gpt-5.3-codex | codex-mini | codex-max |
|------|---------|-------|---------------|------------|-----------|
| Free / Go ($8) | $0–$8 | ✗ | ✗ (limited) | ✗ | ✗ |
| Plus | $20 | ✗ (**Pro only**) | ✓ | ✓ | ✓ |
| Pro | $200 | ✓ | ✓ | ✓ | ✓ |

> **gpt-5.3-codex-spark requires ChatGPT Pro ($200).** ChatGPT Plus ($20) does NOT include Spark.

### Codex Models × Bloom Capability

| Model | Bloom Max | Best For | Notes |
|-------|-----------|----------|-------|
| `gpt-5.3-codex-spark` | **L3** | High-volume L1-L3 tasks at 1000+ tok/sec | Separate quota from gpt-5.3-codex; blazing fast |
| `gpt-5-codex-mini` | **L2** | Minimal quota usage for trivial tasks | Lightweight alternative to Spark |
| `gpt-5.3-codex` | **L4** | Analysis, debugging, code review | Standard workhorse |
| `gpt-5.1-codex-max` | **L5** | Complex analysis, design evaluation | Highest Codex capability |

> **L6 gap**: No Codex model reliably handles novel creative design (L6). For L6 tasks, Claude Opus is recommended.

---

## Capability Summary (All Models, Cross-CLI)

| Model | CLI | Bloom Max | Min Subscription | Notes |
|-------|-----|-----------|-----------------|-------|
| `gpt-5-codex-mini` | Codex CLI | L2 | ChatGPT Plus | Lightweight, minimal quota（鮮度不明、上記Codexセクション注記参照） |
| `claude-haiku-4-5-20251001` | Claude Code | **L3** | Claude Free | Best Claude cost-efficiency; SWE-bench 73.3% |
| `gpt-5.3-codex-spark` | Codex CLI | L3 | **ChatGPT Pro** | 1000+ tok/s; Terminal-Bench 58.4%（鮮度不明） |
| `gpt-5.3-codex` | Codex CLI | L4 | ChatGPT Plus | Terminal-Bench 77.3%; 400K+ context（鮮度不明） |
| `claude-sonnet-5` | Claude Code | L5 | Claude Free | $2/$10/M（導入価格）→$3/$15/M（2026-09-01以降）; SWE-bench Pro 63.2%; 1M context |
| `gpt-5.1-codex-max` | Codex CLI | L5 | ChatGPT Plus | Highest Codex capability（鮮度不明） |
| `claude-opus-5` | Claude Code | L6 | Claude Pro | $5/$25/M（据え置き）; 具体的ベンチマーク数値は一次資料未公開; reserve for true L6 tasks |
| `claude-fable-5` | Claude Code | L6超（Mythos-class） | Claude Max（Proはクレジット制） | $10/$50/M; 最上位モデル、最高難度タスク向け。サイバーセキュリティ・研究生物学の領域は対象外（安全分類器が作動しrefusalで拒否されうる） |

---

## Next Step

To generate a ready-to-paste `capability_tiers` YAML for your subscription:

```
/shogun-bloom-config
```

Or tell the Shogun: "set up capability tiers for my subscription"
