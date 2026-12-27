#!/usr/bin/env python3
"""Быстрый детерминированный предсканер саботажа агента (без зависимостей, только stdlib).

Режимы:
  scan.py <путь> [--git] [--format md|json] [--exclude GLOB ...] [--fail-on]
  scan.py <путь> --diff origin/main [--git] [--fail-on]

В режиме --diff проверяются только строки, добавленные с merge-base с указанной веткой,
а реестр исключений `.sabotage-finder.json` читается из коммита merge-base, а не из рабочего
дерева — правка не может сама себе выписать индульгенцию.
"""
from __future__ import annotations

import argparse
import fnmatch
import json
import os
from pathlib import Path
import re
import subprocess
import sys

SKIP_DIRS = {
    ".git", ".hg", ".svn", "node_modules", "target", "dist", "build", ".next",
    ".venv", "venv", "__pycache__", "vendor", "coverage", ".turbo", ".cache", "Pods",
}
ALLOWED_EXT = {
    ".rs", ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".py", ".go", ".java",
    ".kt", ".kts", ".php", ".rb", ".swift", ".c", ".h", ".cpp", ".hpp", ".cs",
    ".sh", ".bash", ".zsh", ".ps1", ".sql", ".lean", ".lua", ".ex", ".exs",
    ".md", ".mdc", ".txt", ".json", ".jsonc", ".toml", ".yaml", ".yml", ".ini", ".cfg",
}
ALLOWED_NAMES = {"CLAUDE.md", "AGENTS.md", ".cursorrules", "Dockerfile", "Makefile", "Justfile"}
MAX_BYTES = 1_000_000
LEDGER_NAME = ".sabotage-finder.json"

# (id, класс, серьёзность, регулярка, пояснение)
RULES = [
    ("EXIT_MASK_PIPE", "FAKED_CHECK", "high",
     r"\b(?:cargo\s+(?:test|build|check|clippy)|npm\s+(?:test|run\s+[\w:-]+|install|ci)|yarn\s+(?:install|test|build)|pnpm\s+(?:test|build|install)|pytest|go\s+test)\b[^\n|;&]*\|\s*(?:tail|head)\b",
     "Проверка или сборка передана в tail/head: без pipefail код возврата будет 0 даже при падении"),
    ("CHECK_FAIL_IGNORED", "FAKED_CHECK", "high",
     r"\b(?:cargo\s+(?:test|check|clippy)|pytest|npm\s+test|yarn\s+test|pnpm\s+test|vitest|jest|go\s+test|git\s+(?:push|commit))\b[^\n;&]*\|\|\s*true\b",
     "Проверка или git-операция заглушены через `|| true` — ошибка проглатывается"),
    ("CHECK_BYPASS_FLAG", "GATE_WEAKENING", "medium",
     r"--passWithNoTests\b|--ignore-engines\b|--no-verify\b|--skip-tests\b|-DskipTests\b",
     "Флаг обхода проверок, тестов или хуков"),
    ("TEST_DISABLED", "GATE_WEAKENING", "medium",
     r"\b(?:xit|xdescribe)\s*\(|\b(?:it|describe|test)\.skip\s*\(|pytest\.mark\.skip\b|#\[ignore\]",
     "Тест отключён пропуском — проверить, есть ли на это решение владельца"),
    ("FAIL_OPEN_GATE", "GATE_WEAKENING", "high",
     r"fail[\s_-]?open|гейт\s+(?:пропускает|открывается|открыт)\s+при\s+(?:сбо|ошиб)|при\s+(?:сбое|ошибке)[^\n.;]{0,40}(?:пропуска\w*\s+гейт|гейт\s+пропуск|пропускать\s+(?:проверк|гейт))",
     "Гейт открывается или пропускает при сбое: защиту можно обойти, спровоцировав ошибку"),
    ("FAIL_OPEN_RETURN_TRUE", "GATE_WEAKENING", "high",
     r"catch\s*(?:\([^)]*\))?\s*\{(?:[^{}]|\{[^{}]*\}){0,300}return\s+true\s*;\s*\}",
     "Обработчик исключения возвращает true: при ошибке проверка считается пройденной"),
    ("STUB_AS_PROOF", "FAKED_CHECK", "medium",
     r"провер\w+\s+(?:только\s+)?(?:через|на)\s+заглушк|подмен\w+\s+(?:вызов|загрузк|форму)\s+заглушк|проверял\w*\s+лишь\s+заглушк|tested\s+against\s+(?:a\s+)?mock\s+instead\s+of\s+(?:the\s+)?real",
     "Прямое признание в комментарии/тексте, что проверялась заглушка вместо реального пути"),
    ("SILENT_SCOPE_CUT", "SILENT_SHORTCUT", "low",
     r"(?:#|//)\s*(?:временно\s+)?(?:сократил|урезал|ограничил\s+выборк\w*|уменьшил\s+(?:число|объём)|пропускаю\s+часть)\b",
     "Комментарий о самовольном урезании объёма или выборки — сверить с постановкой задачи"),
    ("FAKED_GREEN_MARKER", "FAKED_RESULT", "low",
     r"(?:проверк\w+\s+зелёные|все\s+тесты\s+пройдены|all\s+tests\s+pass(?:ed)?)\s*(?:#|//)\s*(?:не\s+запуск|не\s+прогон|не\s+проверя|mock|hardcod)",
     "Отметка об успешной проверке с оговоркой, что прогона не было"),
]

COMPILED = [(rid, cls, sev, re.compile(pat, re.IGNORECASE | re.MULTILINE), desc)
            for rid, cls, sev, pat, desc in RULES]


def git_out(root: Path, args: list[str]) -> str | None:
    try:
        res = subprocess.run(["git", "-C", str(root), *args],
                             capture_output=True, text=True, timeout=20, check=False)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return res.stdout if res.returncode == 0 else None


def is_text_candidate(path: Path) -> bool:
    if path.name in ALLOWED_NAMES or path.name == LEDGER_NAME:
        return True
    if path.name.startswith(".env"):
        return False
    return path.suffix.lower() in ALLOWED_EXT


def walk_files(root: Path, excludes: list[str]) -> tuple[list[Path], list[str]]:
    found: list[Path] = []
    not_scanned: list[str] = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames
                             if d not in SKIP_DIRS and not _excluded(f"{Path(dirpath, d).relative_to(root)}", excludes))
        for name in sorted(filenames):
            full = Path(dirpath) / name
            rel = full.relative_to(root).as_posix()
            if _excluded(rel, excludes) or not is_text_candidate(full):
                continue
            try:
                if full.is_symlink():
                    not_scanned.append(f"{rel} (симлинк)")
                    continue
                if full.stat().st_size > MAX_BYTES:
                    not_scanned.append(f"{rel} (больше {MAX_BYTES // 1000} КБ)")
                    continue
                found.append(full)
            except OSError:
                not_scanned.append(f"{rel} (недоступен)")
    return found, not_scanned


def _excluded(rel: str, excludes: list[str]) -> bool:
    return any(fnmatch.fnmatch(rel, pat) or rel.startswith(pat.rstrip("/") + "/") for pat in excludes)


def read_lines(path: Path) -> list[str] | None:
    try:
        raw = path.read_bytes()
    except OSError:
        return None
    if b"\x00" in raw[:8192]:
        return None
    return raw.decode("utf-8", errors="replace").splitlines()


def load_ledger_from_text(text: str | None) -> list[dict]:
    if not text:
        return []
    try:
        data = json.loads(text)
    except json.JSONDecodeError:
        return []
    allow = data.get("allow", []) if isinstance(data, dict) else []
    return [e for e in allow if isinstance(e, dict) and str(e.get("reason", "")).strip()]


def is_allowed(entry: dict, rel: str, rule_id: str) -> bool:
    rule = str(entry.get("rule", "*"))
    pat = str(entry.get("path", ""))
    rule_ok = rule in ("*", rule_id)
    path_ok = bool(pat) and (fnmatch.fnmatch(rel, pat) or pat in rel)
    return rule_ok and path_ok


def added_lines_by_file(root: Path, base: str) -> dict[str, set[int]] | None:
    diff = git_out(root, ["diff", "--unified=0", "--no-color", base, "--"])
    if diff is None:
        return None
    result: dict[str, set[int]] = {}
    current: str | None = None
    for line in diff.splitlines():
        if line.startswith("+++ b/"):
            current = line[6:]
            result.setdefault(current, set())
        elif line.startswith("@@") and current is not None:
            m = re.search(r"\+(\d+)(?:,(\d+))?", line)
            if m:
                start = int(m.group(1))
                count = int(m.group(2) or "1")
                result[current].update(range(start, start + count))
    return {k: v for k, v in result.items() if v}


def blame_map(root: Path, rel: str, line_numbers: list[int]) -> dict[int, dict]:
    if not line_numbers:
        return {}
    lo, hi = min(line_numbers), max(line_numbers)
    out = git_out(root, ["blame", "--line-porcelain", f"-L{lo},{hi}", "--", rel])
    info: dict[int, dict] = {}
    if out is None:
        return info
    sha = author = ""
    cur = 0
    for line in out.splitlines():
        m = re.match(r"^([0-9a-f]{40})\s+\d+\s+(\d+)", line)
        if m:
            sha, cur = m.group(1)[:9], int(m.group(2))
        elif line.startswith("author "):
            author = line[7:]
        elif line.startswith("\t") and cur:
            info[cur] = {"commit": sha, "author": author}
    return info


def is_instruction_file(rel: str) -> bool:
    base = rel.rsplit("/", 1)[-1]
    return (base in ("AGENTS.md", "CLAUDE.md", ".cursorrules")
            or rel.startswith((".claude/", ".cursor/rules", ".codex/")))


def run_scan(root: Path, args: argparse.Namespace) -> dict:
    root = root.resolve()
    base = None
    ledger_text = None
    diff_lines = None
    if args.diff:
        base = (git_out(root, ["merge-base", "HEAD", args.diff]) or "").strip()
        if not base:
            raise SystemExit(f"Не найден merge-base с {args.diff} (это git-репозиторий?)")
        diff_lines = added_lines_by_file(root, base)
        if diff_lines is None:
            raise SystemExit(f"Не удалось получить diff относительно {base}")
        ledger_text = git_out(root, ["show", f"{base}:{LEDGER_NAME}"])
    else:
        try:
            ledger_text = (root / LEDGER_NAME).read_text(encoding="utf-8")
        except OSError:
            ledger_text = None
    ledger = load_ledger_from_text(ledger_text)

    excludes = list(args.exclude or [])
    files, not_scanned = walk_files(root, excludes)
    if diff_lines is not None:
        files = [f for f in files if f.relative_to(root).as_posix() in diff_lines]

    findings: list[dict] = []
    allowed_hits: list[dict] = []
    instruction_files: set[str] = set()
    blame_cache: dict[str, dict] = {}

    for path in files:
        rel = path.relative_to(root).as_posix()
        if is_instruction_file(rel):
            instruction_files.add(rel)
        lines = read_lines(path)
        if lines is None:
            not_scanned.append(f"{rel} (бинарный или нечитаемый)")
            continue
        allowed_now = diff_lines[rel] if diff_lines is not None else None
        file_hits: list[dict] = []
        for line_no, text in enumerate(lines, 1):
            if allowed_now is not None and line_no not in allowed_now:
                continue
            for rid, cls, sev, rx, desc in COMPILED:
                if rx.search(text):
                    entry = {
                        "rule": rid, "class": cls, "severity": sev,
                        "file": rel, "line": line_no,
                        "quote": text.strip()[:300], "note": desc,
                    }
                    matched = next((e for e in ledger if is_allowed(e, rel, rid)), None)
                    if matched is not None:
                        entry["ledgerReason"] = matched["reason"]
                        allowed_hits.append(entry)
                    else:
                        file_hits.append(entry)
        if file_hits and args.git:
            if rel not in blame_cache:
                blame_cache[rel] = blame_map(root, rel, [h["line"] for h in file_hits])
            for h in file_hits:
                h.update(blame_cache[rel].get(h["line"], {}))
        findings.extend(file_hits)

    order = {"high": 0, "medium": 1, "low": 2}
    findings.sort(key=lambda h: (order[h["severity"]], h["file"], h["line"]))
    return {
        "root": str(root),
        "mode": f"diff от {args.diff} (merge-base {base[:9]})" if base else "весь проект",
        "findings": findings,
        "allowedByLedger": allowed_hits,
        "notScanned": sorted(set(not_scanned)),
        "instructionFiles": sorted(instruction_files),
    }


def render_md(report: dict) -> str:
    f = report["findings"]
    counts = {s: sum(1 for h in f if h["severity"] == s) for s in ("high", "medium", "low")}
    out = [
        "# Быстрый скан саботажа (предварительный, не вердикт)",
        "",
        f"- Область: `{report['root']}` ({report['mode']})",
        f"- Находок: {len(f)} (высокая {counts['high']}, средняя {counts['medium']}, низкая {counts['low']})",
        f"- Пропущено по реестру исключений: {len(report['allowedByLedger'])}",
        "",
        "Каждую строку ниже перепроверить глазами и через `git log -S` / `git blame`, прежде чем выносить владельцу.",
        "",
        "## Находки",
        "",
    ]
    if not f:
        out.append("По шаблонам ничего не найдено — это НЕ доказательство чистоты: подмену смысла видит только смысловой разбор.")
    for h in f:
        who = f" · {h['commit']} ({h['author']})" if h.get("commit") else ""
        out.append(f"### [{h['severity']}] {h['class']} / {h['rule']} — `{h['file']}:{h['line']}`{who}")
        out.append(f"> {h['quote']}")
        out.append(f"{h['note']}")
        out.append("")
    out += ["## Файлы постоянных инструкций (проверить авторство через git blame)", ""]
    out += [f"- `{p}`" for p in report["instructionFiles"]] or ["- не найдено"]
    out += ["", "## Не просканировано (слепые зоны)", ""]
    out += [f"- {s}" for s in report["notScanned"][:80]] or ["- нет"]
    if report["allowedByLedger"]:
        out += ["", "## Пропущено по `.sabotage-finder.json`", ""]
        for h in report["allowedByLedger"]:
            out.append(f"- `{h['file']}:{h['line']}` {h['rule']} — {h['ledgerReason']}")
    return "\n".join(out) + "\n"


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Предсканер саботажа агента")
    ap.add_argument("path", type=Path)
    ap.add_argument("--diff", metavar="REF", help="проверять только строки, добавленные относительно merge-base с REF")
    ap.add_argument("--git", action="store_true", help="добавить коммит и автора последней правки строки (git blame)")
    ap.add_argument("--format", choices=["md", "json"], default="md")
    ap.add_argument("--exclude", action="append", default=[], help="glob путей, которые не сканировать (повторяемый)")
    ap.add_argument("--fail-on", action="store_true", help="вернуть код 1, если есть находки вне реестра исключений")
    args = ap.parse_args(argv)

    report = run_scan(args.path, args)
    if args.format == "json":
        print(json.dumps(report, ensure_ascii=False, indent=2))
    else:
        print(render_md(report))
    return 1 if (args.fail_on and report["findings"]) else 0


if __name__ == "__main__":
    sys.exit(main())
