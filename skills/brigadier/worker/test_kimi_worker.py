#!/usr/bin/env python3
"""Регрессия путей worktree: /tmp в корне состояния и /private/tmp на диске — одна форма."""

import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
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


if __name__ == "__main__":
    unittest.main()
