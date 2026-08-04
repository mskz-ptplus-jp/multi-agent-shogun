#!/usr/bin/env python3
"""
report YAML欠落検知(cmd_407 → 改良cmd_407 v2)。

背景: 2026-08-04、足軽3・4・7号の queue/reports/{agent}_report.yaml が
Read全文→Write全文書き直しの誤用により、過去entryを大きく失う事故が
起きた(queue/inbox/karo.yaml 2026-08-04T12:07:14着、軍師の具申より)。
書き方自体は是正されたが、失われた過去entryは復元されない。同種の
欠落(将来また別の誤用で起きうる)に人手を介さず気づけるよう、機械検査を
二本立てで設ける。

検査1(単調増加チェック・主): `run/report_entry_counts.json` に各エージェントの
entry数の控えを持ち、走行のたびに前回値と現在値を比べる。
一件でも*減っておれば*その場で警告する(報告YAMLは追記のみと定めたため、
正常なら数は増える一方のはず)。inboxの残存件数という縮む分母に依らぬため、
時が経っても鈍らない。控えの初回値は「その時点の現在値」をそのまま書き込む
ため、控え作成前に既に起きていた欠落(2026-08-04の事故で失われた足軽4・7号の分)
を過去に遡って検出することはない(既知の事故として扱い、以後の増減のみを見る)。

改良v3(cmd_407改良二度目・軍師の実験で見つかった2つの穴を塞ぐ):
  穴(一) 控え自体の消失: `run/` は .gitignore で無視されているため控えファイルも
    それが守るべき報告YAMLと同じくらい脆い。控えが丸ごと消えると、既知の全agentが
    一斉に「初めて見る名(newly_initialized)」として現れ、「正常な新規」と区別が
    つかず黙って通っていた。同時発生数が mass_init_threshold(既定1)を超えたら
    「控え消失の疑い」として警告する(1名ずつの自然な新規agent追加と、複数名同時の
    リセットは、件数で判別できる)。
  穴(二) 減少検知後の鳴り止み: 減少を検知した後に控えを今の(減った)値で上書き
    していたため、次の走行では差が消え「異常なし」に戻っていた。以後、減少を
    検知したagentの控えは更新せず前回の(高い)値のまま残す。原因が直らぬ限り
    次回以降も同じ差が再検知され、鳴り続ける。

検査2(entry数 vs report_received数・従来・副): queue/reports/{agent}_report.yaml の
top-level task_id:出現数(entry数)と、queue/inbox/*.yaml に残る
type: report_received かつ from: {agent} のメッセージ数を突き合わせる。
検査1は「これから起きる欠け」を捕まえるのに対し、検査2は「今まさに起きている
大きな欠け」を分母縮小前に捕まえられる。二つは補い合う(軍師の指摘、
queue/inbox/karo.yaml 2026-08-04T12:18:17着)。

自動修正はしない。警告のみ。
"""

import argparse
import json
import re
import sys
from pathlib import Path

import yaml

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_INBOX_DIR = REPO_ROOT / "queue" / "inbox"
DEFAULT_REPORTS_DIR = REPO_ROOT / "queue" / "reports"
DEFAULT_COUNTS_PATH = REPO_ROOT / "run" / "report_entry_counts.json"

# 足軽1〜7号・軍師・家老を検査対象とする。軍師・家老が対象外だったこと
# ((一)の穴)自体が本日の教訓であった——poc10の10社が枠外に在った一件と同じ形。
DEFAULT_AGENTS = [f"ashigaru{i}" for i in range(1, 8)] + ["gunshi", "karo"]

# 報告YAMLのファイル名は基本 "{agent}_report.yaml" だが、家老のみ命名が異なる
# (家老は足軽/軍師のような追記式の報告ログを持たず、単発の自己再自覚報告
# queue/reports/karo_self_check.yaml のみを持つ)。
REPORT_FILENAME_OVERRIDES = {
    "karo": "karo_self_check.yaml",
}

# entry(=1件の報告)を示す行のパターン。足軽1〜7号・軍師の報告YAMLは
# "---"区切りの複数文書ログで、各文書の先頭に無インデントの "task_id:" が立つ。
# 家老の karo_self_check.yaml のみ単一文書で "report:" キー配下に
# 2階インデントの "task_id:" が立つため、家老だけ緩めたパターンを用いる
# (家老のファイルにはネストした偽陽性となる "task_id:" が他に無いため安全)。
DEFAULT_ENTRY_PATTERN = re.compile(r"^task_id:")
ENTRY_PATTERN_OVERRIDES = {
    "karo": re.compile(r"^\s+task_id:"),
}

# 閾値: 差が3件以上、または entry数が完了報告数の半分未満なら警告とする。
# 理由: 1〜2件の差は「まだgunshiへの報告が処理中」等の正常なタイムラグでも
# 起こりうるが、3件以上の差、または半分未満という大きな欠けは通常の
# タイムラグでは説明しづらく、実際の事故(cmd_407)でも足軽4号(entry2件/
# 完了報告6件・差4)・7号(entry5件/完了報告9件・差4)の双方でこの基準を
# 超えていた。
DEFAULT_DIFF_THRESHOLD = 3
DEFAULT_RATIO_THRESHOLD = 0.5

# 穴(一)の閾値: 一度の走行で同時に「新規初期化」されたagent数がこれを超えたら
# 「控え(run/report_entry_counts.json)そのものが失われた/作り直された」疑いとして
# 警告する。1名の新規追加(新しいagentが加わった)は正常だが、複数名が同時に
# 「初めて見る名」として現れるのは、控えファイルの消失・全初期化でなければ
# 起こりにくい(軍師の実験: 控え喪失で9件すべてが同時にnewly_initializedと
# なった一件より)。
DEFAULT_MASS_INIT_THRESHOLD = 1


def load_yaml(path):
    with open(path, "r", encoding="utf-8") as f:
        return yaml.safe_load(f) or {}


def report_path_for(agent, reports_dir=DEFAULT_REPORTS_DIR):
    filename = REPORT_FILENAME_OVERRIDES.get(agent, f"{agent}_report.yaml")
    return Path(reports_dir) / filename


def count_report_entries(report_path, agent=None):
    """report YAML内のentry数を行走査で数える。

    YAMLとして完全にparseせず行走査で数えるのは、報告YAMLが
    '---'区切りの複数文書ログであり、壊れた末尾文書があっても
    それより前のentryを数え損ねないようにするため。
    """
    report_path = Path(report_path)
    if not report_path.exists():
        return None
    pattern = ENTRY_PATTERN_OVERRIDES.get(agent, DEFAULT_ENTRY_PATTERN)
    n = 0
    with open(report_path, "r", encoding="utf-8") as f:
        for line in f:
            if pattern.match(line):
                n += 1
    return n


def collect_entry_counts(reports_dir, agents):
    """agents各々の現在のentry数を集める({agent: entry_count})。

    報告YAML未生成(まだ一度も報告していない)のagentは結果に含めない。
    """
    counts = {}
    for agent in agents:
        entry_count = count_report_entries(report_path_for(agent, reports_dir), agent=agent)
        if entry_count is None:
            continue
        counts[agent] = entry_count
    return counts


def load_baseline(counts_path):
    counts_path = Path(counts_path)
    if not counts_path.exists():
        return {}
    with open(counts_path, "r", encoding="utf-8") as f:
        return json.load(f)


def save_baseline(counts_path, baseline):
    counts_path = Path(counts_path)
    counts_path.parent.mkdir(parents=True, exist_ok=True)
    with open(counts_path, "w", encoding="utf-8") as f:
        json.dump(baseline, f, ensure_ascii=False, indent=2, sort_keys=True)
        f.write("\n")


def check_monotonic_increase(
    reports_dir=DEFAULT_REPORTS_DIR,
    agents=None,
    counts_path=DEFAULT_COUNTS_PATH,
    mass_init_threshold=DEFAULT_MASS_INIT_THRESHOLD,
):
    """entry数が控え(前回値)より減っていないかを確認し、控えを現在値へ更新する。

    戻り値: (decreases, newly_initialized, mass_reset_suspected)
      decreases: [{"agent", "previous", "current", "diff"}, ...] (現在値が前回値を下回った分)
        減少を検知したagentの控えは、あえて更新しない(前回の高い値のまま残す)。
        原因が直っていなければ、次回の走行でも同じ差が再検知され、鳴り続ける
        (穴(二)への手当て——一度上書きしてしまうと差が消え、次回「異常なし」に
        戻ってしまうため)。
      newly_initialized: 今回はじめて控えに載ったagent名のリスト
        (控えが無い状態からの初回走行、またはagent新規追加時。個々の比較の
        しようがないため決算(decreases)としては警告しないが、mass_init_threshold
        件を超えて同時に発生した場合は mass_reset_suspected で別途警告する)
      mass_reset_suspected: bool。newly_initializedの件数が mass_init_threshold を
        超えた場合True(穴(一)への手当て——控えファイルの消失・全初期化を
        「正常な新規agent追加」と取り違えない)。この場合もnewly_initialized分は
        控えへ記録する(=今後は既知として扱い、黙らせる。軍師の原則「直せぬ
        過去分は既知として控えへ記し、黙らせてよい」に従う。ただし今回の走行は
        必ず一度警告する)。
    """
    agents = agents or DEFAULT_AGENTS
    current_counts = collect_entry_counts(reports_dir, agents)
    baseline = load_baseline(counts_path)

    decreases = []
    newly_initialized = []
    updated_baseline = dict(baseline)

    for agent, current in current_counts.items():
        if agent not in baseline:
            newly_initialized.append(agent)
            updated_baseline[agent] = current
        else:
            previous = baseline[agent]
            if current < previous:
                decreases.append({
                    "agent": agent,
                    "previous": previous,
                    "current": current,
                    "diff": previous - current,
                })
                # 控えは更新しない(前回の高い値のまま残す) — 穴(二)への手当て
            else:
                updated_baseline[agent] = current

    mass_reset_suspected = len(newly_initialized) > mass_init_threshold

    save_baseline(counts_path, updated_baseline)
    return decreases, newly_initialized, mass_reset_suspected


def check_report_integrity(
    reports_dir=DEFAULT_REPORTS_DIR,
    inbox_dir=DEFAULT_INBOX_DIR,
    agents=None,
    diff_threshold=DEFAULT_DIFF_THRESHOLD,
    ratio_threshold=DEFAULT_RATIO_THRESHOLD,
):
    """各agentについて、report YAMLのentry数と完了報告(report_received)送信数を
    突き合わせ、entry数が著しく少ないものを検出する(従来検査・検査2)。

    戻り値: (mismatches, note)
      mismatches: [{"agent", "entry_count", "report_received_count", "diff"}, ...]
      note: 検査を実施できなかった場合の理由(str)。実施できた場合はNone。
    """
    reports_dir = Path(reports_dir)
    agents = agents or DEFAULT_AGENTS

    if not reports_dir.exists():
        return [], f"報告ディレクトリが見当たらない({reports_dir})。検査を実施できなかった。"

    received_counts = count_report_received(inbox_dir)

    mismatches = []
    for agent in agents:
        entry_count = count_report_entries(report_path_for(agent, reports_dir), agent=agent)
        if entry_count is None:
            continue  # 報告YAMLが未生成(まだ一度も報告していない)は対象外
        received_count = received_counts.get(agent, 0)
        if received_count == 0:
            continue  # 完了報告の送信履歴自体が無ければ突き合わせ不能

        diff = received_count - entry_count
        ratio_triggered = entry_count < received_count * ratio_threshold
        if diff >= diff_threshold or ratio_triggered:
            mismatches.append({
                "agent": agent,
                "entry_count": entry_count,
                "report_received_count": received_count,
                "diff": diff,
            })

    return mismatches, None


def count_report_received(inbox_dir=DEFAULT_INBOX_DIR):
    """queue/inbox/*.yaml 全てから、type: report_received のメッセージを
    'from'ごとに数える(agentのinboxファイル自身か、宛先がgunshiかは問わない。
    プロトコル上は基本gunshi.yamlに集まるが、将来の宛先変更にも頑健であるよう
    全inboxファイルを走査する)。
    """
    inbox_dir = Path(inbox_dir)
    counts = {}
    if not inbox_dir.exists():
        return counts
    for inbox_path in sorted(inbox_dir.glob("*.yaml")):
        data = load_yaml(inbox_path)
        messages = data.get("messages", []) if isinstance(data, dict) else []
        if not isinstance(messages, list):
            continue
        for m in messages:
            if not isinstance(m, dict):
                continue
            if m.get("type") != "report_received":
                continue
            sender = m.get("from")
            if not sender:
                continue
            counts[sender] = counts.get(sender, 0) + 1
    return counts


def format_monotonic_report(decreases, newly_initialized, mass_reset_suspected=False):
    lines = []
    if newly_initialized:
        lines.append(
            f"[report-integrity-check] 単調増加チェック: 新規に控えを作成した対象 "
            f"{len(newly_initialized)}件(初回のため今回は比較なし): "
            f"{', '.join(sorted(newly_initialized))}"
        )
    if mass_reset_suspected:
        lines.append(
            f"[report-integrity-check] 控え消失の疑い: {len(newly_initialized)}名が"
            f"同時に「初めて見る名」として現れた(単なるagent新規追加なら通常1名ずつのはず)。"
            f"run/report_entry_counts.json 自体が失われた/作り直された可能性がある — "
            f"確認してください。なお今回のnewly_initialized分は控えへ記録済みのため、"
            f"原因を確認できたら以後は再警告されない(既知として扱う)。"
        )
    if not decreases:
        lines.append("[report-integrity-check] 単調増加チェック: entry数の減少なし。")
        return "\n".join(lines)

    lines.append(
        f"[report-integrity-check] entry数の減少を検知 {len(decreases)}件 "
        f"(報告YAMLは追記のみのはずが減っている——欠落の疑い):"
    )
    for d in decreases:
        lines.append(
            f"  {d['agent']} — 前回 {d['previous']}件 → 今回 {d['current']}件 "
            f"(減少 {d['diff']}件)"
        )
    lines.append("  → 対象agentの報告YAML書き方(真の追記になっているか)を確認してください")
    return "\n".join(lines)


def format_report(mismatches, note, diff_threshold, ratio_threshold):
    lines = []
    if note is not None:
        lines.append(f"[report-integrity-check] {note}")
        return "\n".join(lines)

    if not mismatches:
        lines.append("[report-integrity-check] entry数と完了報告数の著しい食い違いなし。")
        return "\n".join(lines)

    lines.append(
        f"[report-integrity-check] 報告YAML欠落の疑いあり "
        f"(差{diff_threshold}件以上、またはentry数が完了報告数の"
        f"{int(ratio_threshold * 100)}%未満) {len(mismatches)}件:"
    )
    for m in mismatches:
        lines.append(
            f"  {m['agent']} — entry {m['entry_count']}件 / 完了報告 "
            f"{m['report_received_count']}件 (差 {m['diff']}件)"
        )
    lines.append("  → 対象足軽の報告YAML書き方(真の追記になっているか)を確認してください")
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reports-dir", default=str(DEFAULT_REPORTS_DIR))
    parser.add_argument("--inbox-dir", default=str(DEFAULT_INBOX_DIR))
    parser.add_argument("--counts-path", default=str(DEFAULT_COUNTS_PATH))
    parser.add_argument(
        "--agents", default=None,
        help="検査対象agentのカンマ区切りリスト(既定: 足軽1〜7号・軍師・家老)",
    )
    parser.add_argument(
        "--diff-threshold", type=int, default=DEFAULT_DIFF_THRESHOLD,
        help="entry数と完了報告数の差の警告閾値(既定3)",
    )
    parser.add_argument(
        "--ratio-threshold", type=float, default=DEFAULT_RATIO_THRESHOLD,
        help="entry数が完了報告数のこの割合未満なら警告(既定0.5)",
    )
    parser.add_argument(
        "--skip-legacy-check", action="store_true",
        help="検査2(entry数 vs report_received数)を省略し、検査1(単調増加)のみ行う",
    )
    parser.add_argument(
        "--mass-init-threshold", type=int, default=DEFAULT_MASS_INIT_THRESHOLD,
        help="同時に新規初期化されたagent数がこれを超えたら控え消失を疑い警告する(既定1)",
    )
    args = parser.parse_args()

    agents = (
        [a.strip() for a in args.agents.split(",") if a.strip()]
        if args.agents else DEFAULT_AGENTS
    )

    decreases, newly_initialized, mass_reset_suspected = check_monotonic_increase(
        args.reports_dir, agents, args.counts_path,
        mass_init_threshold=args.mass_init_threshold,
    )
    print(format_monotonic_report(decreases, newly_initialized, mass_reset_suspected))

    problem_found = bool(decreases) or mass_reset_suspected

    if not args.skip_legacy_check:
        mismatches, note = check_report_integrity(
            args.reports_dir, args.inbox_dir, agents,
            diff_threshold=args.diff_threshold, ratio_threshold=args.ratio_threshold,
        )
        print(format_report(mismatches, note, args.diff_threshold, args.ratio_threshold))
        problem_found = problem_found or bool(mismatches) or note is not None

    sys.exit(1 if problem_found else 0)


if __name__ == "__main__":
    main()
