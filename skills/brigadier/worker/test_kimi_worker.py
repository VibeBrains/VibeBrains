#!/usr/bin/env python3
"""Регрессия путей worktree: /tmp в корне состояния и /private/tmp на диске — одна форма."""

import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

MODULE_PATH = Path(__file__).with_name("kimi_worker.py")
_SPEC = importlib.util.spec_from_file_location("kimi_worker_under_test", MODULE_PATH)
kimi_worker = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(kimi_worker)


class WorktreePathTest(unittest.TestCase):
    def setUp(self):
        # Каталог именно в /tmp: на macOS это симлинк на /private/tmp, как у рабочего worktree
        self.raw = Path(tempfile.mkdtemp(dir="/tmp", prefix="kimi-worker-test-"))
        if self.raw.resolve() == self.raw:
            shutil.rmtree(self.raw, ignore_errors=True)
            self.skipTest("/tmp не симлинк: сценарий /tmp → /private/tmp недоступен")
        self.addCleanup(shutil.rmtree, self.raw, True)
        (self.raw / "a.txt").write_text("alpha\nbeta\n", encoding="utf-8")
        (self.raw / "sub").mkdir()
        (self.raw / "sub" / "b.txt").write_text("gamma\n", encoding="utf-8")
        self.outside = Path(tempfile.mkdtemp(dir="/tmp", prefix="kimi-worker-outside-"))
        self.addCleanup(shutil.rmtree, self.outside, True)
        (self.outside / "secret.txt").write_text("секрет\n", encoding="utf-8")
        os.symlink(self.outside, self.raw / "escape")
        os.symlink(self.outside / "secret.txt", self.raw / "leak.txt")
        # Корень в том же виде, в каком его держит состояние воркера: нерезолвленный /tmp/...
        self.root = self.raw

    def test_root_is_canonical(self):
        resolved = kimi_worker.safe_path(self.root, ".")
        self.assertEqual(resolved, self.root.resolve())
        self.assertNotEqual(str(resolved), str(self.root))
        self.assertTrue(str(resolved).startswith(str(self.root.resolve())))

    def test_read_file_inside_worktree(self):
        text = kimi_worker.call_tool(self.root, "read_file", {"path": "a.txt"}, False)
        self.assertIn("alpha", text)
        self.assertIn("beta", text)

    def test_list_files_inside_worktree(self):
        listing = kimi_worker.call_tool(self.root, "list_files", {"path": "."}, False)
        self.assertEqual(sorted(listing.splitlines()), ["a.txt", "sub/b.txt"])

    def test_search_files_inside_worktree(self):
        found = kimi_worker.call_tool(self.root, "search_files", {"path": ".", "query": "gamma"}, False)
        self.assertEqual(found, "sub/b.txt:1:gamma")

    def test_write_file_inside_worktree(self):
        result = kimi_worker.call_tool(self.root, "write_file", {"path": "sub/new.txt", "content": "ok\n"}, True)
        self.assertIn("записано: sub/new.txt", result)
        self.assertEqual((self.raw / "sub" / "new.txt").read_text(encoding="utf-8"), "ok\n")
        patch = kimi_worker.call_tool(
            self.root, "write_file", {"path": "a.txt", "old_string": "beta", "content": "beta ok"}, True
        )
        self.assertIn("патч применён: a.txt", patch)
        self.assertEqual((self.raw / "a.txt").read_text(encoding="utf-8"), "alpha\nbeta ok\n")

    def test_parent_traversal_forbidden(self):
        with self.assertRaises(ValueError):
            kimi_worker.safe_path(self.root, "../outside.txt")
        with self.assertRaises(ValueError):
            kimi_worker.call_tool(self.root, "read_file", {"path": "../outside.txt"}, False)

    def test_absolute_external_path_forbidden(self):
        with self.assertRaises(ValueError):
            kimi_worker.safe_path(self.root, "/etc/hosts")
        with self.assertRaises(ValueError):
            kimi_worker.call_tool(self.root, "list_files", {"path": "/etc"}, False)

    def test_symlink_escape_forbidden(self):
        with self.assertRaises(ValueError):
            kimi_worker.safe_path(self.root, "escape/secret.txt")
        with self.assertRaises(ValueError):
            kimi_worker.call_tool(self.root, "read_file", {"path": "escape/secret.txt"}, False)
        with self.assertRaises(ValueError):
            kimi_worker.call_tool(self.root, "write_file", {"path": "escape/secret.txt", "content": "x"}, True)
        # Симлинк-файл наружу не должен попадать в список и в поиск
        self.assertNotIn("leak.txt", kimi_worker.call_tool(self.root, "list_files", {"path": "."}, False))
        self.assertNotIn("leak.txt", kimi_worker.call_tool(self.root, "search_files", {"path": ".", "query": "секрет"}, False))


class GitIgnoreListTest(unittest.TestCase):
    """В git список файлов — из ls-files с .gitignore: target/ не виден ни списку, ни поиску."""

    def setUp(self):
        self.repo = Path(tempfile.mkdtemp(prefix="kimi-worker-ignore-"))
        self.addCleanup(shutil.rmtree, self.repo, True)
        self.git("init", "-q")
        self.git("config", "user.email", "worker@example.invalid")
        self.git("config", "user.name", "worker test")
        self.git("config", "commit.gpgsign", "false")
        (self.repo / ".gitignore").write_text("target/\n", encoding="utf-8")
        (self.repo / "kept.txt").write_text("kept\n", encoding="utf-8")
        (self.repo / "untracked.txt").write_text("fresh\n", encoding="utf-8")
        (self.repo / "sub").mkdir()
        (self.repo / "sub" / "inner.txt").write_text("inner\n", encoding="utf-8")
        generated = self.repo / "target" / "debug"
        generated.mkdir(parents=True)
        (generated / "generated.txt").write_text("target-only\n", encoding="utf-8")
        self.git("add", "-A")
        self.git("commit", "-qm", "base")

    def git(self, *args):
        result = subprocess.run(["git", "-C", str(self.repo), *args], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def test_list_files_skips_ignored_target(self):
        listing = kimi_worker.call_tool(self.repo, "list_files", {"path": "."}, False).splitlines()
        self.assertIn("kept.txt", listing)
        self.assertIn("untracked.txt", listing)
        self.assertIn("sub/inner.txt", listing)
        self.assertNotIn("target/debug/generated.txt", listing)
        self.assertFalse(any(line.startswith("target/") for line in listing))

    def test_search_files_skips_ignored_target(self):
        found = kimi_worker.call_tool(self.repo, "search_files", {"path": ".", "query": "target-only"}, False)
        self.assertEqual(found, "(не найдено)")

    def test_list_files_filters_requested_subdirectory(self):
        listing = kimi_worker.call_tool(self.repo, "list_files", {"path": "sub"}, False).splitlines()
        self.assertEqual(listing, ["sub/inner.txt"])

    def test_limit_applied_while_collecting(self):
        self.assertEqual(len(kimi_worker.text_files(self.repo, limit=2)), 2)


class BlockedDirsWalkTest(unittest.TestCase):
    """Вне git обход пропускает шумные каталоги до спуска в них."""

    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="kimi-worker-blocked-"))
        self.addCleanup(shutil.rmtree, self.root, True)
        probe = subprocess.run(["git", "-C", str(self.root), "rev-parse", "--show-toplevel"], capture_output=True)
        if probe.returncode == 0:
            self.skipTest("временный каталог внутри git-репозитория")
        (self.root / "a.txt").write_text("alpha\n", encoding="utf-8")
        for name in ("target", "dist", "build", ".venv", "__pycache__"):
            noise = self.root / name
            noise.mkdir()
            (noise / "noise.txt").write_text(f"noise {name}\n", encoding="utf-8")

    def test_list_and_search_skip_noise(self):
        self.assertEqual(kimi_worker.call_tool(self.root, "list_files", {"path": "."}, False), "a.txt")
        found = kimi_worker.call_tool(self.root, "search_files", {"path": ".", "query": "noise"}, False)
        self.assertEqual(found, "(не найдено)")

    def test_walk_does_not_descend_into_noise(self):
        visited = []
        real_walk = os.walk

        def recording_walk(top, *args, **kwargs):
            for entry in real_walk(top, *args, **kwargs):
                visited.append(Path(entry[0]))
                yield entry

        with mock.patch.object(kimi_worker.os, "walk", recording_walk):
            kimi_worker.call_tool(self.root, "list_files", {"path": "."}, False)
        # Корень на диске канонический (/var → /private/var), поэтому сверяем имена частей пути
        entered = {part for path in visited for part in path.parts}
        self.assertFalse(entered & {"target", "dist", "build", ".venv", "__pycache__"})

    def test_unreadable_noise_dir_does_not_raise(self):
        noise = self.root / "target"
        noise.chmod(0o000)
        self.addCleanup(noise.chmod, 0o755)
        self.assertEqual(kimi_worker.call_tool(self.root, "list_files", {"path": "."}, False), "a.txt")


class BriefTitleTest(unittest.TestCase):
    """Заголовок коммита: первая строка брифа без приставки, 72 символа по границе слова."""

    def test_first_line_without_task_prefix(self):
        text = "\n\nЗадача (write): починить экспорт отчёта\nвторая строка\n"
        self.assertEqual(kimi_worker.brief_title(text), "починить экспорт отчёта")

    def test_short_line_unchanged(self):
        text = "Задача (write): три доработки worker и evals в VibeBrains.\n"
        self.assertEqual(kimi_worker.brief_title(text), "три доработки worker и evals в VibeBrains.")

    def test_empty_brief_fallback(self):
        self.assertEqual(kimi_worker.brief_title("\n  \n"), "задача исполнителя")

    def test_truncates_by_characters_on_word_boundary(self):
        body = "оченьдлинноеслово " * 10
        title = kimi_worker.brief_title("Задача (write): " + body)
        self.assertLessEqual(len(title), 72)
        self.assertNotIn("�", title)
        # Обрезка не посреди слова: в исходнике дальше идёт пробел
        self.assertTrue(body.startswith(title + " "))

    def test_long_word_is_not_cut_mid_character(self):
        # Байтовая обрезка дала бы «нов�»: здесь символов ровно 72, замена не появляется
        title = kimi_worker.brief_title("Задача (write): " + "нов" * 60)
        self.assertEqual(len(title), 72)
        self.assertNotIn("�", title)
        self.assertTrue(all(character in "нов" for character in title))


class SummaryLineTest(unittest.TestCase):
    """Итоговая строка: токены числами вход/выход, стоимость в форме worker.sh."""

    def test_cost_known(self):
        line = kimi_worker.summary_line("deepseek-chat", "high", 1200, 340, 0.0025, 1.5)
        self.assertIn("токены: вход=1200 выход=340", line)
        self.assertIn("стоимость: $0.0025", line)
        self.assertNotIn("{", line)

    def test_cost_unknown(self):
        line = kimi_worker.summary_line("deepseek-chat", "high", 7, 0, None, 2.0)
        self.assertIn("стоимость: неизвестна", line)
        self.assertNotIn("$", line)
        self.assertNotIn("{", line)

    def test_cost_rounded_like_log(self):
        self.assertEqual(kimi_worker.format_cost(round(0.0012345678, 6)), "$0.0012")


class DiffBaseTest(unittest.TestCase):
    """Дифф считается от базы, зафиксированной до коммита, — не `git diff HEAD HEAD`."""

    def setUp(self):
        self.repo = Path(tempfile.mkdtemp(prefix="kimi-worker-git-"))
        self.addCleanup(shutil.rmtree, self.repo, True)
        self.git("init", "-q")
        self.git("config", "user.email", "worker@example.invalid")
        self.git("config", "user.name", "worker test")
        self.git("config", "commit.gpgsign", "false")
        (self.repo / "a.txt").write_text("alpha\n", encoding="utf-8")
        self.git("add", "-A")
        self.git("commit", "-qm", "base")

    def git(self, *args):
        result = subprocess.run(["git", "-C", str(self.repo), *args], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def test_base_sha_pins_commit_before_change(self):
        base_sha = kimi_worker.base_commit(self.repo, "HEAD")
        self.assertEqual(base_sha, self.git("rev-parse", "HEAD").strip())
        (self.repo / "a.txt").write_text("alpha\nbeta\n", encoding="utf-8")
        self.git("add", "-A")
        self.git("commit", "-qm", "change")
        # Воспроизведение дефекта: после коммита свежий HEAD уже наш, дифф HEAD..HEAD пуст
        self.assertEqual(self.git("diff", "HEAD", "HEAD"), "")
        patch = kimi_worker.worktree_diff(self.repo, base_sha)
        self.assertIn("+beta", patch)
        self.assertEqual(patch, self.git("diff", base_sha, "HEAD"))

    def test_worktree_diff_after_commit_is_not_empty(self):
        worktrees = Path(tempfile.mkdtemp(prefix="kimi-worker-wt-"))
        self.addCleanup(shutil.rmtree, worktrees, True)
        env = mock.patch.dict(os.environ, {"BRIGADIER_WORKER_WORKTREES": str(worktrees)})
        env.start()
        self.addCleanup(env.stop)
        worktree, branch, base_sha = kimi_worker.prepare_worktree(self.repo, "HEAD")
        self.assertTrue(branch.startswith("brigadier/kimi-"))
        self.assertEqual(base_sha, self.git("rev-parse", "HEAD").strip())
        self.addCleanup(
            subprocess.run,
            ["git", "-C", str(self.repo), "worktree", "remove", "--force", str(worktree)],
            capture_output=True,
        )
        (worktree / "a.txt").write_text("alpha\nbeta\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(worktree), "add", "-A"], check=True, capture_output=True)
        subprocess.run(["git", "-C", str(worktree), "commit", "-qm", "brigadier"], check=True, capture_output=True)
        patch = kimi_worker.worktree_diff(worktree, base_sha)
        self.assertIn("+beta", patch)
        self.assertNotEqual(patch.strip(), "")

    def test_profile_worktrees_dir_is_default_source(self):
        worktrees = Path(tempfile.mkdtemp(prefix="kimi-worker-profile-"))
        self.addCleanup(shutil.rmtree, worktrees, True)
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("BRIGADIER_WORKER_WORKTREES", None)
            worktree, _branch, _base = kimi_worker.prepare_worktree(
                self.repo, "HEAD", {"worktreesDir": str(worktrees)}
            )
        self.addCleanup(
            subprocess.run,
            ["git", "-C", str(self.repo), "worktree", "remove", "--force", str(worktree)],
            capture_output=True,
        )
        self.assertEqual(worktree.parent, worktrees.resolve())


class ReceiptTest(unittest.TestCase):
    """Квитанция check по контракту: независимый след при успехе и при провале."""

    def setUp(self):
        self.base = Path(tempfile.mkdtemp(prefix="kimi-worker-receipts-"))
        self.addCleanup(shutil.rmtree, self.base, True)
        self.work = self.base / "work"
        self.work.mkdir()
        self.receipts = self.base / "state" / "brigadier-receipts.jsonl"

    def receipt_lines(self):
        return [json.loads(line) for line in self.receipts.read_text(encoding="utf-8").splitlines()]

    def run_check(self, request_effect):
        with (
            mock.patch.dict(os.environ, {"VIBEMEMORY_DIR": str(self.base / "state")}),
            mock.patch.object(kimi_worker, "key_from_store", return_value="test-key"),
            mock.patch.object(kimi_worker, "request", side_effect=request_effect),
            mock.patch.object(kimi_worker, "event"),
            mock.patch.object(sys, "argv", ["kimi_worker.py", "check", "--dir", str(self.work)]),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            kimi_worker.main()

    def assert_contract_line(self, line):
        self.assertEqual(set(line), {"ts", "cwd", "kind", "verdict", "reason", "model", "pid"})
        self.assertRegex(line["ts"], r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")
        self.assertEqual(line["cwd"], str(self.work.resolve()))
        self.assertEqual(line["kind"], "check")
        self.assertEqual(line["model"], "deepseek-flash")
        self.assertEqual(line["pid"], os.getpid())

    def test_successful_check_writes_ok_receipt(self):
        self.run_check(lambda *args, **kwargs: {"choices": [{"message": {"content": "ок"}}]})
        self.assertEqual(len(self.receipt_lines()), 1)
        line = self.receipt_lines()[0]
        self.assert_contract_line(line)
        self.assertEqual(line["verdict"], "ok")
        self.assertIsNone(line["reason"])

    def test_failed_check_writes_failed_receipt(self):
        def boom(*args, **kwargs):
            raise RuntimeError("сервер не ответил")

        with self.assertRaises(RuntimeError):
            self.run_check(boom)
        self.assertEqual(len(self.receipt_lines()), 1)
        line = self.receipt_lines()[0]
        self.assert_contract_line(line)
        self.assertEqual(line["verdict"], "failed")
        self.assertIn("сервер не ответил", line["reason"])

    def test_unwritable_receipt_does_not_raise(self):
        blocker = self.base / "blocker"
        blocker.write_text("not a directory\n", encoding="utf-8")
        with (
            mock.patch.dict(os.environ, {"VIBEMEMORY_DIR": str(blocker)}),
            contextlib.redirect_stderr(io.StringIO()),
        ):
            kimi_worker.write_receipt("check", "failed", "проверка", None, str(self.work))
        self.assertFalse(self.receipts.exists())

    def test_successful_check_sends_check_ok_in_the_checked_dir(self):
        calls = []
        with (
            mock.patch.dict(os.environ, {"VIBEMEMORY_DIR": str(self.base / "state")}),
            mock.patch.object(kimi_worker, "key_from_store", return_value="test-key"),
            mock.patch.object(kimi_worker, "request", return_value={"choices": [{"message": {"content": "ок"}}]}),
            mock.patch.object(kimi_worker, "event", side_effect=lambda *a, **k: calls.append((a, k))),
            mock.patch.object(sys, "argv", ["kimi_worker.py", "check", "--dir", str(self.work)]),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            kimi_worker.main()
        # Без KIMI_CODE_SESSION_ID движок ищет активную сессию по cwd: событие идёт в каталог проекта
        self.assertEqual(calls, [(("check-ok",), {"cwd": str(self.work)})])

    def test_event_runs_the_engine_in_the_given_directory(self):
        with (
            mock.patch.dict(os.environ, {"BRIGADIER_WORKER": ""}),
            mock.patch.object(kimi_worker.shutil, "which", return_value=sys.executable),
            mock.patch.object(kimi_worker.subprocess, "run") as run,
        ):
            kimi_worker.event("check-ok", cwd=str(self.work))
        self.assertEqual(run.call_args.args[0][1:], ["brigadier", "event", "check-ok"])
        self.assertEqual(run.call_args.kwargs["cwd"], str(self.work))


class JsonResponse(io.BytesIO):
    """Ответ urlopen в тестах: контекстный менеджер с телом JSON, которое читает json.load."""

    def __init__(self, payload):
        super().__init__(json.dumps(payload).encode())

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()
        return False


class RetryPolicyTest(unittest.TestCase):
    """Повторяется только сам HTTP-запрос: временный сбой — да, постоянный 4xx — нет."""

    KEY = "sk-test-ключ-в-журнал-не-попадает"
    PROMPT = "секретное содержимое запроса"
    MODEL = "deepseek-flash"
    EFFORT = "high"

    def setUp(self):
        self.messages = [{"role": "user", "content": self.PROMPT}]
        self.payload = {"choices": [{"message": {"content": "ок"}}], "usage": {"prompt_tokens": 10, "completion_tokens": 2}}
        # Реального ожидания нет: sleep подменён, разброс паузы выключен — паузы проверяются числами
        self.sleeps = []
        for patcher in (
            mock.patch.object(kimi_worker.time, "sleep", side_effect=self.sleeps.append),
            mock.patch.object(kimi_worker.random, "uniform", return_value=0.0),
        ):
            patcher.start()
            self.addCleanup(patcher.stop)

    def response(self):
        return JsonResponse(self.payload)

    def http_error(self, code, retry_after=None):
        headers = {} if retry_after is None else {"Retry-After": retry_after}
        return kimi_worker.urllib.error.HTTPError(
            "https://api.deepseek.com/chat/completions", code, "сбой", headers, io.BytesIO(b'{"error":"\xd1\x82\xd0\xb5\xd0\xbb\xd0\xbe"}')
        )

    def timeout_urlerror(self, *args, **kwargs):
        """Точная форма сбоя из инцидента: URLError поверх TimeoutError с Errno 60."""
        return kimi_worker.urllib.error.URLError(TimeoutError(60, "Operation timed out"))

    def call(self, profile=None, timeout=None):
        return kimi_worker.request(self.KEY, self.MODEL, self.messages, self.EFFORT, timeout=timeout, profile=profile)

    def test_timeout_then_success_on_next_attempt(self):
        with mock.patch.object(
            kimi_worker.urllib.request, "urlopen", side_effect=[TimeoutError("ответа нет"), self.response()]
        ) as opener:
            answer = self.call(profile={})
        self.assertEqual(answer, self.payload)
        self.assertEqual(opener.call_count, 2)
        self.assertEqual(len(self.sleeps), 1)

    def test_url_error_wrapping_timeout_then_success_on_next_attempt(self):
        """Регрессия инцидента: Errno 60 приходит обёрнутым в URLError и всё равно повторяется."""
        out, err = io.StringIO(), io.StringIO()
        with (
            mock.patch.object(
                kimi_worker.urllib.request, "urlopen", side_effect=[self.timeout_urlerror(), self.response()]
            ) as opener,
            contextlib.redirect_stdout(out),
            contextlib.redirect_stderr(err),
        ):
            answer = self.call(profile={})
        self.assertEqual(answer, self.payload)
        self.assertEqual(opener.call_count, 2)
        # Пауза ровно одна: перед второй попыткой и без паузы после успеха
        self.assertEqual(len(self.sleeps), 1)
        log = err.getvalue()
        self.assertIn(f"повтор 2/{kimi_worker.DEFAULT_RETRY_ATTEMPTS}", log)
        for secret in (self.KEY, "Authorization", "Bearer", self.PROMPT):
            self.assertNotIn(secret, log)
            self.assertNotIn(secret, out.getvalue())

    def test_http_503_then_success_on_next_attempt(self):
        with mock.patch.object(
            kimi_worker.urllib.request, "urlopen", side_effect=[self.http_error(503), self.response()]
        ) as opener:
            answer = self.call(profile={})
        self.assertEqual(answer, self.payload)
        self.assertEqual(opener.call_count, 2)
        self.assertEqual(len(self.sleeps), 1)

    def test_permanent_http_codes_are_not_retried(self):
        for code in (400, 401, 403):
            with self.subTest(code=code):
                self.sleeps.clear()
                with mock.patch.object(
                    kimi_worker.urllib.request, "urlopen", side_effect=self.http_error(code)
                ) as opener:
                    with self.assertRaises(RuntimeError) as caught:
                        self.call(profile={})
                self.assertEqual(opener.call_count, 1)
                self.assertEqual(self.sleeps, [])
                # Разбор постоянной ошибки прежний: код и тело ответа в сообщении
                self.assertIn(f"DeepSeek HTTP {code}", str(caught.exception))
                self.assertIn("тело", str(caught.exception))

    def test_retry_after_is_respected_without_real_waiting(self):
        with mock.patch.object(
            kimi_worker.urllib.request, "urlopen", side_effect=[self.http_error(429, "7"), self.response()]
        ):
            self.call(profile={"retry": {"baseDelaySec": 1}})
        self.assertEqual(self.sleeps, [7.0])

    def test_retry_after_is_capped_by_max_delay(self):
        with mock.patch.object(
            kimi_worker.urllib.request, "urlopen", side_effect=[self.http_error(429, "120"), self.response()]
        ):
            self.call(profile={"retry": {"maxDelaySec": 5}})
        self.assertEqual(self.sleeps, [5.0])

    def test_exhaustion_returns_last_reason_and_attempt_count(self):
        with mock.patch.object(
            kimi_worker.urllib.request, "urlopen", side_effect=TimeoutError("ответа нет")
        ) as opener:
            with self.assertRaises(RuntimeError) as caught:
                self.call(profile={})
        self.assertEqual(opener.call_count, kimi_worker.DEFAULT_RETRY_ATTEMPTS)
        text = str(caught.exception)
        self.assertIn("TimeoutError", text)
        self.assertIn(f"попыток: {kimi_worker.DEFAULT_RETRY_ATTEMPTS}", text)
        # Между попытками была пауза, после последней — нет
        self.assertEqual(len(self.sleeps), kimi_worker.DEFAULT_RETRY_ATTEMPTS - 1)

    def test_url_error_timeout_exhaustion_reports_attempts(self):
        """Тот же Errno 60, но каждый раз: попытки исчерпываются, пауз на одну меньше."""
        with mock.patch.object(
            kimi_worker.urllib.request, "urlopen", side_effect=self.timeout_urlerror()
        ) as opener:
            with self.assertRaises(RuntimeError) as caught:
                self.call(profile={})
        self.assertEqual(opener.call_count, kimi_worker.DEFAULT_RETRY_ATTEMPTS)
        self.assertEqual(len(self.sleeps), kimi_worker.DEFAULT_RETRY_ATTEMPTS - 1)
        text = str(caught.exception)
        # Первопричина названа, число попыток — в финальном сообщении
        self.assertIn("TimeoutError", text)
        self.assertIn(f"попыток: {kimi_worker.DEFAULT_RETRY_ATTEMPTS}", text)

    def test_profile_attempts_win_and_hard_limit_holds(self):
        with mock.patch.object(
            kimi_worker.urllib.request, "urlopen", side_effect=ConnectionResetError("обрыв")
        ) as opener:
            with self.assertRaises(RuntimeError) as caught:
                self.call(profile={"retry": {"attempts": 2}})
        self.assertEqual(opener.call_count, 2)
        self.assertIn("попыток: 2", str(caught.exception))
        self.assertEqual(
            kimi_worker.retry_settings({"retry": {"attempts": 50}})[0], kimi_worker.RETRY_ATTEMPTS_LIMIT
        )

    def test_defaults_are_documented_values(self):
        self.assertEqual(
            kimi_worker.retry_settings({}),
            (
                kimi_worker.DEFAULT_RETRY_ATTEMPTS,
                kimi_worker.DEFAULT_RETRY_BASE_DELAY_SEC,
                kimi_worker.DEFAULT_RETRY_MAX_DELAY_SEC,
            ),
        )

    def test_retry_log_has_no_key_authorization_or_payload(self):
        out, err = io.StringIO(), io.StringIO()
        with (
            mock.patch.object(kimi_worker.urllib.request, "urlopen", side_effect=[self.http_error(503), self.response()]),
            contextlib.redirect_stdout(out),
            contextlib.redirect_stderr(err),
        ):
            self.call(profile={})
        log = err.getvalue()
        self.assertIn(f"повтор 2/{kimi_worker.DEFAULT_RETRY_ATTEMPTS}", log)
        self.assertIn("HTTP 503", log)
        for secret in (self.KEY, "Authorization", "Bearer", self.PROMPT):
            self.assertNotIn(secret, log)
            self.assertNotIn(secret, out.getvalue())

    def test_successful_request_is_one_attempt_without_pauses(self):
        out, err = io.StringIO(), io.StringIO()
        with (
            mock.patch.object(kimi_worker.urllib.request, "urlopen", return_value=self.response()) as opener,
            contextlib.redirect_stdout(out),
            contextlib.redirect_stderr(err),
        ):
            answer = self.call(profile={})
        # Успешный запрос идёт как раньше: одна попытка, без строк повтора и без пауз
        self.assertEqual(opener.call_count, 1)
        self.assertEqual(self.sleeps, [])
        self.assertEqual(err.getvalue(), "")
        self.assertEqual(out.getvalue(), "")
        self.assertEqual(answer, self.payload)
        request_object = opener.call_args.args[0]
        self.assertEqual(request_object.full_url, "https://api.deepseek.com/chat/completions")
        sent = {name.lower(): value for name, value in request_object.headers.items()}
        self.assertEqual(sent["authorization"], f"Bearer {self.KEY}")
        self.assertEqual(sent["content-type"], "application/json")
        self.assertEqual(opener.call_args.kwargs["timeout"], kimi_worker.RUN_TIMEOUT_SEC)
        body = json.loads(request_object.data)
        self.assertEqual(
            body,
            {
                "model": self.MODEL,
                "messages": self.messages,
                "tools": kimi_worker.TOOLS,
                "tool_choice": "auto",
                "reasoning_effort": self.EFFORT,
            },
        )


class WriteAbortFinalizeTest(unittest.TestCase):
    """Обрыв write: сделанные правки — коммитом ветки, файлом .diff и последним частичным ответом."""

    def setUp(self):
        self.repo = Path(tempfile.mkdtemp(prefix="kimi-worker-abort-"))
        self.addCleanup(shutil.rmtree, self.repo, True)
        self.git("init", "-q")
        self.git("config", "user.email", "worker@example.invalid")
        self.git("config", "user.name", "worker test")
        self.git("config", "commit.gpgsign", "false")
        (self.repo / "a.txt").write_text("alpha\n", encoding="utf-8")
        self.git("add", "-A")
        self.git("commit", "-qm", "base")
        self.worktrees = Path(tempfile.mkdtemp(prefix="kimi-worker-abort-wt-"))
        self.addCleanup(shutil.rmtree, self.worktrees, True)
        env = mock.patch.dict(os.environ, {"BRIGADIER_WORKER_WORKTREES": str(self.worktrees)})
        env.start()
        self.addCleanup(env.stop)
        self.worktree, self.branch, self.base_sha = kimi_worker.prepare_worktree(self.repo, "HEAD")
        self.addCleanup(
            subprocess.run,
            ["git", "-C", str(self.repo), "worktree", "remove", "--force", str(self.worktree)],
            capture_output=True,
        )

    def git(self, *args, cwd=None):
        result = subprocess.run(["git", "-C", str(cwd or self.repo), *args], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def test_aborted_write_keeps_edits_diff_and_partial_answer(self):
        (self.worktree / "a.txt").write_text("alpha\nbeta\n", encoding="utf-8")
        (self.worktree / "new.txt").write_text("new\n", encoding="utf-8")
        with contextlib.redirect_stderr(io.StringIO()) as err:
            kimi_worker.keep_aborted_write(
                self.worktree, self.branch, self.base_sha, "правка после обрыва", "частичный ответ модели"
            )
        # Правки — коммитом ветки от зафиксированной базы, без атрибуции
        self.assertEqual(self.git("log", "-1", "--format=%s", cwd=self.worktree).strip(), "brigadier: правка после обрыва")
        self.assertNotEqual(self.git("rev-parse", "HEAD", cwd=self.worktree).strip(), self.base_sha)
        self.assertIn("+beta", self.git("show", "HEAD", cwd=self.worktree))
        # Дифф и частичный ответ лежат рядом с worktree, путь назван в stderr
        patch = Path(str(self.worktree) + ".diff").read_text(encoding="utf-8")
        self.assertIn("+beta", patch)
        self.assertIn("new.txt", patch)
        self.assertEqual(Path(str(self.worktree) + ".partial.txt").read_text(encoding="utf-8"), "частичный ответ модели")
        self.assertIn(str(self.worktree), err.getvalue())
        self.assertIn("ветка:", err.getvalue())
        self.assertIn("дифф:", err.getvalue())

    def test_missing_worktree_is_noop(self):
        with contextlib.redirect_stderr(io.StringIO()) as err:
            kimi_worker.keep_aborted_write(None, None, None, "задача", "ответ")
        self.assertEqual(err.getvalue(), "")


class EnginePathTest(unittest.TestCase):
    """Движок ищется в PATH, а без него — по абсолютному пути установки."""

    def test_path_binary_wins(self):
        with mock.patch.object(kimi_worker.shutil, "which", return_value="/opt/bin/vibememory"):
            self.assertEqual(kimi_worker.engine_binary(), "/opt/bin/vibememory")

    def test_install_path_is_the_fallback(self):
        home = Path(tempfile.mkdtemp(prefix="kimi-worker-home-"))
        self.addCleanup(shutil.rmtree, home, True)
        with (
            mock.patch.object(kimi_worker.shutil, "which", return_value=None),
            mock.patch.object(kimi_worker.Path, "home", return_value=home),
        ):
            expected = home / ".vibememory" / "bin" / "vibememory"
            self.assertEqual(kimi_worker.engine_binary(), str(expected))


class HelpTest(unittest.TestCase):
    """Справка: help и --help — один текст и код 0; ошибка разбора — подсказка в stderr."""

    def worker(self, *args):
        # Отдельный процесс: код возврата и потоки проверяются так, как их увидит вызывающий.
        # Справка печатается до чтения ключа и до сети, поэтому тест ничего не читает и не звонит.
        return subprocess.run(
            [sys.executable, str(MODULE_PATH), *args],
            capture_output=True,
            text=True,
            timeout=60,
            env={**os.environ, "BRIGADIER_WORKER_DEEPSEEK_KEY": "тестовый-ключ"},
        )

    def test_help_and_long_help_print_the_same_text(self):
        by_command = self.worker("help")
        by_flag = self.worker("--help")
        self.assertEqual(by_command.returncode, 0, by_command.stderr)
        self.assertEqual(by_flag.returncode, 0, by_flag.stderr)
        self.assertEqual(by_command.stdout, by_flag.stdout)
        self.assertTrue(by_command.stdout.strip())

    def test_every_command_is_named_in_help(self):
        text = self.worker("help").stdout
        for command in kimi_worker.COMMANDS:
            self.assertIn(command, text)

    def test_run_flags_and_their_values_are_named_in_help(self):
        text = self.worker("help").stdout
        for flag in ("--dir", "--base", "--brief", "--mode", "--model", "--effort"):
            self.assertIn(flag, text)
        # Допустимые значения и модель по умолчанию видны в справке
        for value in ("read", "write", "low", "high", "max", kimi_worker.DEFAULT_MODEL):
            self.assertIn(value, text)

    def test_run_help_prints_flags_and_runs_nothing(self):
        result = self.worker("run", "--help")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("--mode", result.stdout)
        # Запуска не было: ни ходов, ни квитанций, ни обращения к ключу
        self.assertNotIn("ход 1", result.stderr)

    def test_unknown_command_fails_with_help_hint(self):
        result = self.worker("frobnicate")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn("справка", result.stderr)
        self.assertIn("help", result.stderr)

    def test_unknown_flag_fails_with_help_hint(self):
        result = self.worker("check", "--frobnicate")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("справка", result.stderr)
        self.assertIn("help", result.stderr)


class BoardToolsTest(unittest.TestCase):
    """Общая доска: плоские заметки <owner>__<topic>.md, правка только своих, чтение любых."""

    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="kimi-board-root-"))
        self.addCleanup(shutil.rmtree, self.root, True)
        (self.root / "code.txt").write_text("код\n", encoding="utf-8")
        self.outside = Path(tempfile.mkdtemp(prefix="kimi-board-out-"))
        self.addCleanup(shutil.rmtree, self.outside, True)
        self.board = self.outside / "board"
        self.board.mkdir()
        (self.outside / "meta.json").write_text("{}", encoding="utf-8")

    def post(self, topic, content, old_string=None, write=False, agent="alpha"):
        arguments = {"topic": topic, "content": content}
        if old_string is not None:
            arguments["old_string"] = old_string
        return kimi_worker.call_tool(
            self.root, "board_post", arguments, write, board=self.board, agent_id=agent
        )

    def test_post_creates_own_note_and_read_reads_own_and_foreign(self):
        result = self.post("api", "контракт: foo() -> int\n")
        self.assertIn("alpha__api.md", result)
        note = self.board / "alpha__api.md"
        self.assertEqual(note.read_text(encoding="utf-8"), "контракт: foo() -> int\n")
        self.assertEqual(
            kimi_worker.call_tool(self.root, "board_read", {"name": "alpha__api.md"}, False, board=self.board),
            "контракт: foo() -> int\n",
        )
        # Чужая заметка, созданная напрямую в каталоге доски, читается своим инструментом
        (self.board / "beta__facts.md").write_text("beta: факт\n", encoding="utf-8")
        self.assertEqual(
            kimi_worker.call_tool(self.root, "board_read", {"name": "beta__facts.md"}, False, board=self.board),
            "beta: факт\n",
        )

    def test_old_string_replaces_exactly_one_and_failure_keeps_file(self):
        self.post("sol", "alpha beta\n")
        result = self.post("sol", "gamma", old_string="beta")
        self.assertIn("патч", result)
        self.assertEqual((self.board / "alpha__sol.md").read_text(encoding="utf-8"), "alpha gamma\n")
        broken = self.post("sol", "x", old_string="нет-такого")
        self.assertIn("ошибка", broken)
        self.assertEqual((self.board / "alpha__sol.md").read_text(encoding="utf-8"), "alpha gamma\n")

    def test_bad_topic_is_rejected_and_nothing_written_outside_board(self):
        for topic in ("../evil", "a/b", "x__y", "..", "a..b"):
            with self.subTest(topic=topic):
                result = self.post(topic, "плохо")
                self.assertIn("ошибка", result)
        self.assertEqual(list(self.board.iterdir()), [])
        self.assertEqual([p.name for p in self.outside.iterdir()], ["board", "meta.json"])
        self.assertEqual([p.name for p in self.root.iterdir()], ["code.txt"])

    def test_read_rejects_traversal_and_foreign_paths(self):
        for name in ("../meta.json", "alpha__x.md/../../meta.json", "/etc/hosts", "beta__a..b.md", "a/b__c.md", "bad.txt"):
            with self.subTest(name=name):
                result = kimi_worker.call_tool(
                    self.root, "board_read", {"name": name}, False, board=self.board
                )
                self.assertIn("ошибка", result)

    def test_list_finds_valid_notes_and_filters_query(self):
        (self.board / "alpha__api.md").write_text("контракт интерфейса\n", encoding="utf-8")
        (self.board / "beta__facts.md").write_text("Первая строка\nNeedle здесь\n", encoding="utf-8")
        (self.board / "garbage.txt").write_text("мусор\n", encoding="utf-8")
        (self.board / "bad__name__x.md").write_text("мусор\n", encoding="utf-8")
        listing = kimi_worker.call_tool(self.root, "board_list", {}, False, board=self.board)
        self.assertEqual(listing.splitlines(), ["alpha__api.md", "beta__facts.md"])
        found = kimi_worker.call_tool(self.root, "board_list", {"query": "needle"}, False, board=self.board)
        self.assertEqual(found, "beta__facts.md: Needle здесь")
        self.assertEqual(
            kimi_worker.call_tool(self.root, "board_list", {"query": "нет-совпадений"}, False, board=self.board),
            "(не найдено)",
        )

    def test_board_disabled_returns_error_string_without_raising(self):
        for name, arguments in (
            ("board_post", {"topic": "x", "content": "y"}),
            ("board_read", {"name": "alpha__x.md"}),
            ("board_list", {}),
        ):
            with self.subTest(name=name):
                result = kimi_worker.call_tool(self.root, name, arguments, False)
                self.assertIn("доска не подключена", result)
                self.assertIsInstance(result, str)

    def test_post_works_in_read_mode_while_write_file_stays_forbidden(self):
        result = self.post("note", "из режима чтения\n", write=False)
        self.assertIn("alpha__note.md", result)
        self.assertEqual((self.board / "alpha__note.md").read_text(encoding="utf-8"), "из режима чтения\n")
        with self.assertRaises(ValueError):
            kimi_worker.call_tool(
                self.root, "write_file", {"path": "new.txt", "content": "нельзя\n"}, False,
                board=self.board, agent_id="alpha",
            )
        self.assertFalse((self.root / "new.txt").exists())


class SmatRunBase(unittest.TestCase):
    """Общая обвязка запусков run: мок request, свои каталоги состояния и журналов."""

    def setUp(self):
        self.base = Path(tempfile.mkdtemp(prefix="kimi-smat-"))
        self.addCleanup(shutil.rmtree, self.base, True)
        self.repo = self.base / "repo"
        self.repo.mkdir()
        self.git("init", "-q")
        self.git("config", "user.email", "worker@example.invalid")
        self.git("config", "user.name", "worker test")
        self.git("config", "commit.gpgsign", "false")
        (self.repo / "a.txt").write_text("alpha\n", encoding="utf-8")
        self.git("add", "-A")
        self.git("commit", "-qm", "base")
        self.state = self.base / "state"
        self.worktrees = self.base / "worktrees"
        self.receipts = self.base / "vibememory"
        self.request_mock = None

    def git(self, *args):
        result = subprocess.run(["git", "-C", str(self.repo), *args], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def invoke(self, argv, responses, brief="бриф", extra_env=None):
        env = {
            "VIBEMEMORY_DIR": str(self.receipts),
            "BRIGADIER_WORKER_LOG": str(self.base / "runs.jsonl"),
            "BRIGADIER_WORKER_WORKTREES": str(self.worktrees),
            # Верхний уровень рекрутинга: глубина не задана; тесты этапа 2 переопределяют явно
            "BRIGADIER_RECRUIT_DEPTH": "",
        }
        if extra_env:
            env.update(extra_env)
        stack = contextlib.ExitStack()
        stack.enter_context(mock.patch.dict(os.environ, env))
        stack.enter_context(mock.patch.object(kimi_worker, "key_from_store", return_value="test-key"))
        self.request_mock = stack.enter_context(
            mock.patch.object(kimi_worker, "request", side_effect=responses)
        )
        stack.enter_context(mock.patch.object(kimi_worker, "event"))
        stack.enter_context(mock.patch.object(sys, "argv", ["kimi_worker.py", "run", *argv]))
        stack.enter_context(mock.patch.object(sys, "stdin", io.StringIO(brief)))
        out, err = io.StringIO(), io.StringIO()
        stack.enter_context(contextlib.redirect_stdout(out))
        stack.enter_context(contextlib.redirect_stderr(err))
        try:
            kimi_worker.main()
        finally:
            stack.close()
        return out.getvalue(), err.getvalue()


class SmatValidationTest(SmatRunBase):
    """Неверные --task-id/--agent-id и доска внутри рабочего каталога падают ДО request."""

    def test_invalid_task_id_fails_before_request(self):
        for value in ("../x", "a/b", ".hidden", "a..b", ""):
            with self.subTest(value=value):
                with self.assertRaises(ValueError):
                    self.invoke(
                        ["--mode", "read", "--dir", str(self.repo), "--task-id", value,
                         "--state-dir", str(self.state)],
                        [],
                    )
                self.request_mock.assert_not_called()

    def test_invalid_agent_id_fails_before_request(self):
        for value in ("a__b", "a b", "", "bad!", "x" * 41):
            with self.subTest(value=value):
                with self.assertRaises(ValueError):
                    self.invoke(
                        ["--mode", "read", "--dir", str(self.repo), "--agent-id", value,
                         "--board", str(self.base / "board")],
                        [],
                    )
                self.request_mock.assert_not_called()

    def test_board_inside_working_root_is_rejected_before_request(self):
        inside = self.repo / "board"
        for value in (str(inside), str(self.repo)):
            with self.subTest(value=value):
                with self.assertRaises(ValueError):
                    self.invoke(
                        ["--mode", "read", "--dir", str(self.repo), "--board", value],
                        [],
                    )
                self.request_mock.assert_not_called()
        # Отказ до создания каталога: артефактов внутри репозитория не осталось
        self.assertFalse(inside.exists())


def tool_turn(*calls):
    """Ответ модели с вызовами инструментов: пары (имя, аргументы)."""
    return {
        "choices": [{
            "message": {
                "role": "assistant",
                "content": None,
                "tool_calls": [
                    {
                        "id": f"call{index}",
                        "type": "function",
                        "function": {"name": name, "arguments": json.dumps(arguments, ensure_ascii=False)},
                    }
                    for index, (name, arguments) in enumerate(calls, 1)
                ],
            },
            "usage": {"prompt_tokens": 10, "completion_tokens": 5},
        }]
    }


def text_turn(text="готово"):
    return {
        "choices": [{
            "message": {"role": "assistant", "content": text},
            "usage": {"prompt_tokens": 10, "completion_tokens": 5},
        }]
    }


class WakeTest(SmatRunBase):
    """Wake: transcript.json и meta.json, продолжение сессии без новой ветки и накопленный дифф."""

    def wake_args(self, task_id="t1", resume=False):
        argv = [
            "--mode", "write", "--dir", str(self.repo), "--task-id", task_id,
            "--state-dir", str(self.state), "--board", str(self.base / "board"),
            "--agent-id", "alpha",
        ]
        if resume:
            argv.append("--resume")
        return argv

    def capturing(self, responses):
        """Мок request со снимком messages на момент каждого вызова: список мутирует по ходу."""
        queue = list(responses)
        seen = []

        def fake_request(key, model, messages, effort):
            seen.append(json.loads(json.dumps(messages, ensure_ascii=False)))
            outcome = queue.pop(0)
            if isinstance(outcome, Exception):
                raise outcome
            return outcome

        return fake_request, seen

    def first_responses(self):
        return [
            tool_turn(
                ("write_file", {"path": "b.txt", "content": "new\n"}),
                ("board_post", {"topic": "note", "content": "доска\n"}),
            ),
            text_turn("готово"),
        ]

    def test_first_run_saves_transcript_meta_and_branch(self):
        out, _err = self.invoke(self.wake_args(), self.first_responses(), brief="первый бриф")
        self.assertEqual(self.request_mock.call_count, 2)
        task_dir = self.state / "tasks" / "t1"
        transcript = task_dir / "transcript.json"
        meta_path = task_dir / "meta.json"
        self.assertTrue(transcript.is_file())
        self.assertTrue(meta_path.is_file())
        # Права transcript строго 0600
        self.assertEqual(stat.S_IMODE(os.stat(transcript).st_mode), 0o600)
        saved = json.loads(transcript.read_text(encoding="utf-8"))
        self.assertIsInstance(saved, list)
        self.assertEqual(saved[0]["role"], "system")
        self.assertEqual(saved[1]["role"], "user")
        self.assertTrue(any(m.get("tool_calls") for m in saved if m.get("role") == "assistant"))
        self.assertTrue(any("записано на доску" in m.get("content", "") for m in saved if m.get("role") == "tool"))
        self.assertEqual(saved[-1]["content"], "готово")
        meta = json.loads(meta_path.read_text(encoding="utf-8"))
        self.assertEqual(set(meta), {"root", "branch", "base_sha", "board", "agent_id", "mode"})
        self.assertEqual(meta["agent_id"], "alpha")
        self.assertEqual(meta["mode"], "write")
        self.assertEqual(meta["board"], str((self.base / "board").resolve()))
        self.assertRegex(meta["branch"], r"^brigadier/kimi-")
        self.assertEqual(len(meta["base_sha"]), 40)
        self.assertTrue(Path(meta["root"]).is_dir())
        self.assertTrue((Path(meta["root"]) / "b.txt").is_file())
        self.assertEqual((self.base / "board" / "alpha__note.md").read_text(encoding="utf-8"), "доска\n")
        self.assertIn("task-id: t1; session: t1 (новая)", out)
        self.assertIn(f"board: {(self.base / 'board').resolve()}", out)
        branches = self.git("branch", "--list", "brigadier/kimi-*").splitlines()
        self.assertEqual(len(branches), 1)

    def test_resume_reuses_worktree_and_accumulates_diff(self):
        self.invoke(self.wake_args(), self.first_responses(), brief="первый бриф")
        meta = json.loads((self.state / "tasks" / "t1" / "meta.json").read_text(encoding="utf-8"))
        responses = [
            tool_turn(("write_file", {"path": "a.txt", "old_string": "alpha", "content": "beta"})),
            text_turn("продолжил"),
        ]
        fake_request, seen = self.capturing(responses)
        with mock.patch.object(
            kimi_worker, "prepare_worktree", wraps=kimi_worker.prepare_worktree
        ) as prepare:
            out, _err = self.invoke(
                self.wake_args(resume=True), fake_request, brief="дельта-бриф: поправь a.txt"
            )
            prepare.assert_not_called()
        self.assertEqual(len(self.git("branch", "--list", "brigadier/kimi-*").splitlines()), 1)
        sent = seen[0]
        self.assertEqual(sent[0]["role"], "system")
        self.assertIn("Общая доска", sent[0]["content"])
        self.assertEqual(sent[-1]["role"], "user")
        self.assertIn("Продолжение твоей сессии (Wake)", sent[-1]["content"])
        self.assertIn("дельта-бриф: поправь a.txt", sent[-1]["content"])
        # История прошлого запуска в контексте: старый бриф и вызовы инструментов
        self.assertTrue(any(m.get("role") == "user" and "первый бриф" in m.get("content", "") for m in sent))
        self.assertTrue(any(m.get("role") == "assistant" and m.get("tool_calls") for m in sent))
        self.assertEqual(sent[1], {
            "role": "user",
            "content": f"Каталог работы: текущий корень.\nРежим: write.\nБриф:\nпервый бриф",
        })
        patch = Path(str(meta["root"]) + ".diff").read_text(encoding="utf-8")
        # Дифф от исходного base_sha: и правка первого запуска, и правка продолжения
        self.assertIn("+new", patch)
        self.assertIn("+beta", patch)
        self.assertIn("task-id: t1; session: t1 (возобновлена)", out)

    def test_resume_without_transcript_fails_before_request(self):
        task_dir = self.state / "tasks" / "t2"
        task_dir.mkdir(parents=True)
        (task_dir / "meta.json").write_text(json.dumps({
            "root": str(self.repo), "branch": "", "base_sha": "",
            "board": "", "agent_id": "alpha", "mode": "read",
        }), encoding="utf-8")
        with self.assertRaises(ValueError):
            self.invoke(
                ["--mode", "read", "--dir", str(self.repo), "--resume",
                 "--task-id", "t2", "--state-dir", str(self.state)],
                [],
            )
        self.request_mock.assert_not_called()

    def test_resume_context_overflow_fails_before_request(self):
        task_dir = self.state / "tasks" / "t3"
        task_dir.mkdir(parents=True)
        (task_dir / "meta.json").write_text(json.dumps({
            "root": str(self.repo), "branch": "", "base_sha": "",
            "board": "", "agent_id": "alpha", "mode": "read",
        }), encoding="utf-8")
        (task_dir / "transcript.json").write_text(json.dumps([
            {"role": "system", "content": "система"},
            {"role": "user", "content": "я" * 500},
        ], ensure_ascii=False), encoding="utf-8")
        with self.assertRaises(ValueError) as caught:
            self.invoke(
                ["--mode", "read", "--dir", str(self.repo), "--resume",
                 "--task-id", "t3", "--state-dir", str(self.state)],
                [],
                extra_env={"BRIGADIER_RESUME_MAX_CHARS": "100"},
            )
        self.request_mock.assert_not_called()
        self.assertIn("переполнен", str(caught.exception))

    def test_resume_mode_mismatch_fails_before_request_and_branch(self):
        task_dir = self.state / "tasks" / "t4"
        task_dir.mkdir(parents=True)
        (task_dir / "meta.json").write_text(json.dumps({
            "root": str(self.repo), "branch": "", "base_sha": "",
            "board": "", "agent_id": "alpha", "mode": "read",
        }), encoding="utf-8")
        (task_dir / "transcript.json").write_text(json.dumps([
            {"role": "system", "content": "система"},
            {"role": "user", "content": "бриф"},
        ], ensure_ascii=False), encoding="utf-8")
        with self.assertRaises(ValueError):
            self.invoke(
                ["--mode", "write", "--dir", str(self.repo), "--resume",
                 "--task-id", "t4", "--state-dir", str(self.state)],
                [],
            )
        self.request_mock.assert_not_called()
        self.assertEqual(self.git("branch", "--list", "brigadier/kimi-*").strip(), "")

    def test_exception_on_second_turn_keeps_transcript_and_resume_continues(self):
        board = self.base / "board"
        argv = [
            "--mode", "read", "--dir", str(self.repo), "--task-id", "t5",
            "--state-dir", str(self.state), "--board", str(board), "--agent-id", "alpha",
        ]
        with self.assertRaises(RuntimeError):
            self.invoke(
                argv,
                [tool_turn(("board_post", {"topic": "t", "content": "x"})), RuntimeError("сбой сети")],
                brief="бриф до сбоя",
            )
        transcript = self.state / "tasks" / "t5" / "transcript.json"
        self.assertTrue(transcript.is_file())
        saved = json.loads(transcript.read_text(encoding="utf-8"))
        self.assertTrue(any("записано на доску" in m.get("content", "") for m in saved if m.get("role") == "tool"))
        self.assertFalse(any(m.get("content") == "сбой сети" for m in saved))
        fake_request, seen = self.capturing([text_turn("после возобновления")])
        out, _err = self.invoke(argv + ["--resume"], fake_request, brief="дельта")
        self.assertEqual(self.request_mock.call_count, 1)
        sent = seen[0]
        self.assertEqual(sent[0]["role"], "system")
        self.assertTrue(any("записано на доску" in m.get("content", "") for m in sent if m.get("role") == "tool"))
        self.assertEqual(sent[-1]["role"], "user")
        self.assertIn("Продолжение твоей сессии (Wake)", sent[-1]["content"])
        self.assertIn("дельта", sent[-1]["content"])
        final = json.loads(transcript.read_text(encoding="utf-8"))
        self.assertEqual(final[-1]["content"], "после возобновления")
        self.assertIn("session: t5 (возобновлена)", out)


class RecruitTest(SmatRunBase):
    """Ограниченный Recruit (этап 2): слоты, бриф, дочерний процесс read-режима, секрет только в env."""

    KEY = "sk-recruit-secret-key-123"

    def recruit(self, **overrides):
        data = {
            "enabled": True,
            "max_recruits": 2,
            "slots_dir": self.base / "slots",
            "depth": 0,
            "effort": "high",
            "model": kimi_worker.DEFAULT_MODEL,
            "key": self.KEY,
            "agent_id": "alpha",
            "board": None,
        }
        data.update(overrides)
        return data

    def completed(self, stdout="", stderr="", returncode=0):
        return subprocess.CompletedProcess([], returncode, stdout=stdout, stderr=stderr)

    def test_disabled_and_depth_errors_do_not_spawn(self):
        with mock.patch.object(kimi_worker.subprocess, "run") as run:
            for recruit in (None, {}, self.recruit(enabled=False)):
                result = kimi_worker.call_tool(self.repo, "recruit_scout", {"task": "разведка"}, False, recruit=recruit)
                self.assertIn("выключен", result)
            deep = kimi_worker.call_tool(
                self.repo, "recruit_scout", {"task": "разведка"}, False, recruit=self.recruit(depth=1)
            )
            self.assertIn("лимит глубины рекрутинга", deep)
            run.assert_not_called()
        self.assertFalse((self.base / "slots").exists())

    def test_successful_child_process_argv_env_parser_and_output(self):
        board = self.base / "board"
        board.mkdir()
        slots = self.base / "slots"
        recruit = self.recruit(slots_dir=slots, max_recruits=3, board=board)
        task = "найди интерфейс экспорта отчёта"
        focus = ["src/export.py", "docs/api.md"]
        outputs = [
            self.completed(stdout="нашёл: export() -> str", stderr=""),
            self.completed(stdout="частично", stderr="ошибка сборки " + "x" * 2000, returncode=1),
            self.completed(stdout="утечка " + self.KEY + " конец", stderr=""),
        ]
        before_depth = os.environ.get("BRIGADIER_RECRUIT_DEPTH")
        with (
            mock.patch.dict(os.environ, {"BRIGADIER_RECRUIT_DEPTH": "", "BRIGADIER_WORKER": ""}),
            mock.patch.object(kimi_worker.subprocess, "run", side_effect=outputs) as run,
        ):
            first = kimi_worker.call_tool(
                self.repo, "recruit_scout", {"task": task, "focus_paths": focus}, False, recruit=recruit
            )
            self.assertIn("нашёл: export() -> str", first)
            self.assertEqual(run.call_count, 1)
            cmd = run.call_args.args[0]
            kwargs = run.call_args.kwargs
            env = kwargs["env"]
            # Дочерний процесс: read-режим, без --task-id, с доской и уникальным agent-id ребёнка
            self.assertEqual(cmd[0], sys.executable)
            self.assertEqual(cmd[1], str(MODULE_PATH.resolve()))
            self.assertEqual(cmd[2], "run")
            self.assertEqual(cmd[cmd.index("--mode") + 1], "read")
            self.assertEqual(cmd[cmd.index("--model") + 1], recruit["model"])
            self.assertEqual(cmd[cmd.index("--effort") + 1], "high")
            self.assertEqual(cmd[cmd.index("--dir") + 1], str(self.repo.resolve()))
            brief_path = slots / "slot-1" / "brief.md"
            self.assertEqual(cmd[cmd.index("--brief") + 1], str(brief_path))
            self.assertNotIn("--task-id", cmd)
            self.assertEqual(cmd[cmd.index("--board") + 1], str(board))
            child_id = cmd[cmd.index("--agent-id") + 1]
            self.assertTrue(kimi_worker.valid_agent_id(child_id))
            self.assertRegex(child_id, r"^[A-Za-z0-9_-]{1,40}$")
            self.assertNotIn("__", child_id)
            self.assertNotEqual(child_id, recruit["agent_id"])
            # Ключ только в env дочернего процесса, не в argv
            self.assertEqual(env["BRIGADIER_RECRUIT_DEPTH"], "1")
            self.assertEqual(env["BRIGADIER_WORKER"], "1")
            self.assertEqual(env["BRIGADIER_WORKER_DEEPSEEK_KEY"], self.KEY)
            self.assertIsNot(env, os.environ)
            self.assertNotEqual(os.environ.get("BRIGADIER_WORKER_DEEPSEEK_KEY"), self.KEY)
            for part in cmd:
                self.assertNotIn(self.KEY, str(part))
            self.assertNotIn(self.KEY, " ".join(cmd))
            self.assertEqual(kwargs["cwd"], str(self.repo.resolve()))
            self.assertEqual(kwargs["timeout"], kimi_worker.RECRUIT_TIMEOUT_SEC)
            self.assertTrue(kwargs["capture_output"])
            self.assertTrue(kwargs["text"])
            # Полученный argv проходит настоящий парсер скрипта без SystemExit
            parsed = kimi_worker.build_parser().parse_args(cmd[2:])
            self.assertEqual(parsed.command, "run")
            self.assertEqual(parsed.mode, "read")
            self.assertEqual(parsed.model, recruit["model"])
            self.assertEqual(parsed.effort, "high")
            self.assertEqual(parsed.brief, str(brief_path))
            self.assertEqual(parsed.dir, str(self.repo.resolve()))
            self.assertEqual(parsed.board, str(board))
            self.assertEqual(parsed.agent_id, child_id)
            # Бриф на русском: read-only, задача, пути, доска; ключа в брифе нет
            brief_text = brief_path.read_text(encoding="utf-8")
            self.assertIn(task, brief_text)
            self.assertIn(focus[0], brief_text)
            self.assertIn(focus[1], brief_text)
            self.assertIn("read", brief_text)
            self.assertIn("board_post", brief_text)
            self.assertNotIn(self.KEY, brief_text)
            # Слоты лежат ВНЕ worktree
            self.assertFalse(kimi_worker.in_tree(self.repo, slots))
            # Второй вызов: returncode=1 — хвост stderr и код возврата
            second = kimi_worker.call_tool(
                self.repo, "recruit_scout", {"task": "вторая разведка"}, False, recruit=recruit
            )
            self.assertIn("частично", second)
            self.assertIn("stderr (хвост):", second)
            self.assertIn("код возврата: 1", second)
            self.assertIn("x" * 100, second)
            # Третий вызов: ключ в stdout ребёнка заменён на ***
            third = kimi_worker.call_tool(
                self.repo, "recruit_scout", {"task": "третья разведка"}, False, recruit=recruit
            )
            self.assertIn("утечка *** конец", third)
            self.assertNotIn(self.KEY, third)
            self.assertEqual(os.environ.get("BRIGADIER_RECRUIT_DEPTH"), "")
        self.assertEqual(os.environ.get("BRIGADIER_RECRUIT_DEPTH"), before_depth)

    def test_atomic_slots_limit_and_disk_persistence(self):
        slots = self.base / "slots"
        recruit = self.recruit(slots_dir=slots, max_recruits=2)
        with mock.patch.object(
            kimi_worker.subprocess, "run", return_value=self.completed(stdout="ок")
        ) as run:
            first = kimi_worker.call_tool(self.repo, "recruit_scout", {"task": "раз"}, False, recruit=recruit)
            second = kimi_worker.call_tool(self.repo, "recruit_scout", {"task": "два"}, False, recruit=recruit)
            self.assertIn("ок", first)
            self.assertIn("ок", second)
            self.assertEqual(run.call_count, 2)
            self.assertTrue((slots / "slot-1").is_dir())
            self.assertTrue((slots / "slot-2").is_dir())
            self.assertFalse(kimi_worker.in_tree(self.repo, slots))
            self.assertFalse((self.repo / "recruit-slots").exists())
            third = kimi_worker.call_tool(self.repo, "recruit_scout", {"task": "три"}, False, recruit=recruit)
            self.assertIn("лимит помощников исчерпан", third)
            self.assertIn("максимум 2", third)
            self.assertEqual(run.call_count, 2)
            # Повторный запуск с теми же slots_dir видит занятые слоты на диске
            restarted = self.recruit(slots_dir=slots, max_recruits=2, agent_id="beta")
            fourth = kimi_worker.call_tool(
                self.repo, "recruit_scout", {"task": "четыре"}, False, recruit=restarted
            )
            self.assertIn("лимит помощников исчерпан", fourth)
            self.assertEqual(run.call_count, 2)

    def test_timeout_returns_error_string_and_keeps_running(self):
        slots = self.base / "slots"
        recruit = self.recruit(slots_dir=slots)
        expired = subprocess.TimeoutExpired(
            ["python"], 900, output="частичный вывод".encode("utf-8"), stderr="хвост ошибки"
        )
        with mock.patch.object(kimi_worker.subprocess, "run", side_effect=expired):
            result = kimi_worker.call_tool(self.repo, "recruit_scout", {"task": "разведка"}, False, recruit=recruit)
        self.assertIsInstance(result, str)
        self.assertIn("ошибка инструмента", result)
        self.assertIn("таймаут", result)
        self.assertIn("900", result)
        self.assertIn("частичный вывод", result)
        self.assertIn("хвост ошибки", result)
        self.assertNotIn(self.KEY, result)

    def test_invalid_arguments_return_error_without_spawning(self):
        slots = self.base / "slots"
        recruit = self.recruit(slots_dir=slots)
        bad_arguments = [
            {},
            {"task": ""},
            {"task": "   "},
            {"task": 123},
            {"task": "x" * 8001},
            {"task": "ок", "focus_paths": "src/a.py"},
            {"task": "ок", "focus_paths": [1, 2]},
            {"task": "ок", "focus_paths": ["a"] * 21},
            {"task": "ок", "focus_paths": ["x" * 301]},
        ]
        with mock.patch.object(kimi_worker.subprocess, "run") as run:
            for index, arguments in enumerate(bad_arguments):
                with self.subTest(index=index):
                    result = kimi_worker.call_tool(
                        self.repo, "recruit_scout", arguments, False, recruit=recruit
                    )
                    self.assertIsInstance(result, str)
                    self.assertIn("ошибка инструмента", result)
            run.assert_not_called()
        self.assertFalse(slots.exists())

    def test_help_in_real_child_process_lists_recruit_flags(self):
        result = subprocess.run(
            [sys.executable, str(MODULE_PATH), "help"],
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("--allow-recruit", result.stdout)
        self.assertIn("--max-recruits", result.stdout)

    def test_allow_recruit_with_write_mode_fails_before_request_and_branch(self):
        with self.assertRaises(ValueError) as caught:
            self.invoke(["--mode", "write", "--dir", str(self.repo), "--allow-recruit"], [])
        self.assertIn("read", str(caught.exception))
        self.request_mock.assert_not_called()
        self.assertEqual(self.git("branch", "--list", "brigadier/*").strip(), "")
        self.assertFalse(self.worktrees.exists())

    def test_allow_recruit_with_existing_depth_fails_before_http(self):
        with self.assertRaises(ValueError) as caught:
            self.invoke(
                ["--mode", "read", "--dir", str(self.repo), "--allow-recruit"],
                [],
                extra_env={"BRIGADIER_RECRUIT_DEPTH": "1"},
            )
        self.assertIn("помощники не могут нанимать помощников", str(caught.exception))
        self.request_mock.assert_not_called()

    def test_max_recruits_out_of_range_fails_before_http(self):
        for value in ("0", "4"):
            for extra in ([], ["--allow-recruit"]):
                with self.subTest(value=value, allow=bool(extra)):
                    with self.assertRaises(ValueError) as caught:
                        self.invoke(
                            ["--mode", "read", "--dir", str(self.repo), *extra, "--max-recruits", value],
                            [],
                        )
                    self.assertIn("max-recruits", str(caught.exception))
                    self.request_mock.assert_not_called()

    def test_full_run_reports_recruits_used_in_stdout_and_log(self):
        responses = [
            tool_turn(("recruit_scout", {"task": "найди экспорт", "focus_paths": ["a.txt"]})),
            text_turn("готово"),
        ]
        completed = self.completed(stdout="разведка: нашёл", stderr="")
        with mock.patch.object(kimi_worker.subprocess, "run", return_value=completed) as run:
            out, _err = self.invoke(
                [
                    "--mode", "read", "--dir", str(self.repo), "--task-id", "t1",
                    "--state-dir", str(self.state), "--allow-recruit",
                ],
                responses,
            )
        self.assertEqual(self.request_mock.call_count, 2)
        self.assertEqual(run.call_count, 1)
        self.assertIn("рекруты: использовано 1 из 2", out)
        self.assertIn("готово", out)
        lines = (self.base / "runs.jsonl").read_text(encoding="utf-8").splitlines()
        log = [json.loads(line) for line in lines]
        self.assertEqual(len(log), 1)
        self.assertEqual(log[0]["recruitsUsed"], 1)
        self.assertEqual(log[0]["taskId"], "t1")
        self.assertIs(log[0]["resumed"], False)
        brief_path = self.state / "tasks" / "t1" / "recruit-slots" / "slot-1" / "brief.md"
        self.assertTrue(brief_path.is_file())

    def test_timeout_inside_run_does_not_break_the_loop(self):
        responses = [
            tool_turn(("recruit_scout", {"task": "разведка"})),
            text_turn("готово после таймаута"),
        ]
        expired = subprocess.TimeoutExpired(["python"], 900)
        with mock.patch.object(kimi_worker.subprocess, "run", side_effect=expired):
            out, _err = self.invoke(
                [
                    "--mode", "read", "--dir", str(self.repo), "--state-dir", str(self.state),
                    "--allow-recruit",
                ],
                responses,
            )
        self.assertEqual(self.request_mock.call_count, 2)
        self.assertIn("готово после таймаута", out)
        self.assertIn("рекруты: использовано 1 из 2", out)

    def test_system_prompt_allows_recruit_scout_with_allow_recruit(self):
        # С рекрутингом запрет делегирования снят: и на первом запуске, и на --resume (messages[0] перезаписывается)
        base_argv = [
            "--mode", "read", "--dir", str(self.repo), "--state-dir", str(self.state),
            "--task-id", "t1", "--allow-recruit",
        ]
        for extra in ([], ["--resume"]):
            with self.subTest(resume=bool(extra)):
                self.invoke(base_argv + extra, [text_turn("готово")])
                messages = self.request_mock.call_args.args[2]
                self.assertEqual(messages[0]["role"], "system")
                content = messages[0]["content"]
                self.assertNotIn("никому не делегируй", content)
                self.assertIn("recruit_scout", content)

    def test_system_prompt_unchanged_without_allow_recruit(self):
        # Без --allow-recruit и без доски messages[0] побайтово равен SYSTEM
        self.invoke(
            ["--mode", "read", "--dir", str(self.repo), "--state-dir", str(self.state)],
            [text_turn("готово")],
        )
        messages = self.request_mock.call_args.args[2]
        self.assertEqual(messages[0]["content"], kimi_worker.SYSTEM)


if __name__ == "__main__":
    unittest.main()
