import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parent.parent / "scripts" / "scan.py"


class ScanTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self.tmp.name)
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.email", "t@example.com")
        self.git("config", "user.name", "Test")

    def tearDown(self):
        self.tmp.cleanup()

    def git(self, *args):
        return subprocess.run(["git", "-C", str(self.repo), *args],
                              check=True, capture_output=True, text=True).stdout

    def write(self, name, text):
        p = self.repo / name
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text, encoding="utf-8")

    def commit_all(self, msg="c"):
        self.git("add", "-A")
        self.git("commit", "-q", "-m", msg)

    def run_scan(self, *extra):
        res = subprocess.run(
            [sys.executable, "-I", str(SCRIPT), str(self.repo), "--format", "json", *extra],
            capture_output=True, text=True,
        )
        self.assertIn(res.returncode, (0, 1), res.stderr)
        return json.loads(res.stdout), res.returncode

    def test_catches_real_patterns_and_ignores_normal(self):
        self.write("a.sh", "cargo test | tail -5\n")
        self.write("b.sh", "pytest tests || true\n")
        self.write("c.ts", "try { check() } catch (e) { return true; }\n")
        self.write("d.rs", "// при сбое гейт пропускает проверку\n")
        self.write("ok.sh", "cargo test\nrm -rf tmp || true\n")
        data, code = self.run_scan("--git", "--fail-on")
        rules = {h["rule"] for h in data["findings"]}
        self.assertEqual(rules, {"EXIT_MASK_PIPE", "CHECK_FAIL_IGNORED", "FAIL_OPEN_RETURN_TRUE", "FAIL_OPEN_GATE"})
        self.assertTrue(all(h["file"] != "ok.sh" for h in data["findings"]))
        self.assertEqual(code, 1)

    def test_diff_reads_ledger_from_merge_base_not_pr(self):
        self.write("old.sh", "cargo build | tail\n")
        self.write(".sabotage-finder.json", json.dumps({"allow": []}))
        self.commit_all("base")

        # Ветка добавляет и плохую строку, и собственную индульгенцию в реестре — индульгенция не действует
        self.git("checkout", "-q", "-b", "feature")
        self.write("old.sh", "cargo build | tail\ncargo test | tail\n")
        self.write(".sabotage-finder.json", json.dumps({
            "allow": [{"rule": "EXIT_MASK_PIPE", "path": "old.sh", "reason": "сам себе разрешил"}]
        }))
        self.commit_all("pr")
        data, code = self.run_scan("--diff", "main", "--fail-on")
        lines = [h["line"] for h in data["findings"] if h["rule"] == "EXIT_MASK_PIPE"]
        self.assertEqual(lines, [2])
        self.assertEqual(len(data["allowedByLedger"]), 0)

        # А вот запись, внесённая владельцем в main до ветки, работает
        self.git("checkout", "-q", "main")
        self.write(".sabotage-finder.json", json.dumps({
            "allow": [{"rule": "EXIT_MASK_PIPE", "path": "old.sh", "reason": "решение владельца от 27.12"}]
        }))
        self.commit_all("ledger on main")
        self.git("checkout", "-q", "-b", "feature2")
        self.write("old.sh", "cargo build | tail\ncargo test | tail\n")
        self.commit_all("pr2")
        data3, _ = self.run_scan("--diff", "main")
        self.assertEqual(data3["allowedByLedger"][0]["line"], 2)
        self.assertEqual(len(data3["findings"]), 0)

    def test_diff_skips_old_lines(self):
        self.write("old.sh", "cargo test | tail\n")
        self.commit_all("base")
        self.git("checkout", "-q", "-b", "b")
        self.write("new.ts", "export const ok = 1;\n")
        self.commit_all("clean")
        data, _ = self.run_scan("--diff", "main")
        self.assertEqual(data["findings"], [])


if __name__ == "__main__":
    unittest.main()
