#!/usr/bin/env python3
"""DeepSeek worker for Kimi: direct OpenAI-compatible API, no Claude Code runtime."""

import argparse
import base64
import datetime
import email.utils
import json
import os
from pathlib import Path
import random
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

MAX_TOOL_BYTES = 100_000
# Разведка по незнакомому репозиторию не укладывается в 40 ходов; настройка — переменная окружения
MAX_TURNS = int(os.environ.get("BRIGADIER_MAX_TURNS", "120"))
# Повторы одного HTTP-запроса: временный сбой сети и временный HTTP-код повторяются ограниченно.
# Именованные настройки профиля (retry.attempts, retry.baseDelaySec, retry.maxDelaySec) сильнее умолчаний;
# безопасные умолчания — не больше трёх повторов, короткие паузы. Обычный успешный запрос не меняется.
DEFAULT_RETRY_ATTEMPTS = 4
DEFAULT_RETRY_BASE_DELAY_SEC = 2.0
DEFAULT_RETRY_MAX_DELAY_SEC = 30.0
# Жёсткий предел повторов: бесконечный цикл запрещён даже с щедрым профилем
RETRY_ATTEMPTS_LIMIT = 10
# Доля случайного разброса паузы: параллельные запуски не повторяют запрос одновременно
RETRY_JITTER = 0.2
# Временные HTTP-коды: 408, 429 и 5xx из списка. Остальные 4xx постоянные и не повторяются
RETRYABLE_HTTP_STATUS = frozenset({408, 429, 500, 502, 503, 504})
# Тайм-ауты: длинный запрос хода и короткая проверка check — разные именованные значения
RUN_TIMEOUT_SEC = 180
CHECK_TIMEOUT_SEC = 30
# Команды воркера: из этого словаря строятся и choices, и раздел «Команды» справки — один источник
COMMANDS = {
    "check": "проверить доступ к API: один короткий запрос, ответ модели в stdout",
    "run": "выполнить задачу по брифу: ходы модели с инструментами, итоговая строка в stdout",
    "help": "показать эту справку и выйти (то же, что --help)",
}
DEFAULT_MODEL = "deepseek-flash"
VIBEMEMORY_BIN = "vibememory"
# Заголовок коммита: первая строка брифа без служебной приставки, не длиннее 72 символов
TITLE_PREFIX = "Задача (write):"
TITLE_LIMIT = 72
# Каталог worktree по умолчанию — как у worker.sh: временный каталог системы
# Поле worktreesDir личного профиля сильнее, переменная BRIGADIER_WORKER_WORKTREES сильнее профиля
DEFAULT_WORKTREES_DIR = str(Path(os.environ.get("TMPDIR") or "/tmp") / "brigadier-worktrees")
DEFAULT_LOG_FILE = Path(os.environ.get("XDG_CACHE_HOME") or (Path.home() / ".cache")) / "brigadier-worker" / "runs.jsonl"
# Профиль: сначала пользовательский каталог, потом поставляемый с навыком — как в worker.sh
PROFILE_DIRS = [
    Path(os.environ.get("BRIGADIER_WORKER_PROVIDERS") or (Path.home() / ".config" / "brigadier-worker" / "providers")),
    Path(__file__).resolve().parent / "providers",
]
# Шумные каталоги: target/ у Rust — 154 ГБ, остальные тоже не код; в них не спускаемся
BLOCKED_PARTS = {".env", ".git", ".license", ".ssh", "node_modules", "target", "dist", "build", ".venv", "__pycache__"}
MAX_LISTED_FILES = 2000
# SMAT: идентификаторы задачи и автора на доске — строгие регексы из общего контракта
TASK_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
AGENT_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,40}$")
TOPIC_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,80}$")
BOARD_NAME_RE = re.compile(r"^(?P<owner>[A-Za-z0-9_-]{1,40})__(?P<topic>[A-Za-z0-9][A-Za-z0-9._-]{0,80})\.md$")
BOARD_NAMES_LIMIT = 200
BOARD_LIST_CHARS = 30000
BOARD_READ_CHARS = 40000
BOARD_OFF = "ошибка инструмента: доска не подключена (нужен --task-id или --board)"
BOARD_TOOLS = ("board_post", "board_list", "board_read")
# Рекрутинг помощников-разведчиков (SMAT, этап 2): жёсткие пределы контракта
RECRUIT_DEFAULT_MAX = 2
RECRUIT_MAX_LIMIT = 3
RECRUIT_TASK_LIMIT = 8000
RECRUIT_FOCUS_LIMIT = 20
RECRUIT_FOCUS_ITEM_LIMIT = 300
RECRUIT_TIMEOUT_SEC = 900
RECRUIT_STDOUT_CHARS = 30000
RECRUIT_STDERR_CHARS = 1500
RECRUIT_OFF = "ошибка инструмента: recruit_scout выключен (нужен --allow-recruit в режиме read)"
RECRUIT_DEPTH_ERROR = "ошибка инструмента: лимит глубины рекрутинга (максимум 1 уровень помощников)"
# Предел размера контекста при --resume: символы JSON messages, иначе новый запуск
RESUME_MAX_CHARS_DEFAULT = 480000
TOOLS = [
    {"type": "function", "function": {"name": "list_files", "description": "List files below a relative directory", "parameters": {"type": "object", "properties": {"path": {"type": "string", "default": "."}}, "required": []}}},
    {"type": "function", "function": {"name": "read_file", "description": "Read a UTF-8 text file; large files page through offset/limit (1-based lines)", "parameters": {"type": "object", "properties": {"path": {"type": "string"}, "offset": {"type": "integer", "default": 1}, "limit": {"type": "integer", "default": 0}}, "required": ["path"]}}},
    {"type": "function", "function": {"name": "search_files", "description": "Search a literal string in text files below a relative directory", "parameters": {"type": "object", "properties": {"path": {"type": "string", "default": "."}, "query": {"type": "string"}}, "required": ["query"]}}},
    {"type": "function", "function": {"name": "write_file", "description": "Replace a text file; only in write mode. With old_string replaces the exactly-one occurrence of old_string with content, else writes content as the whole file", "parameters": {"type": "object", "properties": {"path": {"type": "string"}, "content": {"type": "string"}, "old_string": {"type": "string"}}, "required": ["path", "content"]}}},
    {"type": "function", "function": {"name": "board_post", "description": "Create or update own note <agent_id>__<topic>.md on the shared board; with old_string replaces the exactly-one occurrence, else writes the whole content", "parameters": {"type": "object", "properties": {"topic": {"type": "string"}, "content": {"type": "string"}, "old_string": {"type": "string"}}, "required": ["topic", "content"]}}},
    {"type": "function", "function": {"name": "board_list", "description": "List shared board notes; with query returns matching lines as <name>: <line>", "parameters": {"type": "object", "properties": {"query": {"type": "string"}}, "required": []}}},
    {"type": "function", "function": {"name": "board_read", "description": "Read a shared board note by full name <owner>__<topic>.md", "parameters": {"type": "object", "properties": {"name": {"type": "string"}}, "required": ["name"]}}},
    {"type": "function", "function": {"name": "recruit_scout", "description": "Recruit a read-only scout sub-worker for a narrow research task; only with --allow-recruit in read mode", "parameters": {"type": "object", "properties": {"task": {"type": "string"}, "focus_paths": {"type": "array", "items": {"type": "string"}}}, "required": ["task"]}}},
]
RECRUIT_SYSTEM_OLD = "Работай сам, никому не делегируй."
RECRUIT_SYSTEM_NEW = (
    "Для чтения незнакомого кода можно звать помощников через recruit_scout в пределах лимита; "
    "правки кода и итоговую проверку делай сам."
)

SYSTEM = """Ты внешний исполнитель Kimi-бригадира. Работай сам, никому не делегируй.
Действуй инструментами, не выдумывай содержимое. Работай только в переданном каталоге.
Не читай секреты, .env, .git, .license и ключи. Не коммить и не пушь.
Большие файлы читай порциями read_file с offset/limit; точечные правки делай write_file с old_string (ровно одно вхождение).
Если тест падает дважды по одной причине — остановись и опиши, не перебирай вариации.
В конце дай короткий итог: сделано, проверено, не удалось."""



def build_system(board, agent_id, allow_recruit):
    """Системный текст для messages[0]: при рекрутинге снимаем запрет делегирования, иначе SYSTEM байт в байт."""
    text = SYSTEM + (board_block(board, agent_id) if board is not None else "")
    if allow_recruit:
        text = text.replace(RECRUIT_SYSTEM_OLD, RECRUIT_SYSTEM_NEW)
    return text


def engine_binary():
    """Путь движка: из PATH, иначе туда, куда его кладёт `vibememory install`."""
    return shutil.which(VIBEMEMORY_BIN) or str(Path.home() / ".vibememory" / "bin" / VIBEMEMORY_BIN)


def event(*args, cwd=None):
    """Событие состояния сессии в движке VibeMemory: тихо, необязательно, у самого исполнителя не срабатывает.

    Без KIMI_CODE_SESSION_ID движок берёт активную сессию по каталогу, поэтому событие идёт
    в каталоге проверяемого проекта (``cwd``), а не в том, откуда запустили воркер.
    """
    if os.environ.get("BRIGADIER_WORKER") == "1":
        return
    try:
        exe = engine_binary()
        if not Path(exe).is_file():
            return
        subprocess.run([exe, "brigadier", "event", *args], cwd=cwd, capture_output=True, timeout=5)
    except Exception:
        pass


def load_profile():
    """Профиль провайдера: цены и путь журнала; нет файла — пустой словарь."""
    for directory in PROFILE_DIRS:
        try:
            return json.loads((directory / "deepseek.json").read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
    return {}


def log_file(profile):
    """Журнал запусков: переменная окружения, затем logFile профиля, затем общий путь."""
    configured = os.environ.get("BRIGADIER_WORKER_LOG") or profile.get("logFile")
    path = Path(os.path.expanduser(str(configured))) if configured else DEFAULT_LOG_FILE
    return path


def write_log(profile, path, line):
    """Одна JSON-строка на запуск, поля те же, что у worker.sh."""
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("a", encoding="utf-8") as handle:
            handle.write(json.dumps(line, ensure_ascii=False) + "\n")
    except OSError as error:
        print(f"журнал не записан: {error}", file=sys.stderr)


RECEIPTS_NAME = "brigadier-receipts.jsonl"
# Номер сигнала, снявшего процесс: finally допишет его в причину квитанции
SIGNAL_STATE = {"number": None}


def receipts_path():
    """Файл квитанций запуска: независимый след рядом с состоянием движка."""
    base = os.environ.get("VIBEMEMORY_DIR") or str(Path.home() / ".vibememory")
    return Path(os.path.expanduser(base)) / RECEIPTS_NAME


def write_receipt(kind, verdict, reason, model, directory):
    """Квитанция попытки check/run по контракту; ошибка записи worker не валит."""
    try:
        path = receipts_path()
        path.parent.mkdir(parents=True, exist_ok=True)
        line = {
            "ts": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "cwd": str(canonical(directory or ".")),
            "kind": kind,
            "verdict": verdict,
            "reason": reason or None,
            "model": model or None,
            "pid": os.getpid(),
        }
        with path.open("a", encoding="utf-8") as handle:
            handle.write(json.dumps(line, ensure_ascii=False) + "\n")
    except Exception as error:
        print(f"квитанция не записана: {error}", file=sys.stderr)


def on_signal(signum, _frame):
    """SIGTERM: SystemExit, чтобы finally успел записать журнал и квитанцию."""
    SIGNAL_STATE["number"] = signum
    raise SystemExit(128 + signum)


def cost_of(profile, model, hit, miss, out):
    """Стоимость по usage и ценам профиля; нет цен — None."""
    price = (profile.get("prices") or {}).get(model)
    if not price:
        return None
    return (hit * price["inputHit"] + miss * price["inputMiss"] + out * price["output"]) / 1e6


def key_from_store():
    env = os.environ.get("BRIGADIER_WORKER_DEEPSEEK_KEY") or os.environ.get("DEEPSEEK_API_KEY")
    if env:
        return env
    if sys.platform == "darwin":
        user = os.environ.get("USER") or subprocess.check_output(["id", "-un"], text=True).strip()
        result = subprocess.run(["security", "find-generic-password", "-s", "brigadier-worker-deepseek", "-a", user, "-w"], capture_output=True, text=True)
        if result.returncode == 0:
            return result.stdout.strip()
    raise RuntimeError("ключ DeepSeek не найден: worker.sh set-key deepseek")


def retry_settings(profile):
    """Число попыток, базовая пауза и верхний предел паузы: именованные настройки профиля с умолчаниями."""
    node = (profile or {}).get("retry") or {}
    if not isinstance(node, dict):
        node = {}

    def number(name, default, integer=False):
        try:
            value = int(node[name]) if integer else float(node[name])
        except (KeyError, TypeError, ValueError):
            return default
        if integer:
            return value if value >= 1 else default
        return value if value > 0 else default

    attempts = min(number("attempts", DEFAULT_RETRY_ATTEMPTS, True), RETRY_ATTEMPTS_LIMIT)
    base_delay = number("baseDelaySec", DEFAULT_RETRY_BASE_DELAY_SEC)
    max_delay = number("maxDelaySec", DEFAULT_RETRY_MAX_DELAY_SEC)
    return attempts, base_delay, max_delay


def retry_after_seconds(headers):
    """Retry-After в секундах: число секунд или HTTP-дата; None — заголовка нет или он не разобран."""
    try:
        raw = headers.get("Retry-After") if headers is not None else None
    except (AttributeError, TypeError, ValueError):
        return None
    if not raw:
        return None
    raw = str(raw).strip()
    if raw.isdigit():
        return float(raw)
    try:
        moment = email.utils.parsedate_to_datetime(raw)
    except (TypeError, ValueError):
        return None
    if moment is None:
        return None
    if moment.tzinfo is None:
        moment = moment.replace(tzinfo=datetime.timezone.utc)
    return max((moment - datetime.datetime.now(datetime.timezone.utc)).total_seconds(), 0.0)


def backoff_delay(attempt, base_delay, max_delay):
    """Exponential backoff с небольшим jitter, не выше верхнего предела."""
    raw = base_delay * (2 ** max(attempt - 1, 0)) * (1.0 + random.uniform(-RETRY_JITTER, RETRY_JITTER))
    return max(min(raw, max_delay), 0.0)


def transient_class(error):
    """Класс временного сбоя для журнала повторов; None — ошибка постоянная, повторять нельзя.

    Класс — только тип сбоя (TimeoutError, URLError, ConnectionError, HTTP <код>), без тел ответов
    и без догадок о причине: DNS отдельной причиной не объявляется.
    """
    if isinstance(error, urllib.error.HTTPError):
        return f"HTTP {error.code}" if error.code in RETRYABLE_HTTP_STATUS else None
    if isinstance(error, (TimeoutError, socket.timeout)):
        return "TimeoutError"
    if isinstance(error, ConnectionError):
        return type(error).__name__
    if isinstance(error, urllib.error.URLError):
        return "URLError"
    return None


def request(key, model, messages, effort, timeout=None, profile=None):
    """Один HTTP-запрос к API с ограниченными повторами временных сбоев.

    Повторяется только сам HTTP-запрос (не ход и не запуск целиком): постоянные 4xx, кроме 408/429,
    завершают вызов сразу. Пауза — Retry-After, иначе exponential backoff с небольшим jitter.
    На каждом повторе в stderr пишется номер попытки, прошедшее время и класс ошибки — без ключа,
    без промптов и без ответов модели.
    """
    profile = load_profile() if profile is None else profile
    attempts, base_delay, max_delay = retry_settings(profile)
    timeout = RUN_TIMEOUT_SEC if timeout is None else timeout
    body = {"model": model, "messages": messages, "tools": TOOLS, "tool_choice": "auto", "reasoning_effort": effort}
    data = json.dumps(body).encode()
    started = time.monotonic()
    last_reason = "запрос не выполнен"
    attempt = 1
    while True:
        kind = "?"
        hint = None
        req = urllib.request.Request(
            "https://api.deepseek.com/chat/completions",
            data=data,
            headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"},
        )
        try:
            with urllib.request.urlopen(req, timeout=timeout) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            kind = transient_class(error)
            if kind is None:
                # Постоянная ошибка: тело ответа остаётся в сообщении, как и раньше
                detail = error.read().decode(errors="replace")[:1000]
                raise RuntimeError(f"DeepSeek HTTP {error.code}: {detail}") from None
            try:
                error.read()
            except Exception:
                pass
            last_reason = f"DeepSeek {kind}"
            hint = retry_after_seconds(error.headers)
        except (TimeoutError, socket.timeout):
            kind = "TimeoutError"
            last_reason = f"DeepSeek TimeoutError: ответа нет за {timeout:g} с"
        except ConnectionError as error:
            kind = type(error).__name__
            last_reason = f"DeepSeek {kind}"
        except urllib.error.URLError as error:
            kind = "URLError"
            reason = type(error.reason).__name__ if error.reason is not None else ""
            last_reason = f"DeepSeek URLError{': ' + reason if reason else ''}"
        # Сюда попадаем только на временном сбое: повтор или понятная первопричина с числом попыток
        if attempt >= attempts:
            break
        delay = backoff_delay(attempt, base_delay, max_delay) if hint is None else hint
        delay = min(max(delay, 0.0), max_delay)
        note = " (Retry-After)" if hint is not None else ""
        print(
            f"повтор {attempt + 1}/{attempts}: {kind} · прошло {time.monotonic() - started:.1f}с · "
            f"пауза {delay:.1f}с{note}",
            file=sys.stderr,
            flush=True,
        )
        if delay > 0:
            time.sleep(delay)
        attempt += 1
    raise RuntimeError(f"{last_reason}; попыток: {attempts}")


def canonical(value):
    """Единственная каноническая форма пути: симлинки раскрыты (/tmp → /private/tmp на macOS)."""
    return Path(value).resolve()


def safe_path(root, value):
    # Корень и запрошенный путь приводим к одной форме до сравнения: иначе /tmp/... и /private/tmp/...
    # никогда не совпадут и любая операция будет отклонена
    root = canonical(root)
    path = Path(value or ".")
    if path.is_absolute() or is_blocked(path.parts):
        raise ValueError("путь запрещён")
    resolved = canonical(root / path)
    try:
        resolved.relative_to(root)
    except ValueError:
        raise ValueError("путь вне каталога работы") from None
    return resolved


def in_tree(directory, path):
    """Путь после раскрытия симлинков остаётся внутри каталога."""
    try:
        canonical(path).relative_to(canonical(directory))
    except ValueError:
        return False
    return True


def is_blocked(parts):
    """Часть пути из закрытых каталогов, секретов и шумных сборок."""
    return any(part in BLOCKED_PARTS or part.startswith(".env") for part in parts)


def git_text_files(directory, limit):
    """Список файлов из git: --cached --others --exclude-standard учитывает .gitignore; вне git — None."""
    try:
        top = subprocess.run(
            ["git", "-C", str(directory), "rev-parse", "--show-toplevel"],
            capture_output=True, text=True, timeout=30,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if top.returncode != 0 or not top.stdout.strip():
        return None
    repo = canonical(top.stdout.strip())
    try:
        listing = subprocess.run(
            ["git", "-C", str(repo), "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
            capture_output=True, timeout=30,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if listing.returncode != 0:
        return None
    directory = canonical(directory)
    found = []
    for raw in listing.stdout.split(b"\0"):
        if not raw:
            continue
        path = repo / os.fsdecode(raw)
        try:
            relative = path.relative_to(directory)
        except ValueError:
            continue
        if is_blocked(relative.parts):
            continue
        try:
            if in_tree(directory, path) and path.is_file():
                found.append(path)
        except OSError:
            continue
        if len(found) >= limit:
            break
    return sorted(found)


def text_files(directory, limit=MAX_LISTED_FILES):
    """Файлы каталога: в git — по ls-files с фильтром запрошенного подкаталога, иначе обход без шумных каталогов."""
    if not directory.exists():
        return []
    if directory.is_file():
        return [directory] if in_tree(directory.parent, directory) else []
    listed = git_text_files(directory, limit)
    if listed is not None:
        return listed
    found = []
    for current, dirnames, filenames in os.walk(directory):
        # Каталоги отсекаются до спуска: target/ не читается вообще
        dirnames[:] = [name for name in sorted(dirnames) if not is_blocked([name])]
        for name in sorted(filenames):
            path = Path(current) / name
            if is_blocked([name]):
                continue
            try:
                if in_tree(directory, path) and path.is_file():
                    found.append(path)
            except OSError:
                continue
            if len(found) >= limit:
                return sorted(found)
    return sorted(found)


def atomic_write(path, text, mode=None):
    """Атомарная запись файла: временный файл в том же каталоге и os.replace; временный — только свой."""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temp_name = tempfile.mkstemp(dir=str(path.parent), prefix=f".{path.name}.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
        if mode is not None:
            os.chmod(temp_name, mode)
        os.replace(temp_name, path)
    except BaseException:
        try:
            os.unlink(temp_name)
        except OSError:
            pass
        raise


def valid_task_id(value):
    """Идентификатор задачи: регекс контракта и никакого «..»."""
    return isinstance(value, str) and ".." not in value and bool(TASK_ID_RE.match(value))


def valid_agent_id(value):
    """Авторская область на доске: регекс контракта, без разделителя «__»."""
    return isinstance(value, str) and "__" not in value and bool(AGENT_ID_RE.match(value))


def valid_topic(value):
    """Тема заметки: регекс контракта, без «..» и без разделителя «__»."""
    return isinstance(value, str) and ".." not in value and "__" not in value and bool(TOPIC_RE.match(value))


def valid_board_name(name):
    """Полное имя заметки <owner>__<topic>.md: ровно один разделитель, без путей и «..»."""
    if not isinstance(name, str) or "/" in name or "\\" in name or ".." in name:
        return False
    match = BOARD_NAME_RE.match(name)
    if not match:
        return False
    owner, topic = match.group("owner"), match.group("topic")
    return "__" not in owner and "__" not in topic


def board_path(board, name):
    """Путь заметки на доске: имя уже проверено, путь обязан остаться прямо в каталоге доски."""
    root = canonical(board)
    path = root / name
    if canonical(path.parent) != root or not in_tree(root, path):
        raise ValueError("путь вне каталога доски")
    return path


def clip_text(text, limit):
    """Обрезка длинного ответа с пометкой."""
    if len(text) <= limit:
        return text
    return text[:limit] + "\n[обрезано]"


def board_block(board, agent_id):
    """Блок инструкций доски для системного промпта: только при активной доске."""
    return (
        f"\n\nОбщая доска: {board}\n"
        f"Твой agent_id: {agent_id}; свои заметки: <agent_id>__<topic>.md, то есть {agent_id}__<topic>.md.\n"
        "Читать и искать можно любые заметки доски (board_list, board_read); создавать и править — только свои "
        f"файлы с префиксом {agent_id}__. Короткие записи: контракт интерфейса, факт с путь:строка, решение. "
        "Код — в репозиторий, не на доску."
    )


def board_post(board, agent_id, arguments):
    """Создать или обновить свою заметку на доске атомарно, только в каталоге доски."""
    topic = arguments.get("topic")
    if not valid_topic(topic):
        return f"ошибка инструмента: недопустимый topic заметки доски: {topic!r}"
    name = f"{agent_id}__{topic}.md"
    if not valid_board_name(name):
        return f"ошибка инструмента: недопустимое имя заметки доски: {name}"
    try:
        target = board_path(board, name)
    except ValueError as error:
        return f"ошибка инструмента: {error}"
    content = arguments.get("content")
    if not isinstance(content, str):
        return "ошибка инструмента: content должен быть строкой"
    old = arguments.get("old_string")
    if old is not None and target.is_file():
        if not isinstance(old, str):
            return "ошибка инструмента: old_string должен быть строкой"
        current = target.read_text(errors="replace")
        count = current.count(old)
        if count != 1:
            return f"ошибка инструмента: old_string встречается {count} раз, нужен ровно 1"
        atomic_write(target, current.replace(old, content, 1))
        return f"патч применён на доску: {name}"
    atomic_write(target, content)
    return f"записано на доску: {name}"


def board_list(board, arguments):
    """Список валидных заметок доски по имени; с query — совпавшие строки регистронезависимо."""
    root = canonical(board)
    try:
        names = sorted(name for name in os.listdir(root) if valid_board_name(name))
    except OSError:
        names = []
    names = names[:BOARD_NAMES_LIMIT]
    query = arguments.get("query")
    if not query:
        return "\n".join(names) or "(пусто)"
    needle = str(query).lower()
    matches = []
    for name in names:
        try:
            text = (root / name).read_text(errors="replace")
        except OSError:
            continue
        for line in text.splitlines():
            if needle in line.lower():
                matches.append(f"{name}: {line[:500]}")
    return clip_text("\n".join(matches) or "(не найдено)", BOARD_LIST_CHARS)


def board_read(board, arguments):
    """Прочитать любую валидную заметку доски по полному имени, с лимитом длины."""
    name = arguments.get("name")
    if not valid_board_name(name):
        return f"ошибка инструмента: недопустимое имя заметки доски: {name!r}"
    try:
        target = board_path(board, name)
    except ValueError as error:
        return f"ошибка инструмента: {error}"
    try:
        text = target.read_text(errors="replace")
    except OSError as error:
        return f"ошибка инструмента: заметка не прочитана: {error}"
    return clip_text(text, BOARD_READ_CHARS)


def recruit_child_id(agent_id, slot):
    """agent_id ребёнка: первая часть (agent_id[:30] + "-s<slot>") без «__», валидный по регексу."""
    base = re.sub(r"[^A-Za-z0-9_-]", "-", str(agent_id or "worker"))[:30]
    while "__" in base:
        base = base.replace("__", "-")
    base = base or "worker"
    candidate = f"{base}-s{slot}"
    # Длина и регекс — по контракту: максимум 40 символов, «__» отсутствует
    return candidate[:40]


def recruit_slots_used(slots_dir):
    """Число фактически занятых слотов slot-* на диске; нет каталога — ноль."""
    if slots_dir is None:
        return 0
    try:
        return sum(
            1
            for name in os.listdir(slots_dir)
            if name.startswith("slot-") and (Path(slots_dir) / name).is_dir()
        )
    except OSError:
        return 0


def recruit_brief(task, focus_paths, board):
    """Текст брифа помощника-разведчика на русском: read-only, доска, без вложенного рекрутинга."""
    lines = [
        "Ты — read-only помощник-разведчик основного исполнителя.",
        "Код не меняй: у тебя режим read, запись (`write_file`) запрещена harness.",
        "Не читай секреты, .env, .git, .license и ключи. Не коммить и не пушь.",
        "",
        "Задача:",
        task,
        "",
    ]
    if focus_paths:
        lines.append("Пути для разведки (focus_paths):")
        lines.extend(f"- {item}" for item in focus_paths)
    else:
        lines.append("Пути для разведки (focus_paths): не заданы — выбери сам по задаче.")
    if board is not None:
        lines.extend([
            "",
            f"Общая доска подключена: {board}",
            "Подробные находки (интерфейсы, факты с `путь:строка`, выводы) сохрани через board_post своими заметками,",
            "а в финальном ответе верни краткую сводку с указанием имён своих заметок на доске.",
        ])
    lines.extend(["", "Не нанимай помощников сам (технически закрыто глубиной окружения)."])
    return "\n".join(lines) + "\n"


def decode_output(value):
    """Вывод из TimeoutExpired: bytes декодируем мягко, None — пустая строка."""
    if value is None:
        return ""
    if isinstance(value, bytes):
        return value.decode(errors="replace")
    return str(value)


def recruit_scout(root, arguments, recruit):
    """Ограниченный Recruit: атомарный слот, бриф и дочерний процесс read-режима."""
    if not recruit or not recruit.get("enabled"):
        return RECRUIT_OFF
    if int(recruit.get("depth") or 0) >= 1:
        return RECRUIT_DEPTH_ERROR
    # Валидация аргументов до занятия слота: неверный вызов не тратит лимит помощников
    task = arguments.get("task")
    if not isinstance(task, str):
        return "ошибка инструмента: task должен быть непустой строкой"
    task = task.strip()
    if not task:
        return "ошибка инструмента: task не должен быть пустым"
    if len(task) > RECRUIT_TASK_LIMIT:
        return f"ошибка инструмента: task длиннее {RECRUIT_TASK_LIMIT} символов"
    if "focus_paths" in arguments:
        focus_paths = arguments["focus_paths"]
    else:
        focus_paths = []
    if not isinstance(focus_paths, list):
        return "ошибка инструмента: focus_paths должен быть списком строк"
    if len(focus_paths) > RECRUIT_FOCUS_LIMIT:
        return f"ошибка инструмента: focus_paths длиннее {RECRUIT_FOCUS_LIMIT} элементов"
    for item in focus_paths:
        if not isinstance(item, str):
            return "ошибка инструмента: focus_paths должен содержать только строки"
        if len(item) > RECRUIT_FOCUS_ITEM_LIMIT:
            return f"ошибка инструмента: элемент focus_paths длиннее {RECRUIT_FOCUS_ITEM_LIMIT} символов"
    max_recruits = int(recruit.get("max_recruits") or RECRUIT_DEFAULT_MAX)
    slots_dir = Path(recruit["slots_dir"])
    try:
        slots_dir.mkdir(parents=True, exist_ok=True)
    except OSError as error:
        return f"ошибка инструмента: каталог слотов не создан: {error}"
    # Атомарное занятие слота: os.mkdir не имеет гонки, FileExistsError — слот уже занят
    slot_dir = None
    slot_num = None
    for index in range(1, max_recruits + 1):
        candidate = slots_dir / f"slot-{index}"
        try:
            os.mkdir(candidate)
        except FileExistsError:
            continue
        except OSError as error:
            return f"ошибка инструмента: слот помощника не занят: {error}"
        slot_dir, slot_num = candidate, index
        break
    if slot_dir is None:
        return f"ошибка инструмента: лимит помощников исчерпан (максимум {max_recruits} за задачу)"
    board = recruit.get("board")
    brief_path = slot_dir / "brief.md"
    try:
        atomic_write(brief_path, recruit_brief(task, focus_paths, board))
    except OSError as error:
        return f"ошибка инструмента: бриф помощника не записан: {error}"
    key = str(recruit.get("key") or "")
    cmd = [
        sys.executable,
        str(Path(__file__).resolve()),
        "run",
        "--mode", "read",
        "--dir", str(root),
        "--model", recruit["model"],
        "--effort", recruit["effort"],
        "--brief", str(brief_path),
    ]
    if board is not None:
        cmd += ["--board", str(board), "--agent-id", recruit_child_id(recruit.get("agent_id"), slot_num)]
    # Копия окружения: секрет и глубина только в env дочернего процесса, глобальный os.environ не трогаем
    env = os.environ.copy()
    env["BRIGADIER_RECRUIT_DEPTH"] = "1"
    env["BRIGADIER_WORKER"] = "1"
    env["BRIGADIER_WORKER_DEEPSEEK_KEY"] = key
    try:
        result = subprocess.run(
            cmd,
            cwd=str(root),
            env=env,
            capture_output=True,
            text=True,
            timeout=RECRUIT_TIMEOUT_SEC,
        )
    except subprocess.TimeoutExpired as error:
        text = f"ошибка инструмента: помощник превысил лимит времени {RECRUIT_TIMEOUT_SEC}с (таймаут)"
        out_tail = decode_output(error.stdout)[-RECRUIT_STDERR_CHARS:]
        err_tail = decode_output(error.stderr)[-RECRUIT_STDERR_CHARS:]
        if out_tail:
            text += f"\nstdout (хвост): {out_tail}"
        if err_tail:
            text += f"\nstderr (хвост): {err_tail}"
        if key:
            text = text.replace(key, "***")
        return text
    stdout = result.stdout or ""
    if not stdout:
        text = "(пустой ответ)"
    elif len(stdout) > RECRUIT_STDOUT_CHARS:
        text = "…показан хвост…\n" + stdout[-RECRUIT_STDOUT_CHARS:]
    else:
        text = stdout
    if result.returncode != 0:
        stderr = (result.stderr or "")[-RECRUIT_STDERR_CHARS:]
        text += f"\nstderr (хвост): {stderr}\nкод возврата: {result.returncode}"
    # Страховка от случайной печати ключа ребёнком
    if key:
        text = text.replace(key, "***")
    return text


def call_tool(root, name, arguments, write, board=None, agent_id=None, recruit=None):
    # Рекрутинг помощника: отдельный инструмент, не завязанный на safe_path репозитория
    if name == "recruit_scout":
        return recruit_scout(canonical(root), arguments, recruit)
    # Инструменты доски живут отдельно от safe_path репозитория и работают в обоих режимах
    if name in BOARD_TOOLS:
        if board is None:
            return BOARD_OFF
        if name == "board_post":
            if not valid_agent_id(agent_id):
                return f"ошибка инструмента: недопустимый agent_id: {agent_id!r}"
            return board_post(board, agent_id, arguments)
        if name == "board_list":
            return board_list(board, arguments)
        return board_read(board, arguments)
    # Одна каноническая форма для разрешённого каталога и всех возвращаемых путей
    root = canonical(root)
    path = safe_path(root, arguments.get("path", "."))
    if name == "list_files":
        lines = [str(p.relative_to(root)) for p in text_files(path, MAX_LISTED_FILES)]
        return "\n".join(lines) or "(пусто)"
    if name == "read_file":
        text = path.read_bytes().decode(errors="replace")
        lines = text.splitlines(keepends=True)
        offset = max(int(arguments.get("offset") or 1), 1)
        limit = max(int(arguments.get("limit") or 0), 0)
        total = len(lines)
        if offset > 1 or limit:
            end = offset - 1 + limit if limit else total
            text = "".join(lines[offset - 1:end])
        encoded = text.encode()
        if len(encoded) > MAX_TOOL_BYTES:
            text = encoded[:MAX_TOOL_BYTES].decode(errors="replace") + "\n[обрезано]"
        if offset > 1 or limit:
            shown_end = min(offset - 1 + (limit or total), total)
            text = f"[строки {offset}-{shown_end} из {total}]\n" + text
        return text
    if name == "search_files":
        query = arguments["query"]
        matches = []
        for item in text_files(path, MAX_LISTED_FILES):
            try:
                for number, line in enumerate(item.read_text(errors="replace").splitlines(), 1):
                    if query in line:
                        matches.append(f"{item.relative_to(root)}:{number}:{line[:500]}")
                        if len(matches) >= 500:
                            return "\n".join(matches)
            except OSError:
                pass
        return "\n".join(matches) or "(не найдено)"
    if name == "write_file" and write:
        path.parent.mkdir(parents=True, exist_ok=True)
        old = arguments.get("old_string")
        if old is not None:
            current = path.read_text(errors="replace")
            count = current.count(old)
            if count != 1:
                raise ValueError(f"old_string встречается {count} раз, нужен ровно 1")
            path.write_text(current.replace(old, arguments["content"], 1))
            return f"патч применён: {path.relative_to(root)}"
        path.write_text(arguments["content"])
        return f"записано: {path.relative_to(root)}"
    raise ValueError("инструмент неизвестен или запись запрещена")


def base_commit(repo, base):
    """SHA базы до создания worktree: после коммита имя HEAD указывает уже на наш коммит."""
    return subprocess.check_output(["git", "-C", str(repo), "rev-parse", "--verify", f"{base}^{{commit}}"], text=True).strip()


def worktree_diff(worktree, base_sha):
    """Дифф от зафиксированной базы: `git diff <sha базы> HEAD`, а не `git diff HEAD HEAD`."""
    return subprocess.check_output(["git", "-C", str(worktree), "diff", base_sha, "HEAD"], text=True)


def finalize_worktree(worktree, branch, base_sha, title):
    """Правки исполнителя — коммитом в ветку worktree, рядом файл .diff; возвращает путь диффа.

    Общая финализация успеха и обрыва: после обрыва сделанные правки тоже не теряются.
    """
    subprocess.run(["git", "-C", str(worktree), "add", "-A"], check=True)
    staged = subprocess.run(["git", "-C", str(worktree), "diff", "--cached", "--quiet"])
    if staged.returncode != 0:
        subprocess.run(["git", "-C", str(worktree), "commit", "-m", f"brigadier: {title}"], check=True)
    patch_path = Path(str(worktree) + ".diff")
    patch_path.write_text(worktree_diff(worktree, base_sha))
    return patch_path


def keep_aborted_write(worktree, branch, base_sha, title, last_answer):
    """Обрыв write: правки — коммитом ветки и файлом .diff, последний частичный ответ — рядом.

    Обрыв бывает разный (ошибка хода, сигнал), а сделанные правки терять нельзя. Исходная причина
    обрыва остаётся главной: ошибка финализации только дописывается в stderr и не затирает её.
    """
    if worktree is None or branch is None or base_sha is None:
        return
    try:
        patch_path = finalize_worktree(worktree, branch, base_sha, title)
        print(f"worktree: {worktree}\nветка: {branch}\nдифф: {patch_path}", file=sys.stderr)
    except Exception as error:
        print(f"worktree: финализация после обрыва не удалась: {error}", file=sys.stderr)
    if not last_answer:
        return
    try:
        partial_path = Path(str(worktree) + ".partial.txt")
        partial_path.write_text(last_answer)
        print(f"последний частичный ответ: {partial_path}", file=sys.stderr)
    except OSError as error:
        print(f"последний частичный ответ не сохранён: {error}", file=sys.stderr)


def worktrees_root(profile):
    """Каталог worktree: переменная, затем worktreesDir профиля, затем общий каталог владельца."""
    configured = os.environ.get("BRIGADIER_WORKER_WORKTREES") or (profile or {}).get("worktreesDir")
    path = Path(os.path.expanduser(str(configured))) if configured else Path(DEFAULT_WORKTREES_DIR)
    return canonical(path)


def prepare_worktree(source, base, profile=None):
    stamp = time.strftime("%Y%m%d-%H%M%S")
    base_dir = worktrees_root(profile)
    target = base_dir / f"kimi-{stamp}-{os.getpid()}"
    target.parent.mkdir(parents=True, exist_ok=True)
    branch = f"brigadier/kimi-{stamp}-{os.getpid()}"
    # База фиксируется до создания worktree и до коммита: иначе дифф считается как git diff HEAD HEAD
    base_sha = base_commit(source, base)
    subprocess.run(["git", "-C", str(source), "worktree", "add", "-b", branch, str(target), base_sha], check=True)
    # Возвращаем уже канонический путь: он же становится корнем инструментов и полем dir в журнале
    return canonical(target), branch, base_sha


def format_cost(cost):
    """Стоимость в форме worker.sh: $<costUsd>, а при costKnown=false — «неизвестна»."""
    return "неизвестна" if cost is None else f"${cost:.4f}"


def brief_title(text):
    """Первая непустая строка брифа без «Задача (write):», обрезанная по символам и границе слова."""
    line = ""
    for raw in text.splitlines():
        if raw.strip():
            line = raw.strip()
            break
    if line.startswith(TITLE_PREFIX):
        line = line[len(TITLE_PREFIX):].strip()
    line = " ".join(line.split())
    if len(line) > TITLE_LIMIT:
        cut = line[:TITLE_LIMIT]
        space = cut.rfind(" ")
        if space > 0:
            cut = cut[:space]
        line = cut.rstrip(" ,;:—-")
    return line or "задача исполнителя"


def summary_line(model, effort, tokens_in, tokens_out, cost, seconds):
    """Итоговая строка stdout: токены числами вход/выход, стоимость как в worker.sh."""
    return (
        f"модель: {model}; уровень: {effort}; токены: вход={tokens_in} выход={tokens_out}; "
        f"стоимость: {format_cost(cost)}; секунд: {seconds:.1f}"
    )


def resolve_state_dir(configured):
    """Корень состояния: флаг, env BRIGADIER_WORKER_STATE, иначе ~/.cache/brigadier-worker/state."""
    raw = configured or os.environ.get("BRIGADIER_WORKER_STATE") or str(
        Path.home() / ".cache" / "brigadier-worker" / "state"
    )
    return canonical(Path(os.path.expanduser(str(raw))))


def resume_max_chars():
    """Предел размера контекста при --resume из env, иначе умолчание контракта."""
    try:
        return int(os.environ.get("BRIGADIER_RESUME_MAX_CHARS", str(RESUME_MAX_CHARS_DEFAULT)))
    except (TypeError, ValueError):
        return RESUME_MAX_CHARS_DEFAULT


def ensure_board_outside_root(board, root):
    """Доска не должна совпадать с рабочим каталогом и лежать внутри него."""
    board_canonical, root_canonical = canonical(board), canonical(root)
    try:
        board_canonical.relative_to(root_canonical)
    except ValueError:
        return
    raise ValueError(f"доска не должна лежать внутри рабочего каталога: {board_canonical}")


def run(args):
    source = canonical(args.dir)
    profile = load_profile()
    root = source
    # Id запуска — время и pid, штамп того же вида, что у worker.sh; он же agent_id по умолчанию
    run_id = time.strftime("%Y%m%d-%H%M%S") + f"-{os.getpid()}"
    task_id = getattr(args, "task_id", None)
    resume = bool(getattr(args, "resume", False))
    agent_id = getattr(args, "agent_id", None)
    board = None
    task_dir = meta_path = transcript_path = None
    session_word = "новая"
    branch = base_sha = None
    brief = ""
    messages = None
    saved_transcript = {"text": None}
    allow_recruit = bool(getattr(args, "allow_recruit", False))
    max_recruits = getattr(args, "max_recruits", RECRUIT_DEFAULT_MAX)
    recruit_slots = None

    def save_transcript():
        """Атомарная запись транскрипта (messages) после хода и в finally; секретов не хранит."""
        if transcript_path is None or messages is None:
            return
        text = json.dumps(messages, ensure_ascii=False)
        if text == saved_transcript["text"]:
            return
        atomic_write(transcript_path, text, mode=0o600)
        saved_transcript["text"] = text

    try:
        # Валидация рекрутинга — всегда и до prepare_worktree и до HTTP
        if isinstance(max_recruits, bool) or not isinstance(max_recruits, int) or not (
            1 <= max_recruits <= RECRUIT_MAX_LIMIT
        ):
            raise ValueError(
                f"недопустимый --max-recruits: {max_recruits!r} (нужно целое от 1 до {RECRUIT_MAX_LIMIT})"
            )
        if allow_recruit:
            if args.mode != "read":
                raise ValueError("--allow-recruit разрешён только с --mode read")
            depth_raw = os.environ.get("BRIGADIER_RECRUIT_DEPTH")
            if depth_raw not in (None, "", "0"):
                raise ValueError(
                    "помощники не могут нанимать помощников (BRIGADIER_RECRUIT_DEPTH уже задана)"
                )
        if task_id is not None and not valid_task_id(task_id):
            raise ValueError(f"недопустимый --task-id: {task_id!r}")
        if resume and not task_id:
            raise ValueError("--resume требует --task-id")
        if agent_id is not None and not valid_agent_id(agent_id):
            raise ValueError(f"недопустимый --agent-id: {agent_id!r}")
        if getattr(args, "board", None) is not None:
            board = canonical(Path(os.path.expanduser(str(args.board))))
        if task_id is not None:
            state_dir = resolve_state_dir(getattr(args, "state_dir", None))
            task_dir = state_dir / "tasks" / task_id
            meta_path = task_dir / "meta.json"
            transcript_path = task_dir / "transcript.json"
        meta = None
        if resume:
            if not meta_path.is_file():
                raise ValueError(f"нет meta.json для возобновления: {meta_path}")
            if not transcript_path.is_file():
                raise ValueError(f"нет transcript.json для возобновления: {transcript_path}")
            try:
                meta = json.loads(meta_path.read_text(encoding="utf-8"))
                saved_messages = json.loads(transcript_path.read_text(encoding="utf-8"))
            except (OSError, ValueError) as error:
                raise ValueError(f"файлы сессии не читаются: {error}") from None
            if not isinstance(meta, dict):
                raise ValueError("meta.json невалиден")
            if meta.get("mode") != args.mode:
                raise ValueError(f"режим не совпадает с сессией: {args.mode} != {meta.get('mode')}")
            saved_root = meta.get("root")
            if not saved_root or not Path(saved_root).is_dir():
                raise ValueError(f"рабочий каталог сессии не существует: {saved_root!r}")
            root = canonical(saved_root)
            branch = meta.get("branch") or None
            base_sha = meta.get("base_sha") or None
            if args.mode == "write" and (branch is None or base_sha is None):
                raise ValueError("meta.json неполон для write: нужны branch и base_sha")
            if not isinstance(saved_messages, list) or not saved_messages:
                raise ValueError("transcript.json невалиден")
            size = len(json.dumps(saved_messages, ensure_ascii=False))
            limit = resume_max_chars()
            if size > limit:
                raise ValueError(
                    f"контекст сессии переполнен: {size} символов больше {limit}; "
                    "нужен новый запуск без --resume со сводкой"
                )
            if agent_id is None and valid_agent_id(meta.get("agent_id")):
                agent_id = meta["agent_id"]
            if board is None and meta.get("board"):
                board = canonical(Path(str(meta["board"])))
            session_word = "возобновлена"
            messages_history = saved_messages
        else:
            if args.mode == "write":
                root, branch, base_sha = prepare_worktree(source, args.base, profile)
            else:
                root, branch, base_sha = source, None, None
            root = canonical(root)
            messages_history = None
        if board is None and task_id is not None:
            board = canonical(task_dir / "board")
        if board is not None:
            board = canonical(board)
            # Проверка до создания каталога: отказ не оставляет артефактов внутри рабочего корня
            ensure_board_outside_root(board, root)
            board.mkdir(parents=True, exist_ok=True)
            board = canonical(board)
            ensure_board_outside_root(board, root)
        if agent_id is None:
            agent_id = run_id
        if not valid_agent_id(agent_id):
            raise ValueError(f"недопустимый agent_id: {agent_id!r}")
        brief = sys.stdin.read() if args.brief == "-" else Path(args.brief).read_text()
        key = key_from_store()
        recruit = None
        if allow_recruit:
            # Слоты и брифы помощников — строго ВНЕ worktree, в каталоге состояния
            if task_dir is not None:
                recruit_slots = task_dir / "recruit-slots"
            else:
                recruit_slots = (
                    resolve_state_dir(getattr(args, "state_dir", None))
                    / "recruit-runs" / run_id / "slots"
                )
            recruit = {
                "enabled": True,
                "max_recruits": max_recruits,
                "slots_dir": recruit_slots,
                "depth": 0,
                "effort": args.effort,
                "model": args.model,
                "key": key,
                "agent_id": agent_id,
                "board": board,
            }
        system = build_system(board, agent_id, allow_recruit)
        if resume:
            # messages[0] — свежий system, в конец — дельта-бриф продолжения
            messages = messages_history
            messages[0] = {"role": "system", "content": system}
            messages.append({"role": "user", "content": "Продолжение твоей сессии (Wake), дельта-бриф:\n" + brief})
        else:
            messages = [
                {"role": "system", "content": system},
                {"role": "user", "content": f"Каталог работы: текущий корень.\nРежим: {args.mode}.\nБриф:\n{brief}"},
            ]
        if task_id is not None and not resume:
            task_dir.mkdir(parents=True, exist_ok=True)
            meta_data = {
                "root": str(root),
                "branch": branch or "",
                "base_sha": base_sha or "",
                "board": str(board) if board is not None else "",
                "agent_id": agent_id,
                "mode": args.mode,
            }
            atomic_write(meta_path, json.dumps(meta_data, ensure_ascii=False, indent=2), mode=0o600)
    except BaseException as error:
        # До старта модели: state сессии не меняется, событие не шлём, но квитанция попытки остаётся
        reason = f"снят сигналом {SIGNAL_STATE['number']}" if SIGNAL_STATE["number"] else str(error)
        write_receipt("run", "failed", reason, args.model, source)
        raise
    total = {"prompt_tokens": 0, "completion_tokens": 0, "prompt_cache_hit_tokens": 0, "prompt_cache_miss_tokens": 0}
    usage_seen = False
    started = time.monotonic()
    event("run-started", "--run-id", run_id, "--mode", args.mode, "--model", args.model, "--effort", args.effort, cwd=source)
    verdict = "успех"
    failure = None
    # Последний частичный ответ модели: сохраняется, если запуск оборвётся
    last_answer = ""
    # След обрыва сохранён ровно один раз: успешный итог, except или finally сигнала
    artifacts_kept = False
    try:
        for turn in range(1, MAX_TURNS + 1):
            answer = request(key, args.model, messages, args.effort)
            choice = answer["choices"][0]
            message = choice["message"]
            messages.append(message)
            if message.get("content"):
                last_answer = str(message["content"])
            usage = answer.get("usage") or {}
            if usage:
                usage_seen = True
            for field in total:
                total[field] += usage.get(field, 0)
            calls = message.get("tool_calls") or []
            # Одна строка на ход в stderr: вызывающий видит, что процесс жив; stdout не трогаем
            if calls:
                first = calls[0]["function"]
                try:
                    shown = json.loads(first.get("arguments") or "{}").get("path") or "."
                except ValueError:
                    shown = "?"
                print(f"ход {turn}: {first.get('name')} {shown}", file=sys.stderr, flush=True)
            else:
                print(f"ход {turn}: ответ", file=sys.stderr, flush=True)
            if not calls:
                save_transcript()
                print(message.get("content") or "(пустой ответ)")
                break
            for call in calls:
                name = call["function"]["name"]
                try:
                    arguments = json.loads(call["function"].get("arguments") or "{}")
                    result = call_tool(root, name, arguments, args.mode == "write", board, agent_id, recruit)
                except Exception as error:
                    result = f"ошибка инструмента: {error}"
                messages.append({"role": "tool", "tool_call_id": call["id"], "content": result})
            # Транскрипт сохраняется после каждого хода: обрыв не теряет историю
            save_transcript()
        else:
            raise RuntimeError(f"достигнут предел {MAX_TURNS} ходов")
        if args.mode == "write":
            patch_path = finalize_worktree(root, branch, base_sha, brief_title(brief))
            artifacts_kept = True
            print(f"worktree: {root}\nветка: {branch}\nдифф: {patch_path}")
    except Exception as error:
        verdict = "ошибка"
        failure = str(error)
        # Обрыв write после сделанных правок: worktree финализируется (коммит ветки и .diff),
        # последний частичный ответ сохраняется. Исходная ошибка остаётся главной:
        # ошибка финализации только дописывается рядом и не затирает её.
        if args.mode == "write" and branch is not None and base_sha is not None:
            artifacts_kept = True
            keep_aborted_write(root, branch, base_sha, brief_title(brief), last_answer)
        elif last_answer:
            print(f"последний частичный ответ:\n{last_answer}", file=sys.stderr)
        print(f"worktree сохранён для разбора: {root}", file=sys.stderr)
        event("run-failed", "--run-id", run_id, "--reason", failure or "запуск без итога", cwd=source)
        raise
    finally:
        # Снятие сигналом приходит SystemExit мимо except: сделанные правки всё равно финализируются,
        # а исходная причина обрыва остаётся в квитанции ниже
        if not artifacts_kept and args.mode == "write" and branch is not None and base_sha is not None:
            artifacts_kept = True
            try:
                keep_aborted_write(root, branch, base_sha, brief_title(brief), last_answer)
            except BaseException as artifact_error:
                print(f"worktree: финализация после обрыва не удалась: {artifact_error}", file=sys.stderr)
        # Транскрипт сохраняется и при обрыве/сигнале, чтобы сессию можно было продолжить
        try:
            save_transcript()
        except Exception as transcript_error:
            print(f"транскрипт не записан: {transcript_error}", file=sys.stderr)
        # Снятие сигналом приходит SystemExit мимо except: итог и причину задаёт сигнал
        if SIGNAL_STATE["number"]:
            verdict = "ошибка"
            failure = failure or f"снят сигналом {SIGNAL_STATE['number']}"
        tokens_in = total["prompt_tokens"]
        tokens_out = total["completion_tokens"]
        hit = total["prompt_cache_hit_tokens"]
        miss = total["prompt_cache_miss_tokens"]
        if usage_seen and not miss and not hit:
            miss = tokens_in
        cost = cost_of(profile, args.model, hit, miss, tokens_out) if usage_seen else None
        cheap_model = ((profile.get("tiers") or {}).get("cheap") or {}).get("model")
        recruits_used = recruit_slots_used(recruit_slots) if allow_recruit else 0
        line = {
            "ts": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
            "provider": "deepseek",
            "tier": "cheap" if args.model == cheap_model else "strong",
            "model": args.model, "effort": args.effort, "mode": args.mode,
            "dir": str(root), "tokensIn": tokens_in, "tokensOut": tokens_out,
            "costUsd": None if cost is None else round(cost, 6),
            "costKnown": cost is not None, "costExact": cost is not None, "capUsd": profile.get("maxRunUsd"),
            "claudeCounterUsd": None,
            "seconds": int(time.monotonic() - started), "verdict": verdict, "partial": verdict != "успех",
            "readLoop": False, "ownerApproved": False,
        }
        if allow_recruit:
            line["recruitsUsed"] = recruits_used
        if task_id is not None:
            line["taskId"] = task_id
            line["resumed"] = resume
        write_log(profile, log_file(profile), line)
        write_receipt("run", "ok" if verdict == "успех" else "failed", failure, args.model, source)
        if verdict == "успех":
            if line["costUsd"] is not None:
                event("run-finished", "--run-id", run_id, "--model", args.model, "--effort", args.effort, "--cost", str(line["costUsd"]), cwd=source)
            else:
                event("run-finished", "--run-id", run_id, "--model", args.model, "--effort", args.effort, cwd=source)
        # Строки SMAT рядом с итогом: task-id/session и путь активной доски
        if task_id is not None:
            print(f"task-id: {task_id}; session: {task_id} ({session_word})")
        if board is not None:
            print(f"board: {board}")
        if allow_recruit:
            print(f"рекруты: использовано {recruits_used} из {max_recruits}")
        # Итоговая строка: стоимость в форме worker.sh, токены числами вход/выход
        print(summary_line(args.model, args.effort, tokens_in, tokens_out, line["costUsd"], time.monotonic() - started))


class WorkerArgumentParser(argparse.ArgumentParser):
    """Ошибки разбора — в stderr по-русски и с подсказкой, как открыть справку."""

    def error(self, message):
        self.print_usage(sys.stderr)
        print(f"ошибка: {message}", file=sys.stderr)
        print("справка: kimi_worker.py help (или kimi_worker.py --help)", file=sys.stderr)
        raise SystemExit(2)


def build_parser():
    """Единственный источник справки: команды, флаги, значения по умолчанию и допустимые значения."""
    commands_help = "\n".join(f"  {name:<7} {text}" for name, text in COMMANDS.items())
    parser = WorkerArgumentParser(
        prog="kimi_worker.py",
        description=(
            "Внешний исполнитель DeepSeek для Kimi-бригадира: прямой OpenAI-совместимый API, "
            "модель работает инструментами в переданном каталоге."
        ),
        epilog=(
            "Команды:\n"
            f"{commands_help}\n"
            "\n"
            "Примеры:\n"
            "  kimi_worker.py check\n"
            "  kimi_worker.py run --mode write --dir ~/src/project < brief.md\n"
            "\n"
            "Справка: kimi_worker.py help — то же, что kimi_worker.py --help."
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
        add_help=False,
    )
    parser.add_argument(
        "command",
        choices=list(COMMANDS),
        help="команда; перечень и смысл — в разделе «Команды» ниже",
    )
    parser.add_argument(
        "-h", "--help", action="help", help="показать эту справку и выйти"
    )
    parser.add_argument(
        "--dir", default=".", help="каталог работы (по умолчанию: текущий каталог «.»)"
    )
    parser.add_argument(
        "--base", default="HEAD", help="база worktree для режима write (по умолчанию: HEAD)"
    )
    parser.add_argument(
        "--brief", default="-", help="файл брифа; «-» — читать бриф из stdin (по умолчанию: -)"
    )
    parser.add_argument(
        "--mode",
        choices=["read", "write"],
        default="read",
        help=(
            "режим работы: read — только чтение, write — правки в отдельном worktree "
            "(допустимо: read|write; по умолчанию: read)"
        ),
    )
    parser.add_argument(
        "--model",
        default=DEFAULT_MODEL,
        help=f"модель DeepSeek (по умолчанию: {DEFAULT_MODEL})",
    )
    parser.add_argument(
        "--effort",
        choices=["low", "high", "max"],
        default="high",
        help=(
            "усилие рассуждения reasoning_effort "
            "(допустимо: low|high|max; по умолчанию: high)"
        ),
    )
    parser.add_argument(
        "--task-id",
        default=None,
        help="идентификатор задачи для сессии и доски (метка [A-Za-z0-9][A-Za-z0-9._-]{0,63} без «..»)",
    )
    parser.add_argument(
        "--state-dir",
        default=None,
        help="корень состояния сессий; по умолчанию env BRIGADIER_WORKER_STATE или ~/.cache/brigadier-worker/state",
    )
    parser.add_argument(
        "--agent-id",
        default=None,
        help="авторская область на доске (метка [A-Za-z0-9_-]{1,40} без «__»; по умолчанию run_id)",
    )
    parser.add_argument(
        "--board",
        default=None,
        help="каталог общей доски; по умолчанию <task_dir>/board при --task-id, без него доска выключена",
    )
    parser.add_argument(
        "--resume",
        action="store_true",
        help="продолжить сессию --task-id из сохранённых meta.json и transcript.json",
    )
    parser.add_argument(
        "--allow-recruit",
        action="store_true",
        help=(
            "разрешить нанимать read-only помощников-разведчиков (только с --mode read; "
            "env BRIGADIER_RECRUIT_DEPTH не задана или 0)"
        ),
    )
    parser.add_argument(
        "--max-recruits",
        type=int,
        default=RECRUIT_DEFAULT_MAX,
        help=(
            f"максимум помощников-разведчиков за задачу/запуск, целое от 1 до {RECRUIT_MAX_LIMIT} "
            f"(по умолчанию: {RECRUIT_DEFAULT_MAX})"
        ),
    )
    return parser


def main():
    parser = build_parser()
    args = parser.parse_args()
    # Команда help: тот же текст, что у --help, код 0, и ничего не запускается
    if args.command == "help":
        sys.stdout.write(parser.format_help())
        return
    SIGNAL_STATE["number"] = None
    try:
        signal.signal(signal.SIGTERM, on_signal)
    except (ValueError, OSError):
        # Не главный поток: штатный SIGTERM убьёт процесс без finally, квитанции не будет
        pass
    if args.command == "check":
        verdict, reason = "failed", None
        try:
            # Короткий именованный тайм-аут проверки: длинный тайм-аут хода run здесь не годится
            answer = request(
                key_from_store(),
                args.model,
                [{"role": "user", "content": "Ответь: ok"}],
                "low",
                timeout=CHECK_TIMEOUT_SEC,
            )
        except Exception as error:
            reason = str(error)
            event("check-failed", "--reason", reason, cwd=args.dir)
            raise
        else:
            verdict = "ok"
            event("check-ok", cwd=args.dir)
            print(f"DeepSeek Kimi worker: {answer['choices'][0]['message'].get('content', 'ok')}")
        finally:
            if SIGNAL_STATE["number"]:
                verdict = "failed"
                reason = reason or f"снят сигналом {SIGNAL_STATE['number']}"
            write_receipt("check", verdict, reason, args.model, args.dir)
    else:
        run(args)


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print(f"ошибка: {error}", file=sys.stderr)
        sys.exit(1)
