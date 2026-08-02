#!/usr/bin/env python3
"""
dashboard.md ⇔ queue の食い違い検知、および instructions 二系統(手順書ペア)の
食い違い検知（cmd_401-A）。

設計: context/cmd401_dashboard_freshness_design.md

- 自動修正はしない。警告のみ。「何を書くかは人が決めること」。
- instructions二系統検知に mtime は使わない（生成関係のない並立文書ゆえ偽陽性が出る。
  設計書§6-1で実測により棄却済み）。代わりに config/rule_registry.yaml の
  「規則の在り処台帳」方式（probe文字列の存在有無のみを見る）を用いる。
"""

import argparse
import re
import sys
from datetime import datetime
from pathlib import Path

import yaml

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_DASHBOARD = REPO_ROOT / "dashboard.md"
DEFAULT_QUEUE = REPO_ROOT / "queue" / "shogun_to_karo.yaml"
DEFAULT_REGISTRY = REPO_ROOT / "config" / "rule_registry.yaml"
DEFAULT_TASKS_DIR = REPO_ROOT / "queue" / "tasks"
DEFAULT_REPORTS_DIR = REPO_ROOT / "queue" / "reports"
DEFAULT_STALE_HOURS = 6.0

# dashboard⇔queue検知で突合の対象とするstatus。それ以外(pending/blocked/cancelled等)は
# 設計書§3が扱う「完了節/進行中節」に対応が定義されていないため対象外とする。
CHECKED_STATUSES = {"done", "in_progress"}
STATUS_TO_KIND = {"done": "done", "in_progress": "in_progress"}
KIND_LABEL = {"done": "「完了」節", "in_progress": "「進行中」節", "other": "その他の節"}


def load_yaml(path):
    with open(path, "r", encoding="utf-8") as f:
        return yaml.safe_load(f) or {}


def load_yaml_all(path):
    """'---' 区切りの複数ドキュメントYAML(追記ログ形式のreportファイル)を全て読む。
    末尾が壊れていても、それより前に読めた文書は捨てずに返す。
    """
    docs = []
    with open(path, "r", encoding="utf-8") as f:
        try:
            for doc in yaml.safe_load_all(f):
                if doc:
                    docs.append(doc)
        except yaml.YAMLError:
            pass
    return docs


def classify_heading(heading):
    """「裁可」を含む見出しは「完了」の字が無くとも done 節にしない(cmd_399型の罠。
    設計書§3-2)。"""
    if "完了" in heading and "裁可" not in heading:
        return "done"
    if "進行中" in heading:
        return "in_progress"
    return "other"


def split_dashboard_sections(text):
    """dashboard.mdを '## ' 見出し(サブ見出し'### '等は境界としない)で切る。
    戻り値: [{"heading": str, "kind": str, "text": str}, ...]
    """
    sections = []
    heading = None
    kind = "other"
    body = []

    def flush():
        if heading is not None:
            sections.append({"heading": heading, "kind": kind, "text": "\n".join(body)})

    for line in text.splitlines():
        if line.startswith("## "):
            flush()
            heading = line[3:].strip()
            kind = classify_heading(heading)
            body = []
        else:
            body.append(line)
    flush()
    return sections


def find_cmd_sections(sections, cmd_id):
    """cmd_idがテキストとして現れる節を、出現順にkind一覧で返す(重複含む)。
    'cmd_39' が 'cmd_397' に誤ってマッチしないよう前後を非単語文字境界で縛る。
    """
    pattern = re.compile(r"(?<![0-9A-Za-z_])" + re.escape(cmd_id) + r"(?![0-9A-Za-z_])")
    found = []
    for section in sections:
        if pattern.search(section["text"]):
            found.append(section["kind"])
    return found


def check_dashboard_queue(dashboard_path=DEFAULT_DASHBOARD, queue_path=DEFAULT_QUEUE):
    """dashboard.md と queue/shogun_to_karo.yaml の食い違いを検知する(案(b) セクション認識版)。

    戻り値: (mismatches, note)
      mismatches: [{"cmd_id", "status", "verdict", "found_in"}, ...]
        verdict は "not_found"(どこにも無し) または "found_in_other_section"(別の節に在る)
      note: 検査を実施できなかった場合の理由(str)。実施できた場合はNone。
    """
    dashboard_path = Path(dashboard_path)
    queue_path = Path(queue_path)

    if not dashboard_path.exists():
        return [], f"dashboard.md が見当たらない({dashboard_path})。検査を実施できなかった。"
    if not queue_path.exists():
        return [], f"queueファイルが見当たらない({queue_path})。検査を実施できなかった。"

    sections = split_dashboard_sections(dashboard_path.read_text(encoding="utf-8"))

    data = load_yaml(queue_path)
    commands = data.get("commands", []) if isinstance(data, dict) else []
    if not isinstance(commands, list):
        return [], f"queueファイルの 'commands' がリストでない({queue_path})。検査を実施できなかった。"

    mismatches = []
    for cmd in commands:
        if not isinstance(cmd, dict):
            continue
        cmd_id = cmd.get("id")
        status = cmd.get("status")
        if not cmd_id or status not in CHECKED_STATUSES:
            continue
        if cmd.get("dashboard") == "summarized":
            continue  # G401-2: 意図的な要約は台帳(このフィールド)で黙らせる

        expected_kind = STATUS_TO_KIND[status]
        found_kinds = find_cmd_sections(sections, cmd_id)

        if expected_kind in found_kinds:
            continue

        mismatches.append({
            "cmd_id": cmd_id,
            "status": status,
            "verdict": "found_in_other_section" if found_kinds else "not_found",
            "found_in": sorted(set(found_kinds)),
        })

    return mismatches, None


def check_rule_registry(registry_path=DEFAULT_REGISTRY, repo_root=REPO_ROOT):
    """config/rule_registry.yaml に登録された規則が、対象ファイルすべてに
    probe文字列として存在するかを検査する(規則の在り処台帳方式。mtimeは使わない)。

    各規則は単一の `probe`(後方互換)、または複数候補の `probe_any`
    (いずれか1つがファイル内に存在すれば合格)のどちらかを持てる(cmd_401-B)。
    両方指定された場合は `probe_any` を優先する。

    戻り値: (mismatches, note)
      mismatches: [{"rule_id", "file", "verdict"}, ...]
        verdict は "rule_missing"(規則が載っておらぬ) または "file_missing"(対象ファイル自体が無い)
      note: 台帳自体が読めない/空の場合の理由(str)。検査を実施できた場合はNone。
    """
    registry_path = Path(registry_path)
    repo_root = Path(repo_root)

    if not registry_path.exists():
        return [], f"台帳ファイルが見当たらない({registry_path})。検査を実施できなかった。"

    data = load_yaml(registry_path)
    rules = data.get("rules", []) if isinstance(data, dict) else []
    if not rules:
        return [], "台帳に登録された規則は0件。"

    mismatches = []
    for rule in rules:
        if not isinstance(rule, dict):
            continue
        rule_id = rule.get("id", "<no-id>")
        probes = rule.get("probe_any")
        if not probes:
            single = rule.get("probe", "")
            probes = [single] if single else []
        targets = rule.get("must_appear_in") or []
        for rel_path in targets:
            target_path = repo_root / rel_path
            if not target_path.exists():
                mismatches.append({"rule_id": rule_id, "file": rel_path, "verdict": "file_missing"})
                continue
            content = target_path.read_text(encoding="utf-8")
            if not any(p in content for p in probes):
                mismatches.append({"rule_id": rule_id, "file": rel_path, "verdict": "rule_missing"})

    return mismatches, None


def parse_timestamp(value):
    """timestamp文字列(ISO8601)をnaive datetimeとして解釈する。

    このリポジトリのタイムスタンプは"+09:00"付きと無しが混在するが、いずれも
    JSTの壁時計時刻として書かれている(cmd_401設計時点の実測による)。tz付きは
    tzinfoを落として比較可能にする(mixすると naive - aware で例外になるため)。
    """
    if not value:
        return None
    try:
        dt = datetime.fromisoformat(str(value))
    except ValueError:
        return None
    if dt.tzinfo is not None:
        dt = dt.replace(tzinfo=None)
    return dt


def check_done_evidence(queue_path=DEFAULT_QUEUE):
    """(A) 「doneなのに証跡が無い」検知(cmd_401仕上げ, 軍師設計)。

    status: done のcmdで acceptance_evidence が欠けている、または要素数が
    acceptance_criteria の数に満たぬものを検出する。

    例外: `grandfathered_before_gate: true` かつ `grandfather_reason` が
    非空のcmdは対象外とする(cmd_401検知(A)運用調整・足軽6/subtask_406h)。
    doneの関門(本関数)が実装される前にdoneとされた8件(cmd_393・394・396・
    397・398・399・402・403)のみに使う免除であり、今後のcmdに新たに
    付けてはならぬ。理由の無い(grandfather_reasonが空の)cmdは免除しない。
    """
    queue_path = Path(queue_path)
    if not queue_path.exists():
        return [], f"queueファイルが見当たらない({queue_path})。検査を実施できなかった。"

    data = load_yaml(queue_path)
    commands = data.get("commands", []) if isinstance(data, dict) else []
    if not isinstance(commands, list):
        return [], f"queueファイルの 'commands' がリストでない({queue_path})。検査を実施できなかった。"

    mismatches = []
    for cmd in commands:
        if not isinstance(cmd, dict) or cmd.get("status") != "done":
            continue
        if cmd.get("grandfathered_before_gate") and cmd.get("grandfather_reason"):
            continue
        cmd_id = cmd.get("id")
        criteria = cmd.get("acceptance_criteria")
        criteria = criteria if isinstance(criteria, list) else []
        evidence = cmd.get("acceptance_evidence")
        evidence = evidence if isinstance(evidence, list) else []
        if len(evidence) < len(criteria):
            mismatches.append({
                "cmd_id": cmd_id,
                "criteria_count": len(criteria),
                "evidence_count": len(evidence),
            })

    return mismatches, None


def _report_timestamps_by_cmd(reports_dir):
    """queue/reports/*.yaml('---'区切りの追記ログ)から、cmd_idごとの報告timestamp
    一覧を集計する。報告YAMLは追記のみで上書きされぬため、足軽が別cmdへ移った後も
    履歴が現存する(検知(B)の死角対策、cmd_401仕上げ2/軍師QC401-B1)。
    """
    ts_by_cmd = {}
    for report_file in sorted(reports_dir.glob("*.yaml")):
        for doc in load_yaml_all(report_file):
            if not isinstance(doc, dict):
                continue
            parent_cmd = doc.get("parent_cmd")
            ts = parse_timestamp(doc.get("timestamp"))
            if not parent_cmd or ts is None:
                continue
            ts_by_cmd.setdefault(parent_cmd, []).append(ts)
    return ts_by_cmd


def check_stale_in_progress(
    queue_path=DEFAULT_QUEUE,
    reports_dir=DEFAULT_REPORTS_DIR,
    tasks_dir=DEFAULT_TASKS_DIR,
    now=None,
    threshold_hours=DEFAULT_STALE_HOURS,
):
    """(B) 「実態が片付いておるのにin_progress」検知(cmd_401仕上げ2, 軍師QC401-B1修正版)。

    経過時間の主たる判定源は queue/reports/*.yaml(追記のみ・上書きされぬ)の
    parent_cmd別の最終報告時刻とする。queue/tasks/*.yaml(足軽ごとに1ファイルで
    次のタスク受領時に上書きされる)は、「現在アサインされているサブタスクが
    全てdoneか」の補助信号としてのみ使い、経過時間の算出には使わない。
    旧実装は subtask_by_cmd の不在(=足軽が既に別cmdへ移った)を「対象外」として
    スキップしていたが、これは放置が長引くほど検出されにくくなる逆向きの
    死角だった(軍師の実測: parent_cmdを書き換えるだけで検出が反転)。

    これは促し(nudge)であって判定ではない。サブタスクが全てdoneでも受入条件を
    満たさぬcmdは在りうるため、ここでは検出のみ行い、statusを書き換えはしない。

    戻り値: (mismatches, note)
      mismatches: [{"cmd_id", "report_count", "last_report_at", "elapsed_hours"}, ...]
      note: 検査を実施できなかった場合の理由(str)。実施できた場合はNone。
    """
    queue_path = Path(queue_path)
    reports_dir = Path(reports_dir)
    tasks_dir = Path(tasks_dir)

    if not queue_path.exists():
        return [], f"queueファイルが見当たらない({queue_path})。検査を実施できなかった。"
    if not reports_dir.exists():
        return [], f"報告ディレクトリが見当たらない({reports_dir})。検査を実施できなかった。"

    data = load_yaml(queue_path)
    commands = data.get("commands", []) if isinstance(data, dict) else []
    if not isinstance(commands, list):
        return [], f"queueファイルの 'commands' がリストでない({queue_path})。検査を実施できなかった。"

    if now is None:
        now = datetime.now()

    report_ts_by_cmd = _report_timestamps_by_cmd(reports_dir)

    subtasks_by_cmd = {}
    if tasks_dir.exists():
        for task_file in sorted(tasks_dir.glob("*.yaml")):
            task_data = load_yaml(task_file)
            task = task_data.get("task") if isinstance(task_data, dict) else None
            if not isinstance(task, dict):
                continue
            parent_cmd = task.get("parent_cmd")
            if not parent_cmd:
                continue
            subtasks_by_cmd.setdefault(parent_cmd, []).append(task)

    mismatches = []
    for cmd in commands:
        if not isinstance(cmd, dict) or cmd.get("status") != "in_progress":
            continue
        cmd_id = cmd.get("id")

        timestamps = report_ts_by_cmd.get(cmd_id)
        if not timestamps:
            continue  # このcmdに紐づく報告が1件も無い(判定材料が無く対象外)

        # 補助信号: 現在アサインされているサブタスクYAMLが在り、かつ未doneが
        # 混じるなら、まだ現役で進行中とみなしスキップする。無い場合(旧実装が
        # 死角としていた「足軽が既に別cmdへ移った」状況)は報告履歴のみで判定する。
        subtasks = subtasks_by_cmd.get(cmd_id)
        if subtasks and any(t.get("status") != "done" for t in subtasks):
            continue

        # 未来日付の報告(手書きの「切りの良い時刻」等に起因)がlast_report_atを
        # 現在時刻より先に押し出し、見張りの窓を先延ばしにする不具合があった
        # (軍師指摘SELF-401-1。実測: 未来日付報告5件によりcmd_395の検出が
        # 約31分遅延)。未来日付はnowで頭を押さえ、窓を伸ばせなくする。
        last_report_at = min(max(timestamps), now)
        elapsed_hours = (now - last_report_at).total_seconds() / 3600
        if elapsed_hours >= threshold_hours:
            mismatches.append({
                "cmd_id": cmd_id,
                "report_count": len(timestamps),
                "last_report_at": last_report_at.isoformat(),
                "elapsed_hours": round(elapsed_hours, 1),
            })

    return mismatches, None


def format_dashboard_report(mismatches, note):
    lines = []
    if note is not None:
        lines.append(f"[dashboard-check] {note}")
        return "\n".join(lines)

    if not mismatches:
        lines.append("[dashboard-check] queue と dashboard.md の食い違いなし。")
        return "\n".join(lines)

    lines.append(f"[dashboard-check] queue と dashboard.md に食い違い {len(mismatches)}件:")
    for m in mismatches:
        if m["verdict"] == "not_found":
            lines.append(f"  {m['cmd_id']} ({m['status']}) — dashboard.md に記載が無い")
        else:
            found = "・".join(KIND_LABEL.get(k, k) for k in m["found_in"])
            lines.append(
                f"  {m['cmd_id']} ({m['status']}) — {found}にはあるが"
                f"{KIND_LABEL[STATUS_TO_KIND[m['status']]]}に無い"
            )
    lines.append("  → 足軽7号へ反映を発注してください（何を書くかは人が決めること）")
    return "\n".join(lines)


def format_registry_report(mismatches, note):
    lines = []
    if note is not None:
        lines.append(f"[rule-registry-check] {note}")
        return "\n".join(lines)

    if not mismatches:
        lines.append("[rule-registry-check] 二系統手順書の食い違いなし。")
        return "\n".join(lines)

    lines.append(f"[rule-registry-check] 二系統手順書に食い違い {len(mismatches)}件:")
    for m in mismatches:
        if m["verdict"] == "file_missing":
            lines.append(f"  [{m['rule_id']}] {m['file']} — 対象ファイル自体が無い")
        else:
            lines.append(f"  [{m['rule_id']}] {m['file']} — 規則が載っておらぬ")
    return "\n".join(lines)


def format_done_evidence_report(mismatches, note):
    lines = []
    if note is not None:
        lines.append(f"[done-evidence-check] {note}")
        return "\n".join(lines)

    if not mismatches:
        lines.append("[done-evidence-check] doneなのに証跡が欠けたcmdなし。")
        return "\n".join(lines)

    lines.append(f"[done-evidence-check] doneの関門: 証跡不足のcmd {len(mismatches)}件:")
    for m in mismatches:
        lines.append(
            f"  {m['cmd_id']} — acceptance_criteria {m['criteria_count']}件に対し"
            f"acceptance_evidence {m['evidence_count']}件"
            f"(不足 {m['criteria_count'] - m['evidence_count']}件)"
        )
    lines.append("  → 家老(5項目超・殿の裁可を経た・家老自身が迷う場合は軍師)が証跡を揃えてください")
    return "\n".join(lines)


def format_stale_in_progress_report(mismatches, note, threshold_hours):
    lines = []
    if note is not None:
        lines.append(f"[stale-in-progress-check] {note}")
        return "\n".join(lines)

    if not mismatches:
        lines.append("[stale-in-progress-check] サブタスク全done後に放置されたin_progress cmdなし。")
        return "\n".join(lines)

    lines.append(
        f"[stale-in-progress-check] サブタスク全done後{threshold_hours}時間超放置のin_progress cmd "
        f"{len(mismatches)}件(促しのみ・自動doneはしない):"
    )
    for m in mismatches:
        lines.append(
            f"  {m['cmd_id']} — 報告{m['report_count']}件"
            f"(最終報告: {m['last_report_at']}、経過{m['elapsed_hours']}時間)"
            f"だが受入条件充足の判定は未確認"
        )
    lines.append("  → 家老がacceptance_criteriaを確認しdone可否を判断してください（機械は場所を見、人は中身を見る）")
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "check",
        choices=["dashboard-queue", "rule-registry", "done-evidence", "stale-in-progress", "all"],
        nargs="?",
        default="all",
    )
    parser.add_argument("--dashboard", default=str(DEFAULT_DASHBOARD))
    parser.add_argument("--queue", default=str(DEFAULT_QUEUE))
    parser.add_argument("--registry", default=str(DEFAULT_REGISTRY))
    parser.add_argument("--root", default=str(REPO_ROOT))
    parser.add_argument("--tasks-dir", default=str(DEFAULT_TASKS_DIR))
    parser.add_argument("--reports-dir", default=str(DEFAULT_REPORTS_DIR))
    parser.add_argument(
        "--stale-hours", type=float, default=DEFAULT_STALE_HOURS,
        help="stale-in-progress検知の閾値(時間、既定6.0)",
    )
    parser.add_argument(
        "--now", default=None,
        help="検証用: stale-in-progress検知の基準時刻をISO8601で指定(既定は現在時刻)",
    )
    args = parser.parse_args()

    any_mismatch = False

    if args.check in ("dashboard-queue", "all"):
        mismatches, note = check_dashboard_queue(args.dashboard, args.queue)
        print(format_dashboard_report(mismatches, note))
        any_mismatch = any_mismatch or bool(mismatches)

    if args.check in ("rule-registry", "all"):
        mismatches, note = check_rule_registry(args.registry, args.root)
        print(format_registry_report(mismatches, note))
        any_mismatch = any_mismatch or bool(mismatches)

    if args.check in ("done-evidence", "all"):
        mismatches, note = check_done_evidence(args.queue)
        print(format_done_evidence_report(mismatches, note))
        any_mismatch = any_mismatch or bool(mismatches)

    if args.check in ("stale-in-progress", "all"):
        now = parse_timestamp(args.now) if args.now else None
        mismatches, note = check_stale_in_progress(
            args.queue, args.reports_dir, args.tasks_dir, now=now, threshold_hours=args.stale_hours
        )
        print(format_stale_in_progress_report(mismatches, note, args.stale_hours))
        any_mismatch = any_mismatch or bool(mismatches)

    sys.exit(1 if any_mismatch else 0)


if __name__ == "__main__":
    main()
