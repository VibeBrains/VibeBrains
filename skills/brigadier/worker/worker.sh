#!/usr/bin/env bash
# Внешний исполнитель бригадира: отдельный неинтерактивный `claude -p`, у которого только в его процессе
# подменён сервер на Anthropic-совместимый API провайдера
# Главная сессия остаётся на своей подписке: переменные подмены живут только в дочернем процессе
#
# Команды:
#   worker.sh set-key <провайдер> — положить ключ провайдера в связку
#   worker.sh import-key <провайдер> [--from-file <путь> | --from-legacy] — перенести готовый ключ из файла, окружения или прежней записи
#   worker.sh check [провайдер] — проверить, что ключ на месте и API отвечает
#   worker.sh watch [путь к журналу хода] — печатать ход исполнителя вживую
#   worker.sh run --provider <имя> --tier cheap|strong --effort <уровень> --mode read|write --dir <путь> --brief <файл или -> [--base <ref>] [--budget <usd>] [--bash-allow "<шаблон>"]… [--allow-main-tree] [--owner-approved] [--task-id <id>] [--state-dir <dir>] [--agent-id <slug>] [--board <dir>] [--resume] [--allow-recruit] [--max-recruits <N>] — запустить исполнителя на брифе
#   worker.sh scout --dir <репозиторий> --task "<задание>" [--focus "<пути>"] [--effort low|high] — read-only помощник-разведчик для родительского run --allow-recruit
#   worker.sh gates --dir <worktree> [--target-dir <путь>] -- <команда гейтов…> — прогнать гейты и записать отпечаток дерева
#   worker.sh merge --dir <основное дерево> --branch <ветка> — влить ветку, только если отпечаток совпал
#
# Потолок цены запуска — maxRunUsd профиля; --budget переопределяет его вручную
# strong — только с --owner-approved: без него скрипт отказывает до любого запуска
# write в основном дереве git: скрипт сам создаёт worktree и ветку brigadier/<время> от --base (по умолчанию HEAD)
# --target-dir у run и gates сильнее общего кэша Cargo; выключатель кэша — BRIGADIER_WORKER_CARGO_TARGET=off
# --task-id: сессия claude и доска задачи сохраняются в <state-dir>/tasks/<id>/meta.json; --resume продолжает ту же сессию в сохранённом каталоге без нового worktree
# --state-dir: корень состояния (умолчание BRIGADIER_WORKER_STATE или ~/.cache/brigadier-worker/state), всегда вне рабочего дерева
# --board: каталог общей доски (умолчание <каталог задачи>/board), не может лежать внутри рабочего каталога; --agent-id: имя исполнителя на доске (умолчание штамп запуска)
# --allow-recruit: ограниченный саморекрутинг read-only помощников через подкоманду scout (Bash) только в --mode read; --max-recruits <N>: лимит помощников от 1 до 3 (умолчание 2)
# scout: вызывается моделью-исполнителем через Bash внутри run --allow-recruit; лимит — атомарные слоты, глубина — не больше одного уровня
# Глубина рекрутинга — переменная BRIGADIER_RECRUIT_DEPTH: при --allow-recruit она должна быть пустой или "0", иначе отказ до запуска
#
# Ключ в аргументы командной строки не попадает никогда: ни в свои, ни в чужие процессы

set -u

# Хранилища ключей адресуют запись по аккаунту; в обрезанном окружении (без USER) чтение ключа молча пустое
USER="${USER:-$(id -un 2>/dev/null || printf '%s' "${HOME##*/}")}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
USER_PROVIDERS_DIR="${BRIGADIER_WORKER_PROVIDERS:-$HOME/.config/brigadier-worker/providers}"
# Журнал: переменная окружения BRIGADIER_WORKER_LOG, затем logFile профиля, затем этот путь
DEFAULT_LOG_FILE="${XDG_CACHE_HOME:-$HOME/.cache}/brigadier-worker/runs.jsonl"
CHECK_TIMEOUT_SEC=30
CHECK_MAX_TOKENS=64
PRICES_STALE_DAYS=30
# Повторы одного HTTP-запроса check: временный сбой сети и временный HTTP-код повторяются ограниченно.
# Именованные настройки профиля (retry.attempts, retry.baseDelaySec, retry.maxDelaySec) сильнее умолчаний;
# умолчания безопасные: не больше трёх повторов и короткие паузы. Обычный успешный запрос не меняется.
DEFAULT_RETRY_ATTEMPTS=4
DEFAULT_RETRY_BASE_DELAY_SEC=2
DEFAULT_RETRY_MAX_DELAY_SEC=30
# Жёсткий предел повторов: бесконечный цикл запрещён даже с щедрым профилем
RETRY_ATTEMPTS_LIMIT=10
# Знаков на токен для оценки выхода по тексту потока (usage в потоке отдаёт output_tokens=0); берётся с запасом вниз
CHARS_PER_TOKEN=2.5
# Вход в токенах без единого вызова записи (Edit/Write/MultiEdit) выше порога — признак чтения по кругу
READ_LOOP_INPUT_TOKENS=2000000
# Секунд между SIGTERM и SIGKILL при обрыве по потолку
KILL_GRACE_SEC=5
# Секунд без единого события usage: провайдер мог списать деньги, а счёт по потоку не идёт — дальше ждать нечего
NO_USAGE_SEC=180
CLAUDE_BIN="${BRIGADIER_WORKER_CLAUDE:-claude}"
DEFAULT_ENV_FILE="${BRIGADIER_WORKER_ENV_FILE:-$HOME/.vibe/.env}"
# Прежнее имя записей хранилища (до переименования навыка): префикс сервиса меняется, остальное то же
LEGACY_SERVICE_PREFIX="brigadir-"
CURRENT_SERVICE_PREFIX="brigadier-"

# Чтение и поиск, без записи и без сети
READ_ALLOWED='Read,Grep,Glob,Bash(ls *),Bash(pwd),Bash(wc *),Bash(rg *),Bash(grep *),Bash(git status*),Bash(git log*),Bash(git diff*),Bash(git show*),Bash(git ls-files*),Bash(git blame*)'
READ_DENIED='Edit,Write,NotebookEdit,WebFetch,WebSearch,Agent,Task'
# Запись только файловыми инструментами в каталоге запуска; коммитит и пушит бригадир
WRITE_ALLOWED="$READ_ALLOWED,Edit,Write"
WRITE_DENIED='NotebookEdit,WebFetch,WebSearch,Agent,Task,Bash(git commit*),Bash(git push*),Bash(git reset*),Bash(git checkout*),Bash(git clean*),Bash(git rebase*),Bash(git merge*),Bash(rm *)'

# Каталог временных worktree режима write; ветка исполнителя — BRANCH_PREFIX/<время>
# На машине владельца копии лежат в /Volumes/Storage/Caches/brigadier/worktrees: путь приходит полем
# worktreesDir личной копии профиля (в поставляемом профиле поля нет). Умолчание ниже — временный
# каталог, чтобы набор не привязывался к чужому диску.
WORKTREES_ROOT="${BRIGADIER_WORKER_WORKTREES:-${TMPDIR:-/tmp}/brigadier-worktrees}"
BRANCH_PREFIX="brigadier"

# Добавка к системному промпту: без CLAUDE.md исполнитель не знает, кто он
WORKER_PROMPT='Ты внешний исполнитель: делай задачу из брифа сам, никому её не передавай и субагентов не запускай. Не коммить и не пушь. В конце дай короткий итог: что сделано, что проверено, что не удалось.'

# Событие состояния сессии в движке VibeMemory: тихо и необязательно, у самого исполнителя не срабатывает
brigadier_event() {
  [ "${BRIGADIER_WORKER:-}" = "1" ] && return 0
  command -v vibememory >/dev/null 2>&1 && vibememory brigadier event "$@" >/dev/null 2>&1 || true
}

# Фаза до итога: check — падение через die сообщает check-failed;
# run с BRIGADIER_RUN_ID — модель запущена, падение сообщает run-failed
BRIGADIER_PHASE=""
BRIGADIER_RUN_ID=""

# Квитанция запуска: независимый след в ${VIBEMEMORY_DIR:-$HOME/.vibememory}/brigadier-receipts.jsonl.
# Пишется на выходе (trap EXIT) при любом исходе check/run; ошибка записи worker не валит.
RECEIPT_KIND=""
RECEIPT_VERDICT="failed"
RECEIPT_REASON=""
RECEIPT_MODEL=""
RECEIPT_CWD=""

canonical_dir() {
  (cd "${1:-.}" 2>/dev/null && pwd -P) || pwd -P
}

# Годность идентификатора задачи: латиница, цифры, точка, дефис, подчёркивание; без «..»
valid_task_id() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || return 1
  case "$1" in *..*) return 1 ;; esac
  return 0
}

# Годность имени исполнителя на доске: латиница, цифры, дефис, подчёркивание; без разделителя «__»
valid_agent_id() {
  [[ "$1" =~ ^[A-Za-z0-9_-]{1,40}$ ]] || return 1
  case "$1" in *__*) return 1 ;; esac
  return 0
}

# Канонический путь даже для ещё не созданного каталога: realpath раскрывает существующую часть и ссылки
path_real() {
  python3 -I -c 'import os, sys; sys.stdout.write(os.path.realpath(os.path.expanduser(sys.argv[1])))' "$1"
}

# Путь доски совпадает с рабочим корнем или лежит внутри него
board_within() {
  local b root
  b="$(path_real "$1")"
  root="$(path_real "$2")"
  [ -n "$b" ] && [ -n "$root" ] || return 1
  [ "$b" = "$root" ] && return 0
  case "$b/" in
    "${root%/}"/*) return 0 ;;
  esac
  return 1
}

# Поле из meta.json сессии; пусто, если файла нет или поле не задано
meta_get() {
  python3 -I -c '
import json, sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except (OSError, ValueError):
    sys.exit(0)
value = data.get(sys.argv[2]) if isinstance(data, dict) else None
if isinstance(value, str):
    sys.stdout.write(value)
elif value is not None:
    sys.stdout.write(str(value))
' "$1" "$2"
}

# Годность meta.json для Wake: есть session_id и существующий workdir
meta_valid() {
  python3 -I -c '
import json, os, sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except (OSError, ValueError):
    sys.exit(1)
if not isinstance(data, dict):
    sys.exit(1)
sid = data.get("session_id")
workdir = data.get("workdir")
if not isinstance(sid, str) or not sid.strip():
    sys.exit(1)
if not isinstance(workdir, str) or not os.path.isdir(workdir):
    sys.exit(1)
sys.exit(0)
' "$1"
}

# Запись meta.json задачи атомарно и только владельцу: session_id, workdir, branch, base_ref, board, agent_id
meta_write() {
  python3 -I -c '
import json, os, sys
path = sys.argv[1]
data = {
    "session_id": sys.argv[2],
    "workdir": sys.argv[3],
    "branch": sys.argv[4],
    "base_ref": sys.argv[5],
    "board": sys.argv[6],
    "agent_id": sys.argv[7],
}
os.makedirs(os.path.dirname(path), exist_ok=True)
tmp = path + ".tmp"
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump(data, f, ensure_ascii=False, indent=2)
os.chmod(tmp, 0o600)
os.replace(tmp, path)
' "$1" "$2" "$3" "$4" "$5" "$6" "$7"
}

# --- Общий кэш сборки Cargo ---
# Исполнитель работает в своей копии worktree, и без общего CARGO_TARGET_DIR каждая копия заново качает
# и собирает те же зависимости. Кэш общий для всех worktree одного git-common-dir и одного Cargo workspace;
# разные репозитории и разные workspace внутри репозитория получают разные каталоги.
CARGO_CACHE_PATH=""
CARGO_CACHE_TOKEN=""
CARGO_CACHE_NOTE=""
cargo_config_hit=""

# Корень Cargo workspace подъёмом от каталога до корня рабочего дерева git
# Печатает "<корень worktree>\t<относительный путь>"; код 1 — Cargo.toml нет, поведение прежнее
cargo_workspace() {
  local dir="$1" top cur
  top="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null)" || return 1
  top="$(cd "$top" 2>/dev/null && pwd -P)" || return 1
  cur="$(cd "$dir" 2>/dev/null && pwd -P)" || return 1
  while : ; do
    case "$cur" in
      "$top")
        [ -f "$top/Cargo.toml" ] || return 1
        printf '%s\t.\n' "$top"
        return 0
        ;;
      "$top"/*)
        if [ -f "$cur/Cargo.toml" ]; then
          printf '%s\t%s\n' "$top" "${cur#"$top"/}"
          return 0
        fi
        ;;
      *) return 1 ;;
    esac
    case "$cur" in
      */*) cur="${cur%/*}" ;;
      *) return 1 ;;
    esac
    [ -n "$cur" ] || cur="/"
  done
}

# Первые 12 hex от sha256 строки: python3, затем shasum, затем sha256sum; код 1 — инструмента нет
sha256_12() {
  local text="$1" hex=""
  if command -v python3 >/dev/null 2>&1; then
    hex="$(printf '%s' "$text" | python3 -I -c 'import hashlib,sys; sys.stdout.write(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())' 2>/dev/null || true)"
  fi
  if [ -z "$hex" ] && command -v shasum >/dev/null 2>&1; then
    hex="$(printf '%s' "$text" | shasum -a 256 2>/dev/null | awk '{print $1}')"
  fi
  if [ -z "$hex" ] && command -v sha256sum >/dev/null 2>&1; then
    hex="$(printf '%s' "$text" | sha256sum 2>/dev/null | awk '{print $1}')"
  fi
  [ "${#hex}" -ge 12 ] || return 1
  printf '%s\n' "${hex:0:12}"
}

# Свой build.target-dir в конфиге Cargo: .cargo/config.toml или .cargo/config от каталога вверх плюс конфиг CARGO_HOME
# Код 0 — задан, путь файла в cargo_config_hit: такой каталог сборки не перекрываем
cargo_config_target_dir() {
  local dir="$1" cur top f home="${CARGO_HOME:-${HOME:-}/.cargo}"
  top="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null)" || top="$dir"
  top="$(cd "$top" 2>/dev/null && pwd -P)" || top="$dir"
  cur="$(cd "$dir" 2>/dev/null && pwd -P)" || cur="$dir"
  while : ; do
    for f in "$cur/.cargo/config.toml" "$cur/.cargo/config"; do
      if [ -f "$f" ] && grep -Eq '^[[:space:]]*target-dir[[:space:]]*=' "$f" 2>/dev/null; then
        cargo_config_hit="$f"
        return 0
      fi
    done
    [ "$cur" != "$top" ] || break
    case "$cur" in
      */*) cur="${cur%/*}" ;;
      *) break ;;
    esac
    [ -n "$cur" ] || cur="/"
  done
  if [ -n "$home" ]; then
    for f in "$home/config.toml" "$home/config"; do
      if [ -f "$f" ] && grep -Eq '^[[:space:]]*target-dir[[:space:]]*=' "$f" 2>/dev/null; then
        cargo_config_hit="$f"
        return 0
      fi
    done
  fi
  return 1
}

# Выбор CARGO_TARGET_DIR для запускаемого процесса; аргументы: каталог, путь из --target-dir, задан ли
# CARGO_TARGET_DIR в extraEnv профиля (0/1)
# Результат в CARGO_CACHE_PATH (пусто — не задаём), CARGO_CACHE_TOKEN (короткая причина для квитанции)
# и CARGO_CACHE_NOTE (причина человеку). Порядок от сильного к слабому: --target-dir, выключатель
# BRIGADIER_WORKER_CARGO_TARGET=off|none, его значение-путь, уже заданный CARGO_TARGET_DIR, собственный
# build.target-dir конфига Cargo, затем автоматический общий кэш
cargo_cache_plan() {
  local dir="$1" arg_dir="${2:-}" extra_env="${3:-0}" ws top rel common repo root key
  CARGO_CACHE_PATH=""
  CARGO_CACHE_TOKEN=""
  CARGO_CACHE_NOTE=""
  if [ -n "$arg_dir" ]; then
    CARGO_CACHE_PATH="$arg_dir"
    CARGO_CACHE_TOKEN="arg"
    CARGO_CACHE_NOTE="путь из --target-dir"
    return 0
  fi
  case "$(printf '%s' "${BRIGADIER_WORKER_CARGO_TARGET:-}" | tr '[:upper:]' '[:lower:]')" in
    "")
      ;;
    off | none | no | 0)
      CARGO_CACHE_TOKEN="off"
      CARGO_CACHE_NOTE="выключен: BRIGADIER_WORKER_CARGO_TARGET=$BRIGADIER_WORKER_CARGO_TARGET"
      return 0
      ;;
    *)
      CARGO_CACHE_PATH="$BRIGADIER_WORKER_CARGO_TARGET"
      CARGO_CACHE_TOKEN="path"
      CARGO_CACHE_NOTE="путь из BRIGADIER_WORKER_CARGO_TARGET"
      return 0
      ;;
  esac
  if [ -n "${CARGO_TARGET_DIR:-}" ]; then
    CARGO_CACHE_TOKEN="env"
    CARGO_CACHE_NOTE="не трогаю: CARGO_TARGET_DIR уже задан окружением ($CARGO_TARGET_DIR)"
    return 0
  fi
  if cargo_config_target_dir "$dir"; then
    CARGO_CACHE_TOKEN="config"
    CARGO_CACHE_NOTE="не трогаю: build.target-dir задан конфигом Cargo ($cargo_config_hit)"
    return 0
  fi
  if [ "$extra_env" = "1" ]; then
    CARGO_CACHE_TOKEN="extraenv"
    CARGO_CACHE_NOTE="не трогаю: CARGO_TARGET_DIR задан extraEnv профиля"
    return 0
  fi
  if ! ws="$(cargo_workspace "$dir")"; then
    CARGO_CACHE_TOKEN="nocargo"
    CARGO_CACHE_NOTE="нет: Cargo workspace от $dir до корня worktree не найден"
    return 0
  fi
  top="${ws%%$'\t'*}"
  rel="${ws#*$'\t'}"
  common="$(git -C "$dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || common=""
  [ -n "$common" ] || common="$top"
  common="$(cd "$common" 2>/dev/null && pwd -P)" || common="$top"
  if ! key="$(sha256_12 "$common"$'\n'"$rel")"; then
    CARGO_CACHE_TOKEN="nohash"
    CARGO_CACHE_NOTE="нет: нечем посчитать sha256 ключа кэша (нет python3, shasum и sha256sum)"
    return 0
  fi
  repo="$(basename "$(dirname "$common")")"
  [ "$(basename "$common")" = ".git" ] || repo="$(basename "$common")"
  repo="$(printf '%s' "$repo" | sed 's/[^A-Za-z0-9._-]/_/g')"
  [ -n "$repo" ] || repo="repo"
  root="${BRIGADIER_WORKER_CARGO_TARGETS:-$(dirname "$WORKTREES_ROOT")/targets}"
  if ! mkdir -p "$root" 2>/dev/null; then
    CARGO_CACHE_TOKEN="nomkdir"
    CARGO_CACHE_NOTE="нет: не создать каталог кэша $root"
    return 0
  fi
  CARGO_CACHE_PATH="$root/$repo-$key"
  CARGO_CACHE_TOKEN="cache"
  CARGO_CACHE_NOTE="общий кэш worktree ($common + $rel)"
  return 0
}

# Строка о каталоге сборки в stderr: выбранный путь или причина пропуска
cargo_cache_print() {
  if [ -n "$CARGO_CACHE_PATH" ]; then
    printf 'cargo cache: %s (%s)\n' "$CARGO_CACHE_PATH" "$CARGO_CACHE_NOTE" >&2
  else
    printf 'cargo cache: не задан — %s\n' "${CARGO_CACHE_NOTE:-нет причины}" >&2
  fi
}

# Значение для квитанции гейтов: путь или короткая причина
cargo_cache_receipt() {
  if [ -n "$CARGO_CACHE_PATH" ]; then
    printf '%s' "$CARGO_CACHE_PATH"
  else
    printf '%s' "${CARGO_CACHE_TOKEN:-none}"
  fi
}

receipt_begin() {
  RECEIPT_KIND="$1"
  RECEIPT_CWD="$2"
  RECEIPT_MODEL="${3:-}"
  RECEIPT_VERDICT="failed"
  RECEIPT_REASON=""
}

receipt_note() {
  [ -n "${RECEIPT_KIND:-}" ] || return 0
  RECEIPT_REASON="$*"
}

receipt_ok() {
  [ -n "${RECEIPT_KIND:-}" ] || return 0
  RECEIPT_VERDICT="ok"
  RECEIPT_REASON=""
}

# Одна строка на попытку; кривой каталог или диск не должны прервать worker
receipt_write() {
  local kind="${RECEIPT_KIND:-}" file
  [ -n "$kind" ] || return 0
  RECEIPT_KIND=""
  command -v python3 >/dev/null 2>&1 || return 0
  file="${VIBEMEMORY_DIR:-$HOME/.vibememory}/brigadier-receipts.jsonl"
  python3 -I - "$kind" "$RECEIPT_VERDICT" "$RECEIPT_REASON" "$RECEIPT_MODEL" "$RECEIPT_CWD" "$file" "$$" <<'PY' 2>/dev/null || true
import json, os, sys, time
kind, verdict, reason, model, cwd, path, pid = sys.argv[1:8]
line = {
    "ts": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "cwd": os.path.realpath(cwd or os.getcwd()),
    "kind": kind,
    "verdict": verdict,
    "reason": reason or None,
    "model": model or None,
    "pid": int(pid),
}
try:
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    with open(path, "a", encoding="utf-8") as handle:
        handle.write(json.dumps(line, ensure_ascii=False) + "\n")
except Exception:
    pass
PY
}

receipt_on_exit() {
  local rc=$?
  trap - EXIT
  receipt_write
  exit "$rc"
}

receipt_signal() {
  local sig="$1"
  receipt_note "прерван сигналом $sig"
  trap - INT TERM
  exit "$((128 + sig))"
}

die() {
  receipt_note "$*"
  case "${BRIGADIER_PHASE:-}" in
    check)
      BRIGADIER_PHASE=""
      brigadier_event check-failed --reason "$*"
      ;;
    run)
      BRIGADIER_PHASE=""
      [ -n "${BRIGADIER_RUN_ID:-}" ] &&
        brigadier_event run-failed --run-id "$BRIGADIER_RUN_ID" --reason "$*"
      ;;
  esac
  printf 'ошибка: %s\n' "$*" >&2; exit 1
}

# Итог запуска в движке: успех — run-finished со стоимостью, иначе run-failed с причиной
# Сторона итога — файл JSON, который пишет emit_report рядом с обычным отчётом
run_event_outcome() {
  local event_file="$1" run_id="$2" model="$3" effort="$4" verdict="" cost=""
  if [ -f "$event_file" ]; then
    verdict="$(python3 -I -c '
import json, sys
try:
    print(json.load(open(sys.argv[1], encoding="utf-8")).get("verdict") or "")
except Exception:
    pass
' "$event_file" 2>/dev/null || true)"
    cost="$(python3 -I -c '
import json, sys
try:
    value = json.load(open(sys.argv[1], encoding="utf-8")).get("costUsd")
    print("" if value is None else value)
except Exception:
    pass
' "$event_file" 2>/dev/null || true)"
  fi
  if [ "$verdict" = "успех" ]; then
    if [ -n "$cost" ]; then
      brigadier_event run-finished --run-id "$run_id" --model "$model" --effort "$effort" --cost "$cost"
    else
      brigadier_event run-finished --run-id "$run_id" --model "$model" --effort "$effort"
    fi
  else
    brigadier_event run-failed --run-id "$run_id" --reason "${verdict:-запуск завершился без итога}"
  fi
  if [ "$verdict" = "успех" ]; then
    receipt_ok
  else
    receipt_note "${verdict:-запуск завершился без итога}"
  fi
  BRIGADIER_PHASE=""
  rm -f "$event_file"
}

# Справка — шапка файла: строки с # от второй до первой строки без #
print_header() {
  awk 'NR > 1 { if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"
}

# Подвал одинаков у всех инструментов навыка; в шапку не входит, чтобы не повторяться
show_help() {
  print_header
  printf '\n'
  cat <<'EOF'
Соседние инструменты навыка:
  worker.sh      — исполнитель через claude -p на стороне провайдера: check, run, gates, merge, set-key, import-key, watch
  kimi_worker.py — исполнитель без Claude Code: прямой API DeepSeek (check, run --mode read|write)
  heavy          — очередь на тяжёлое: одна задача за раз (run, status)
  zcode_key.sh   — свой ключ DeepSeek для сессий ZCode на заданных моделях (set, check, current, remove, hook)
  worker.ps1     — то же, что worker.sh, для Windows
EOF
}

usage() {
  print_header >&2
  exit 1
}

need_python() { command -v python3 >/dev/null 2>&1 || die "нужен python3 (разбор JSON)"; }

# Значение из профиля по пути через точку; список выводится через запятую
prof_get() {
  python3 -I -c '
import json, sys
node = json.load(open(sys.argv[1], encoding="utf-8"))
for part in sys.argv[2].split("."):
    if not isinstance(node, dict) or part not in node:
        sys.exit(3)
    node = node[part]
if isinstance(node, list):
    print(",".join(str(x) for x in node))
elif isinstance(node, dict):
    for k, v in node.items():
        print("%s=%s" % (k, v))
else:
    print(node)
' "$1" "$2"
}

# Есть ли в профиле цены модели (имя модели может содержать точку, поэтому не через prof_get)
has_price() {
  python3 -I -c '
import json, sys
try:
    p = json.load(open(sys.argv[1], encoding="utf-8"))["prices"][sys.argv[2]]
    sys.exit(0 if all(k in p for k in ("inputMiss", "inputHit", "output")) else 1)
except (OSError, ValueError, KeyError, TypeError):
    sys.exit(1)
' "$1" "$2"
}

valid_provider() { [[ "$1" =~ ^[a-z0-9][a-z0-9-]*$ ]]; }

# Профиль: сначала пользовательский каталог, потом поставляемый с навыком
find_profile() {
  valid_provider "$1" || die "имя провайдера: строчные латинские буквы, цифры и дефис"
  if [ -f "$USER_PROVIDERS_DIR/$1.json" ]; then
    printf '%s\n' "$USER_PROVIDERS_DIR/$1.json"
  elif [ -f "$SCRIPT_DIR/providers/$1.json" ]; then
    printf '%s\n' "$SCRIPT_DIR/providers/$1.json"
  else
    die "нет профиля провайдера «$1» (искал в $USER_PROVIDERS_DIR и $SCRIPT_DIR/providers)"
  fi
}

# Каталог журналов хода: переменная сильнее, затем liveDir профиля, затем соседний с каталогом worktree
# Пустой профиль допустим: тогда остаются переменная и тот же запасной путь
live_dir() {
  local profile="${1:-}" live="" wt="$WORKTREES_ROOT" pwt
  if [ -n "${BRIGADIER_WORKER_LIVE:-}" ]; then printf '%s\n' "$BRIGADIER_WORKER_LIVE"; return 0; fi
  if [ -n "$profile" ] && [ -f "$profile" ]; then
    live="$(prof_get "$profile" liveDir 2>/dev/null || true)"
    case "$live" in \~/*) live="$HOME/${live#\~/}" ;; esac
    if [ -z "${BRIGADIER_WORKER_WORKTREES:-}" ]; then
      pwt="$(prof_get "$profile" worktreesDir 2>/dev/null || true)"
      case "$pwt" in \~/*) pwt="$HOME/${pwt#\~/}" ;; esac
      if [ -n "$pwt" ]; then wt="$pwt"; fi
    fi
  fi
  printf '%s\n' "${live:-$(dirname "$wt")/live}"
}

# Уборка журналов хода старше недели: только в своём каталоге, не в корне и не в домашнем
clean_live_dir() {
  local root="$1"
  [ -n "$root" ] || return 0
  # macOS не различает регистр: /VolumES — тот же /Volumes, поэтому сравнение по нижнему регистру
  local low home_low
  low="$(printf '%s' "${root%/}" | tr '[:upper:]' '[:lower:]')"
  home_low="$(printf '%s' "${HOME%/}" | tr '[:upper:]' '[:lower:]')"
  case "$low" in
    "" | "$home_low") return 0 ;;
    /volumes/* | /mnt/*)
      case "${low#/*/}" in */*) ;; *) return 0 ;; esac
      ;;
  esac
  [ -d "$root" ] || return 0
  find "$root" -maxdepth 1 -name '2*-*.log' -mtime +7 -delete 2>/dev/null || true
}

# Значение записи из хранилища секретов ОС; пусто, если записи нет
read_store() {
  local service="$1" value=""
  case "$(uname -s)" in
    Darwin) value="$(security find-generic-password -s "$service" -a "$USER" -w 2>/dev/null || true)" ;;
    Linux)
      if command -v secret-tool >/dev/null 2>&1; then
        value="$(secret-tool lookup service "$service" account "$USER" 2>/dev/null || true)"
      fi
      ;;
  esac
  printf '%s' "$value"
}

# Ключ: переменная окружения, затем хранилище секретов ОС
# Значение печатается только в stdout подстановки, в аргументы оно не попадает
read_key() {
  local profile="$1" service env_name key
  service="$(prof_get "$profile" secret.service)" || die "в профиле нет secret.service"
  env_name="$(prof_get "$profile" secret.env)" || die "в профиле нет secret.env"
  key="${!env_name:-}"
  if [ -z "$key" ]; then key="$(read_store "$service")"; fi
  printf '%s' "$key"
}

# Имя записи по прежней схеме; совпадает с текущим, если сервис профиля не по схеме навыка
legacy_service() {
  local service="$1"
  case "$service" in
    "$CURRENT_SERVICE_PREFIX"*) printf '%s%s' "$LEGACY_SERVICE_PREFIX" "${service#"$CURRENT_SERVICE_PREFIX"}" ;;
    *) printf '%s' "$service" ;;
  esac
}

# Есть ли ключ под прежним именем: тогда он молча не читается, а владельцу говорится про import-key
# Код 0 и подсказка в stderr — найден; код 1 — нет
legacy_key_hint() {
  local profile="$1" provider="$2" service legacy
  service="$(prof_get "$profile" secret.service)" || return 1
  legacy="$(legacy_service "$service")"
  [ "$legacy" != "$service" ] || return 1
  [ -n "$(read_store "$legacy")" ] || return 1
  echo "найден ключ под старым именем ($legacy) — выполни import-key: worker.sh import-key $provider" >&2
  return 0
}

# Запись ключа в хранилище ОС: значение приходит со stdin, в аргументы процессов не попадает
store_secret() {
  local service="$1" env_name="$2" value out
  IFS= read -r value || true
  [ -n "$value" ] || die "пустой ключ"
  case "$(uname -s)" in
    Darwin)
      # `security -i` читает команды со stdin; printf — встроенная команда, значения в argv нет
      local esc="${value//\\/\\\\}"
      esc="${esc//\"/\\\"}"
      out="$(printf 'add-generic-password -U -s "%s" -a "%s" -w "%s"\n' "$service" "$USER" "$esc" | security -i 2>&1)" ||
        die "связка macOS не приняла ключ"
      case "$out" in *rror*) die "связка macOS не приняла ключ" ;; esac
      ;;
    Linux)
      command -v secret-tool >/dev/null 2>&1 || die "нет secret-tool (пакет libsecret-tools); запасной путь — переменная $env_name"
      printf '%s' "$value" | secret-tool store --label="$service" service "$service" account "$USER" ||
        die "secret-tool не принял ключ"
      ;;
    *) die "для этой системы — переменная $env_name" ;;
  esac
}

# Название хранилища для сообщений
store_label() {
  case "$(uname -s)" in
    Darwin) printf 'связку macOS (%s)' "$1" ;;
    Linux) printf 'secret-tool (%s)' "$1" ;;
    *) printf '%s' "$1" ;;
  esac
}

cmd_set_key() {
  local provider="${1:-}" profile service env_name key
  [ -n "$provider" ] || usage
  profile="$(find_profile "$provider")" || exit 1
  service="$(prof_get "$profile" secret.service)" || die "в профиле нет secret.service"
  env_name="$(prof_get "$profile" secret.env)" || die "в профиле нет secret.env"
  # Ключ вводится в приглашении, не в аргументе
  printf 'Вставьте ключ и нажмите Enter (ввод не отображается): '
  IFS= read -rs key
  echo
  printf '%s\n' "$key" | store_secret "$service" "$env_name"
  echo "ключ положен в $(store_label "$service")"
}

# Перенос уже имеющегося ключа в хранилище: из переменной окружения keyEnv и файлов .env
cmd_import_key() {
  local provider="" from_file="" from_legacy=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --from-legacy) from_legacy=1; shift ;;
      --from-file) from_file="${2:-}"; [ -n "$from_file" ] || die "--from-file: нужен путь"; shift 2 ;;
      -*) die "неизвестный аргумент: $1" ;;
      *) [ -z "$provider" ] || die "лишний аргумент: $1"; provider="$1"; shift ;;
    esac
  done
  [ -n "$provider" ] || usage
  need_python
  local profile service env_name key_env
  profile="$(find_profile "$provider")" || exit 1
  service="$(prof_get "$profile" secret.service)" || die "в профиле нет secret.service"
  env_name="$(prof_get "$profile" secret.env)" || die "в профиле нет secret.env"
  key_env="$(prof_get "$profile" keyEnv)" || die "в профиле нет keyEnv (имя переменной, под которой ключ обычно лежит)"
  if [ -n "$from_file" ] && [ ! -f "$from_file" ]; then die "нет файла $from_file"; fi
  if [ -n "$from_file" ] && [ "$from_legacy" -eq 1 ]; then die "--from-file и --from-legacy вместе не задаются"; fi

  # Прежняя запись хранилища — ещё один источник; значение идёт в разбор через stdin, не через аргументы
  local legacy_label="" legacy_value=""
  if [ -z "$from_file" ]; then
    legacy_label="$(legacy_service "$service")"
    if [ "$legacy_label" != "$service" ]; then legacy_value="$(read_store "$legacy_label")"; fi
  fi

  # Вывод: число разных значений, затем источники без значений; при одном значении — строка V: со значением
  local found
  found="$(python3 -I -c '
import os, sys

key_env, from_file, default_file, legacy_label, only_legacy = sys.argv[1:6]
legacy_value = sys.stdin.read().strip()

def parse_env(path):
    value = None
    with open(path, encoding="utf-8", errors="replace") as f:
        for raw in f:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("export ") or line.startswith("export\t"):
                line = line[7:].lstrip()
            name, sep, val = line.partition("=")
            if not sep or name.strip() != key_env:
                continue
            val = val.strip()
            if len(val) >= 2 and val[0] == val[-1] and val[0] in (chr(34), chr(39)):
                val = val[1:-1]
            else:
                cut = val.find(" #")
                if cut >= 0:
                    val = val[:cut].rstrip()
            value = val
    return value

sources = []
if from_file:
    v = parse_env(from_file)
    if v:
        sources.append(("%s (%s)" % (from_file, key_env), v))
else:
    v = os.environ.get(key_env)
    if v and only_legacy != "1":
        sources.append(("переменная окружения %s" % key_env, v))
    if os.path.isfile(default_file) and only_legacy != "1":
        v = parse_env(default_file)
        if v:
            sources.append(("%s (%s)" % (default_file, key_env), v))
    if legacy_value:
        sources.append(("старая запись хранилища (%s)" % legacy_label, legacy_value))
distinct = {v for _, v in sources}
print(len(distinct))
for label, _ in sources:
    print("S:" + label)
if len(distinct) == 1:
    print("V:" + next(iter(distinct)))
' "$key_env" "$from_file" "$DEFAULT_ENV_FILE" "$legacy_label" "$from_legacy" <<<"$legacy_value")" || die "не удалось разобрать источники"

  local count
  count="$(printf '%s\n' "$found" | sed -n '1p')"
  case "$count" in
    0)
      if [ -n "$from_file" ]; then
        echo "import-key: в $from_file нет $key_env" >&2
      elif [ "$from_legacy" -eq 1 ]; then
        echo "import-key: старой записи хранилища нет" >&2
      else
        echo "import-key: ключ $key_env не найден ни в переменной окружения, ни в $DEFAULT_ENV_FILE, ни в старой записи хранилища" >&2
      fi
      echo "Положите ключ вручную: worker.sh set-key $provider" >&2
      return 1
      ;;
    1)
      local label value
      label="$(printf '%s\n' "$found" | sed -n 's/^S://p' | sed -n '1p')"
      value="$(printf '%s\n' "$found" | sed -n 's/^V://p')"
      printf '%s\n' "$value" | store_secret "$service" "$env_name"
      echo "import-key: источник — $label; ключ положен в $(store_label "$service")"
      cmd_check "$provider"
      ;;
    *)
      echo "import-key: найдено несколько разных значений ключа, источники:" >&2
      printf '%s\n' "$found" | sed -n 's/^S:/  /p' >&2
      echo "Укажите нужный файл (--from-file <путь>) или прежнюю запись хранилища (--from-legacy): worker.sh import-key $provider …" >&2
      return 1
      ;;
  esac
}

# Предупреждение, если цены в профиле не проверялись дольше PRICES_STALE_DAYS
prices_age_warning() {
  python3 -I -c '
import datetime, json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
if "prices" not in d:
    print("check: %s — в профиле нет prices, стоимость будет неизвестна" % sys.argv[2])
    sys.exit(0)
try:
    age = (datetime.date.today() - datetime.date.fromisoformat(d["pricesCheckedAt"])).days
except (KeyError, ValueError):
    print("check: %s — нет корректной pricesCheckedAt — обнови цены" % sys.argv[2])
    sys.exit(0)
if age > int(sys.argv[3]):
    print("check: %s — цены проверены %d дней назад — обнови" % (sys.argv[2], age))
' "$1" "$2" "$PRICES_STALE_DAYS"
}

# --- Повторы одного HTTP-запроса check ---
# Настройки повторов из профиля с безопасными умолчаниями; печатает «попытки базовая_пауза предел»
retry_settings() {
  local profile="$1" attempts="" base="" cap=""
  attempts="$(prof_get "$profile" retry.attempts 2>/dev/null || true)"
  base="$(prof_get "$profile" retry.baseDelaySec 2>/dev/null || true)"
  cap="$(prof_get "$profile" retry.maxDelaySec 2>/dev/null || true)"
  python3 -I -c '
import sys

def number(value, default, integer=False):
    try:
        parsed = int(value) if integer else float(value)
    except (TypeError, ValueError):
        return default
    if integer:
        return parsed if parsed >= 1 else default
    return parsed if parsed > 0 else default

limit = int(sys.argv[7])
attempts = min(number(sys.argv[1], int(sys.argv[4]), True), limit)
base = number(sys.argv[2], float(sys.argv[5]))
cap = number(sys.argv[3], float(sys.argv[6]))
print("%d %g %g" % (attempts, base, cap))
' "$attempts" "$base" "$cap" "$DEFAULT_RETRY_ATTEMPTS" "$DEFAULT_RETRY_BASE_DELAY_SEC" "$DEFAULT_RETRY_MAX_DELAY_SEC" "$RETRY_ATTEMPTS_LIMIT" 2>/dev/null ||
    printf '%s %s %s\n' "$DEFAULT_RETRY_ATTEMPTS" "$DEFAULT_RETRY_BASE_DELAY_SEC" "$DEFAULT_RETRY_MAX_DELAY_SEC"
}

# Пауза перед повтором: Retry-After, иначе exponential backoff с небольшим jitter, не выше предела
retry_delay() {
  local attempt="$1" base="$2" cap="$3" hint="${4:-}"
  python3 -I -c '
import random, sys
attempt, base, cap, hint = int(sys.argv[1]), float(sys.argv[2]), float(sys.argv[3]), sys.argv[4]
if hint:
    delay = float(hint)
else:
    delay = base * (2 ** max(attempt - 1, 0)) * (1.0 + random.uniform(-0.2, 0.2))
print("%.2f" % max(min(delay, cap), 0.0))
' "$attempt" "$base" "$cap" "$hint" 2>/dev/null || true
}

# Retry-After из файла заголовков в секундах (число секунд или HTTP-дата); пусто — заголовка нет
retry_after_sec() {
  local file="$1" raw=""
  [ -f "$file" ] || return 0
  raw="$(sed -n 's/^[Rr][Ee][Tt][Rr][Yy]-[Aa][Ff][Tt][Ee][Rr]:[[:space:]]*//p' "$file" 2>/dev/null | tr -d '\r' | tail -n 1)"
  [ -n "$raw" ] || return 0
  case "$raw" in
    *[!0-9]*) ;;
    *) printf '%s\n' "$raw"; return 0 ;;
  esac
  python3 -I -c '
import datetime, email.utils, sys
try:
    moment = email.utils.parsedate_to_datetime(sys.argv[1])
except (TypeError, ValueError):
    sys.exit(0)
if moment is None:
    sys.exit(0)
if moment.tzinfo is None:
    moment = moment.replace(tzinfo=datetime.timezone.utc)
print("%.2f" % max((moment - datetime.datetime.now(datetime.timezone.utc)).total_seconds(), 0.0))
' "$raw" 2>/dev/null || true
}

# Класс временного сбоя curl: 28 — тайм-аут, 5 и 6 — адрес и имя, 7 и 35/52/55/56 — соединение.
# Причина не додумывается: DNS отдельным классом не объявляется.
curl_error_class() {
  case "$1" in
    28) printf 'TimeoutError' ;;
    5 | 6) printf 'URLError' ;;
    7) printf 'ConnectionRefusedError' ;;
    35 | 52 | 55 | 56) printf 'ConnectionError' ;;
    *) return 1 ;;
  esac
}

# Временный HTTP-код: 408, 429 и 5xx из списка; остальные 4xx постоянные и не повторяются
is_transient_http() {
  case "$1" in
    408 | 429 | 500 | 502 | 503 | 504) return 0 ;;
    *) return 1 ;;
  esac
}

# Один запрос проверки: тело в $3, заголовки в $4; код ответа — CHECK_HTTP_CODE, код curl — CHECK_CURL_RC
CHECK_HTTP_CODE=""
CHECK_CURL_RC=0
check_request_once() {
  local base="$1" model="$2" body_file="$3" header_file="$4" key="$5" out=""
  # Заголовок с ключом идёт конфигом через stdin: в списке процессов его нет
  out="$(
    printf 'header = "x-api-key: %s"\n' "$key" |
      curl -sS -K - --max-time "$CHECK_TIMEOUT_SEC" -D "$header_file" -o "$body_file" -w '%{http_code}' \
        -H 'content-type: application/json' -H 'anthropic-version: 2023-06-01' \
        -d "{\"model\":\"$model\",\"max_tokens\":$CHECK_MAX_TOKENS,\"messages\":[{\"role\":\"user\",\"content\":\"ответь одним словом: ок\"}]}" \
        "$base/v1/messages" 2>/dev/null
  )"
  CHECK_CURL_RC=$?
  CHECK_HTTP_CODE="$out"
  return 0
}

# Короткий запрос напрямую к API: проверяет и ключ, и адрес, и модель
cmd_check() {
  local provider="${1:-deepseek}" profile base model key code body_file header_file
  local retry_attempts retry_base retry_cap attempt=1 kind hint delay elapsed note started_at
  BRIGADIER_PHASE=check
  need_python
  receipt_begin check "$(canonical_dir .)" ""
  # find_profile считается в подоболочке: причина die оттуда не вернётся — записываем свою
  profile="$(find_profile "$provider")" || { receipt_note "нет профиля провайдера «${provider}»"; exit 1; }
  base="$(prof_get "$profile" baseUrl)" || die "в профиле нет baseUrl"
  model="$(prof_get "$profile" tiers.cheap.model)" || die "в профиле нет tiers.cheap.model"
  RECEIPT_MODEL="$model"
  key="$(read_key "$profile")"
  if [ -z "$key" ]; then
    echo "check: $provider — ключ не найден (хранилище секретов или переменная окружения)" >&2
    legacy_key_hint "$profile" "$provider" || true
    BRIGADIER_PHASE=""
    receipt_note "ключ провайдера «${provider}» не найден"
    brigadier_event check-failed --reason "ключ провайдера «${provider}» не найден"
    return 1
  fi
  body_file="$(mktemp)"
  header_file="$(mktemp)"
  # Повторы одного HTTP-запроса: настройки профиля (retry.attempts, retry.baseDelaySec, retry.maxDelaySec)
  # с безопасными умолчаниями. Успешный запрос идёт как раньше — без паузы и без лишних расходов.
  read -r retry_attempts retry_base retry_cap <<<"$(retry_settings "$profile")"
  started_at="$(date +%s)"
  attempt=1
  last_reason=""
  while : ; do
    hint=""
    check_request_once "$base" "$model" "$body_file" "$header_file" "$key"
    code="${CHECK_HTTP_CODE:-}"
    if [ "$CHECK_CURL_RC" -eq 0 ] && [ "$code" = "200" ]; then
      last_reason=""
      break
    fi
    if [ "$CHECK_CURL_RC" -ne 0 ]; then
      # Сбой сети: повторяются только временные классы, остальные сразу дают причину
      kind="$(curl_error_class "$CHECK_CURL_RC" || true)"
      if [ -z "$kind" ]; then
        last_reason="curl код $CHECK_CURL_RC"
        break
      fi
      last_reason="сбой сети ($kind)"
    else
      # Временный HTTP-код повторяется, остальные 4xx постоянные
      if ! is_transient_http "${code:-000}"; then
        last_reason="HTTP ${code:-000}"
        break
      fi
      kind="HTTP ${code:-000}"
      last_reason="HTTP ${code:-000}"
      hint="$(retry_after_sec "$header_file")"
    fi
    if [ "$attempt" -ge "$retry_attempts" ]; then break; fi
    delay="$(retry_delay "$attempt" "$retry_base" "$retry_cap" "$hint")"
    [ -n "$delay" ] || delay="0"
    note=""
    [ -n "$hint" ] && note=" (Retry-After)"
    elapsed=$(( $(date +%s) - started_at ))
    # Журнал повтора: номер попытки, прошедшее время и класс ошибки — без ключа, брифа и ответов
    printf 'повтор %d/%d: %s · прошло %dс · пауза %sс%s\n' "$((attempt + 1))" "$retry_attempts" "$kind" "$elapsed" "$delay" "$note" >&2
    sleep "$delay" 2>/dev/null || true
    attempt=$((attempt + 1))
  done
  if [ -z "$last_reason" ] && [ "$code" = "200" ]; then
    echo "check: $provider — ключ найден, сервер отвечает (модель $model)"
    rm -f "$body_file" "$header_file"
    prices_age_warning "$profile" "$provider"
    BRIGADIER_PHASE=""
    receipt_ok
    brigadier_event check-ok
    return 0
  fi
  # Тело ответа сервера ключа не содержит; печатаем только тип ошибки
  local reason
  reason="$(python3 -I -c '
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
    e = d.get("error", {})
    print(e.get("type") or e.get("message") or "без описания")
except Exception:
    print("ответ не JSON")
' "$body_file" 2>/dev/null)"
  rm -f "$body_file" "$header_file"
  # Последняя причина и число сделанных попыток: повторов больше не будет
  local fail
  case "$last_reason" in
    HTTP*) fail="сервер ответил ${last_reason} ($reason)" ;;
    *) fail="сервер не ответил: ${last_reason:-ответа нет}" ;;
  esac
  fail="$fail; попыток: $attempt"
  echo "check: $provider — $fail" >&2
  BRIGADIER_PHASE=""
  receipt_note "$fail"
  brigadier_event check-failed --reason "$fail"
  return 1
}

# Запуск claude с разбором потока и потолком цены в настоящих долларах провайдера
# Счётчик самого claude (--max-budget-usd) считает по ценам Claude и обрывает чужую модель в ~30 раз раньше, поэтому
# потолок считается здесь: вход — точный usage сообщений, выход — оценка по длине текста (usage потока отдаёт 0)
# Итог пишется в файл JSON; потолок пуст — запуск идёт без потолка
# Аргументы: файл итога, файл брифа, файл stderr, профиль, модель, потолок или "", знаков на токен, секунд до SIGKILL, порог входа без записи, секунд без usage, журнал хода, команда claude…
run_stream() {
  python3 -I -c '
import json, os, signal, subprocess, sys, threading, time

out_file, brief_file, err_file, profile_file, model, cap_arg, cpt_arg, grace_arg, loop_arg, no_usage_arg, live_file = sys.argv[1:12]
argv = sys.argv[12:]
cap = float(cap_arg) if cap_arg else None
chars_per_token = float(cpt_arg)
grace = float(grace_arg)
loop_threshold = int(loop_arg)
no_usage_limit = float(no_usage_arg)

try:
    price = json.load(open(profile_file, encoding="utf-8"))["prices"][model]
except (OSError, ValueError, KeyError, TypeError):
    price = None

msgs = {}        # id сообщения -> (вход с промахом кэша, вход из кэша); usage повторяется в каждом блоке сообщения
texts = {}       # id сообщения -> куски текста ответа
seen = set()     # (id, блок): один и тот же блок не считается дважды
out_chars = 0
think_tokens = 0
wrote = False    # был ли хоть один вызов инструмента записи
result = None
usage_seen = threading.Event()  # было ли событие с usage: без него стоимость неизвестна, а не нулевая
no_usage = False                # сторож не дождался usage и оборвал запуск
started = time.time()

# Журнал хода: одна строка на событие и сразу на диск, чтобы читался хвостом во время запуска
live = None
if live_file:
    try:
        live = open(live_file, "a", encoding="utf-8")
    except OSError:
        live = None


def journal(text):
    # Ошибка записи журнала не должна ронять запуск
    if live is None:
        return
    try:
        live.write(text + "\n")
        live.flush()
    except OSError:
        pass


def one_line(value, limit):
    # Аргумент инструмента — одной строкой, длинное обрезаем
    text = " ".join(str(value).split())
    if len(text) > limit:
        text = text[:limit] + "…"
    return text


def first_line(value, limit):
    lines = str(value).splitlines()
    text = lines[0].strip() if lines else ""
    if len(text) > limit:
        text = text[:limit] + "…"
    return text


def totals():
    miss = sum(m for m, _ in msgs.values())
    hit = sum(h for _, h in msgs.values())
    return miss, hit


def cost_of(miss, hit, out):
    if price is None:
        return None
    return (miss * price["inputMiss"] + hit * price["inputHit"] + out * price["output"]) / 1e6


def est_out():
    return int(out_chars / chars_per_token) + think_tokens


def save(data):
    # Замена через rename: основной процесс никогда не прочтёт половину JSON
    tmp = out_file + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False)
    os.replace(tmp, out_file)


def snapshot():
    # Снимок счётчиков на текущий момент: по нему пишется журнал, если python не успел дописать итог
    # Оценка выхода — та же, что в обычном пути: usage в потоке отдаёт output_tokens=0
    miss, hit = totals()
    out = est_out()
    # Нет ни одного usage — счёт нулевой только на бумаге: цену не пишем, иначе владелец примет её за факт
    cost = cost_of(miss, hit, out) if usage_seen.is_set() else None
    text = "".join(texts[list(texts)[-1]]) if texts else ""
    try:
        save({
            "result": text, "verdict": "ошибка", "partial": True, "tokMiss": miss, "tokHit": hit, "tokOut": out,
            "exact": False, "costUsd": cost, "costKnown": cost is not None, "noUsage": not usage_seen.is_set(),
            "claudeCounterUsd": None, "subtype": "", "claudeRc": None,
            "readLoop": (miss + hit) > loop_threshold and not wrote, "procPid": proc.pid,
        })
    except OSError:
        pass


proc = subprocess.Popen(argv, stdin=open(brief_file, "rb"), stdout=subprocess.PIPE, stderr=open(err_file, "wb"), start_new_session=True)
# Сторож сироты: claude живёт в своей сессии и переживает SIGKILL обёртки или python
# Отдельный процесс следит за обоими и гасит группу claude, как только хозяина нет
# Сам выходит, когда группы claude уже нет, поэтому после обычного конца не висит
_owner = os.environ.get("BRIGADIER_OWNER_PID", "")
_guard = (
    "while kill -0 \"$1\" 2>/dev/null && { [ -z \"$2\" ] || kill -0 \"$2\" 2>/dev/null; }; do"
    " kill -0 -\"$3\" 2>/dev/null || exit 0; sleep 2; done;"
    " kill -TERM -\"$3\" 2>/dev/null; sleep \"$4\"; kill -KILL -\"$3\" 2>/dev/null"
)
subprocess.Popen(["sh", "-c", _guard, "guard", str(os.getpid()), _owner, str(proc.pid), str(int(grace))],
                 stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
over = False
killer = None


def signal_group(sig):
    try:
        os.killpg(proc.pid, sig)
    except (ProcessLookupError, PermissionError):
        pass


def stop():
    global killer
    signal_group(signal.SIGTERM)
    killer = threading.Timer(grace, lambda: signal_group(signal.SIGKILL))
    killer.start()


def on_no_usage():
    # Счётчик claude молчит о чужой модели: без usage и потолок цены считать не из чего
    global no_usage
    if usage_seen.is_set() or no_usage:
        return
    no_usage = True
    stop()


class _Interrupted(Exception):
    pass


interrupted = None


def on_signal(signum, frame):
    global interrupted
    # Повторный сигнал молчит: иначе он прервёт запись итога и в журнале не будет токенов
    if interrupted is not None:
        return
    interrupted = signum
    stop()
    raise _Interrupted()


# Снятие приходит и в этот процесс (сигнал worker.sh или всей группе): итог считается по тому, что уже прочитано
signal.signal(signal.SIGTERM, on_signal)
signal.signal(signal.SIGINT, on_signal)
signal.signal(signal.SIGHUP, on_signal)
# Сторож «нет счёта»: поток может молчать и без событий, поэтому обрыв не зависит от разбора строк
usage_timer = threading.Timer(no_usage_limit, on_no_usage)
usage_timer.daemon = True
usage_timer.start()
# Снимок сразу после старта: в нём pid сессии claude, по нему основной процесс добьёт потомков
snapshot()

try:
    for raw in proc.stdout:
        try:
            ev = json.loads(raw)
        except ValueError:
            continue
        if not isinstance(ev, dict):
            continue
        kind = ev.get("type")
        if kind == "result":
            result = ev
            if isinstance(ev.get("usage"), dict) and ev.get("usage"):
                usage_seen.set()
            continue
        if kind == "assistant":
            m = ev.get("message") or {}
            mid = m.get("id") or "?"
            u = m.get("usage") or {}
            if u:
                usage_seen.set()
            msgs[mid] = (int(u.get("input_tokens") or 0) + int(u.get("cache_creation_input_tokens") or 0), int(u.get("cache_read_input_tokens") or 0))
            for c in m.get("content") or []:
                if not isinstance(c, dict):
                    continue
                key = (mid, json.dumps(c, sort_keys=True, ensure_ascii=False))
                if key in seen:
                    continue
                seen.add(key)
                if c.get("type") == "text":
                    texts.setdefault(mid, []).append(str(c.get("text") or ""))
                    out_chars += len(str(c.get("text") or ""))
                    line = first_line(c.get("text") or "", 160)
                    if line:
                        journal("%s · %s" % (time.strftime("%H:%M:%S"), line))
                elif c.get("type") == "tool_use":
                    out_chars += len(json.dumps(c.get("input"), ensure_ascii=False))
                    tname = c.get("name")
                    if tname in ("Edit", "Write", "MultiEdit"):
                        wrote = True
                    # Аргумент — первое из знакомых полей; тела файлов и вывод инструментов сюда не попадают
                    arg = ""
                    inp = c.get("input")
                    if isinstance(inp, dict):
                        for field in ("file_path", "path", "pattern", "command"):
                            if inp.get(field) not in (None, ""):
                                arg = inp.get(field)
                                break
                    journal("%s → %s %s" % (time.strftime("%H:%M:%S"), c.get("name") or "?", one_line(arg, 120)))
        elif kind == "system" and ev.get("subtype") == "thinking_tokens":
            think_tokens += int(ev.get("estimated_tokens_delta") or 0)
        else:
            # Событие не наше, но снимок счётчиков обновляем: сигнал может прийти в любой момент
            snapshot()
            continue
        if cap is not None and not over and result is None:
            miss, hit = totals()
            spent = cost_of(miss, hit, est_out())
            if spent is not None and spent > cap:
                over = True
                stop()
        snapshot()
finally:
    proc.stdout.close()
    rc = proc.wait()
    usage_timer.cancel()
    if killer is not None:
        killer.cancel()
    signal_group(signal.SIGKILL)

miss, hit = totals()
out = est_out()
exact = False
counter = None
subtype = ""
is_error = False
text = "".join(texts[list(texts)[-1]]) if texts else ""
if isinstance(result, dict):
    u = result.get("usage") or {}
    if u:
        miss = int(u.get("input_tokens") or 0) + int(u.get("cache_creation_input_tokens") or 0)
        hit = int(u.get("cache_read_input_tokens") or 0)
        out = int(u.get("output_tokens") or 0)
        exact = True
    counter = float(result.get("total_cost_usd") or 0.0)
    subtype = str(result.get("subtype") or "")
    is_error = bool(result.get("is_error"))
    if result.get("result"):
        text = str(result["result"])

# Снятие: сигнал пришёл нам или claude убит снаружи (отрицательный код возврата)
signaled = interrupted is not None or rc < 0
if over:
    verdict = "упёрся в бюджет"
elif no_usage and not usage_seen.is_set():
    verdict = "нет счёта токенов"
elif signaled and result is None:
    verdict = "снят"
elif result is None or is_error:
    verdict = "ошибка"
else:
    verdict = "успех"
# Частичный результат: обрыв, либо поток кончился без итогового события и текст взят из последнего сообщения
partial = over or (no_usage and not usage_seen.is_set()) or result is None
# Чтение по кругу: вход перевалил порог, а записи не было ни одной
read_loop = (miss + hit) > loop_threshold and not wrote
# Нет ни одного usage — стоимость неизвестна: нулём её писать нельзя, провайдер мог списать деньги
cost = cost_of(miss, hit, out) if usage_seen.is_set() else None

if live is not None:
    if cost is None:
        cost_text = "цена неизвестна"
    elif exact:
        cost_text = "$%.4f" % cost
    else:
        cost_text = "~$%.4f" % cost
    journal("%s ■ итог: %s · %s · %d с" % (
        time.strftime("%H:%M:%S"), "успех" if verdict == "успех" else "ошибка", cost_text, int(time.time() - started)))
    try:
        live.close()
    except OSError:
        pass

save({
    "result": text, "verdict": verdict, "partial": partial, "tokMiss": miss, "tokHit": hit, "tokOut": out,
    "exact": exact, "costUsd": cost, "costKnown": cost is not None, "noUsage": not usage_seen.is_set(),
    "claudeCounterUsd": counter, "subtype": subtype, "claudeRc": rc,
    "readLoop": read_loop,
})
' "$@"
}

# Отчёт запуска и одна строка журнала; текста брифа в журнале нет
# Общая для обычного итога и для снятого сигналом запуска: снятие передаёт force_verdict, чтобы итог и partial не зависели от того, успел ли поток дойти до result
# Аргументы: итог, stderr, журнал, провайдер, ступень, уровень, режим, каталог, модель, код claude, начало, потолок, заметка о потолке, порог чтения по кругу, флаг владельца, verdict снятия, журнал хода, лимит рекрутов или "", использовано рекрутов или "", нарушение рекрутинга или "", task-id или "", возобновление 1|0
emit_report() {
  python3 -I - "$@" <<'PY'
import json, os, sys, time

out_file, err_file, log_file, provider, tier, effort, mode, workdir, model, rc, started, cap_arg, cap_note, loop_arg, approved_arg, force_verdict, live_file, event_file = sys.argv[1:19]
recruits_max_arg, recruits_used_arg, recruit_note, task_id_arg, resumed_arg = sys.argv[19:24]
max_recruits = int(recruits_max_arg) if recruits_max_arg.strip().isdigit() else None
recruits_used = int(recruits_used_arg) if recruits_used_arg.strip().isdigit() else None
raw = open(out_file, encoding="utf-8", errors="replace").read().strip() if out_file and os.path.exists(out_file) else ""
err = open(err_file, encoding="utf-8", errors="replace").read().strip() if err_file and os.path.exists(err_file) else ""
try:
    data = json.loads(raw) if raw else None
except ValueError:
    data = None
if not isinstance(data, dict):
    data = {}

result = str(data.get("result") or "")
verdict = data.get("verdict") or "ошибка"
partial = bool(data.get("partial", True))
real_cost = data.get("costUsd")  # None — цены нет или usage не было ни одного
cost_known = bool(data.get("costKnown", real_cost is not None))
no_usage = bool(data.get("noUsage"))
counter = data.get("claudeCounterUsd")  # None — claude не успел выдать итоговое событие
tokens_in = int(data.get("tokMiss") or 0) + int(data.get("tokHit") or 0)
tokens_out = int(data.get("tokOut") or 0)
exact = bool(data.get("exact"))
read_loop = bool(data.get("readLoop"))
owner_approved = approved_arg == "1"
cap = float(cap_arg) if cap_arg else None
# Снятый запуск: итог задаёт сигнал, а не недописанный поток
if force_verdict:
    verdict = force_verdict
    partial = True
if not result and verdict == "упёрся в бюджет":
    result = "(обрыв по потолку до первого текстового ответа исполнителя)"
elif not result and verdict.startswith("нарушение рекрутинга"):
    result = "(обрыв: %s)" % verdict
elif not result and verdict == "нет счёта токенов":
    result = "(обрыв: в потоке не было счёта токенов, провайдер мог списать деньги)"
elif not result and verdict == "снят":
    result = "(снят до ответа исполнителя)"
elif verdict != "успех" and not result:
    result = "(пустой ответ; stderr: %s)" % (err[:500] if err else "пусто")
elif partial and result:
    result = "[частичный результат: последний ответ исполнителя до обрыва]\n" + result

elapsed = int(time.time()) - int(started)
line = {
    "ts": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
    "provider": provider, "tier": tier, "model": model, "effort": effort, "mode": mode,
    "dir": workdir, "tokensIn": tokens_in, "tokensOut": tokens_out,
    "costUsd": None if real_cost is None else round(real_cost, 6),
    "costKnown": cost_known, "costExact": exact, "capUsd": cap,
    "claudeCounterUsd": None if counter is None else round(counter, 6),
    "seconds": elapsed, "verdict": verdict, "partial": partial, "readLoop": read_loop,
    "ownerApproved": owner_approved,
}
if task_id_arg:
    line["taskId"] = task_id_arg
    line["resumed"] = resumed_arg == "1"
if recruits_used is not None:
    line["recruitsUsed"] = recruits_used
# Связь расходов помощника с родительским запуском: только если переменная задана и непуста
parent_run_id = os.environ.get("BRIGADIER_PARENT_RUN_ID", "")
if parent_run_id:
    line["parentRunId"] = parent_run_id
try:
    os.makedirs(os.path.dirname(log_file), exist_ok=True)
    with open(log_file, "a", encoding="utf-8") as f:
        f.write(json.dumps(line, ensure_ascii=False) + "\n")
except OSError as e:
    sys.stderr.write("журнал не записан: %s\n" % e)

# Итог для события движка: оболочка читает файл и шлёт run-finished или run-failed
if event_file:
    try:
        with open(event_file, "w", encoding="utf-8") as f:
            json.dump({"verdict": verdict, "costUsd": None if real_cost is None else round(real_cost, 6)}, f, ensure_ascii=False)
    except OSError as e:
        sys.stderr.write("итог события не записан: %s\n" % e)

print(result)
print("---")
print("исполнитель: провайдер=%s ступень=%s модель=%s уровень=%s режим=%s" % (provider, tier, model, effort, mode))
# Чужая модель: claude не знает её и может не присылать usage, тогда счёт по потоку не сходится с кабинетом провайдера
if "unrecognized_model" in err:
    print("внимание: claude не знает модель %s (stderr: unrecognized_model) — счёта токенов по потоку может не быть" % model)
print("токены: вход=%d выход=%d; время: %dс" % (tokens_in, tokens_out, elapsed))
if read_loop:
    print("внимание: вход %d токенов перевалил порог %s без единого вызова записи — признак чтения по кругу" % (tokens_in, loop_arg))
if no_usage:
    print("стоимость: неизвестна — провайдер мог списать деньги, сверить по его кабинету")
else:
    if real_cost is None:
        cost_text = "неизвестна (нет prices в профиле)"
    else:
        cost_text = ("$%.4f" if exact else "~$%.4f (оценка: выход по длине текста, итога от claude нет)") % real_cost
    counter_text = "нет итогового события" if counter is None else "$%.4f" % counter
    print("стоимость: %s; счётчик claude (справочно, по ценам Claude): %s" % (cost_text, counter_text))
if cap is not None:
    print("потолок: $%.4f (в настоящих долларах провайдера)" % cap)
elif cap_note:
    print(cap_note)
if partial:
    print("результат частичный")
print("итог: %s" % verdict)
if live_file:
    print("журнал хода: %s" % live_file)
sys.exit({"успех": 0, "упёрся в бюджет": 2}.get(verdict, 1))
PY
}

# Итог write-запуска: правки исполнителя — одним коммитом в ветку worktree, затем путь, ветка, дифф и команда уборки
# Worktree не удаляется: его принимает бригадир
finish_worktree() {
  local wt="$1" branch="$2" base="$3" title="$4" repo="$5" diff_file
  diff_file="$wt.diff"
  if [ -n "$(git -C "$wt" status --porcelain 2>/dev/null)" ]; then
    git -C "$wt" add -A >/dev/null 2>&1
    git -C "$wt" commit -q -m "brigadier: $title" >/dev/null 2>&1 || echo "worktree: коммит правок не удался — правки лежат в $wt без коммита" >&2
  fi
  git -C "$wt" diff "$base" HEAD >"$diff_file" 2>/dev/null
  echo "---"
  echo "worktree: $wt"
  echo "ветка: $branch (от $base)"
  echo "полный дифф: $diff_file"
  git -C "$wt" diff --stat "$base" HEAD 2>/dev/null
  if [ ! -s "$diff_file" ]; then echo "изменений нет"; fi
  echo "гейты: $SCRIPT_DIR/worker.sh gates --dir $wt -- <команда гейтов проекта>"
  echo "влить после гейтов: $SCRIPT_DIR/worker.sh merge --dir $repo --branch $branch"
  echo "убрать после приёмки: git -C $repo worktree remove --force $wt && git -C $repo branch -D $branch && rm -f $diff_file"
}

# Заголовок коммита: первая непустая строка брифа без «Задача (write):», не длиннее 72 символов.
# Режем по символам, а не байтам (cut -c на macOS рвёт UTF-8 посреди символа), и по границе слова.
brief_title_from_file() {
  python3 - "$1" <<'PY'
import sys

limit = 72
prefix = "Задача (write):"
line = ""
try:
    with open(sys.argv[1], encoding="utf-8", errors="replace") as handle:
        for raw in handle:
            if raw.strip():
                line = raw.strip()
                break
except OSError:
    line = ""
if line.startswith(prefix):
    line = line[len(prefix):].strip()
line = " ".join(line.split())
if len(line) > limit:
    cut = line[:limit]
    space = cut.rfind(" ")
    if space > 0:
        cut = cut[:space]
    line = cut.rstrip(" ,;:—-")
print(line or "задача исполнителя")
PY
}

cmd_run() {
  local provider="" tier="" effort="" mode="" dir="" budget="" brief="" base_ref="" target_dir=""
  local allow_main=0 owner_approved=0
  local task_id="" state_dir="" agent_id_arg="" board_arg="" resume=0
  local allow_recruit=0 max_recruits=""
  local -a bash_allow=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --provider) provider="${2:-}"; shift 2 ;;
      --tier) tier="${2:-}"; shift 2 ;;
      --effort) effort="${2:-}"; shift 2 ;;
      --mode) mode="${2:-}"; shift 2 ;;
      --dir) dir="${2:-}"; shift 2 ;;
      --base) base_ref="${2:-}"; shift 2 ;;
      --budget) budget="${2:-}"; shift 2 ;;
      --brief) brief="${2:-}"; shift 2 ;;
      --target-dir) target_dir="${2:-}"; [ -n "$target_dir" ] || die "--target-dir: нужен путь"; shift 2 ;;
      --bash-allow) bash_allow+=("Bash(${2:-})"); shift 2 ;;
      --task-id) task_id="${2:-}"; [ -n "$task_id" ] || die "--task-id: нужен идентификатор"; shift 2 ;;
      --state-dir) state_dir="${2:-}"; [ -n "$state_dir" ] || die "--state-dir: нужен путь"; shift 2 ;;
      --agent-id) agent_id_arg="${2:-}"; [ -n "$agent_id_arg" ] || die "--agent-id: нужен идентификатор"; shift 2 ;;
      --board) board_arg="${2:-}"; [ -n "$board_arg" ] || die "--board: нужен путь"; shift 2 ;;
      --resume) resume=1; shift ;;
      --allow-recruit) allow_recruit=1; shift ;;
      --max-recruits) max_recruits="${2:-}"; [ -n "$max_recruits" ] || die "--max-recruits: нужно число от 1 до 3"; shift 2 ;;
      --allow-main-tree) allow_main=1; shift ;;
      --owner-approved) owner_approved=1; shift ;;
      *) die "неизвестный аргумент: $1" ;;
    esac
  done
  # Идентификаторы и Wake проверяются до любого запуска API и создания ветки
  if [ -n "$task_id" ] && ! valid_task_id "$task_id"; then
    die "неверный --task-id: латиница, цифры, точка, дефис, подчёркивание, до 64 знаков и без «..»"
  fi
  if [ -n "$agent_id_arg" ] && ! valid_agent_id "$agent_id_arg"; then
    die "неверный --agent-id: латиница, цифры, дефис, подчёркивание, до 40 знаков и без «__»"
  fi
  if [ "$resume" -eq 1 ] && [ -z "$task_id" ]; then die "--resume требует --task-id"; fi
  # Рекрутинг: --max-recruits валидируется всегда, --allow-recruit — только read и только верхний уровень
  if [ -n "$max_recruits" ]; then
    [[ "$max_recruits" =~ ^[1-3]$ ]] || die "--max-recruits: целое от 1 до 3 включительно"
  else
    max_recruits=2
  fi
  if [ "$allow_recruit" -eq 1 ]; then
    [ "$mode" = "read" ] || die "--allow-recruit разрешён только при --mode read"
    [ "${BRIGADIER_RECRUIT_DEPTH:-0}" = "0" ] || die "помощники не могут нанимать помощников (BRIGADIER_RECRUIT_DEPTH=${BRIGADIER_RECRUIT_DEPTH})"
  fi
  # Квитанция попытки run: каталог --dir (или текущий), даже если отказ случится ниже
  receipt_begin run "$(canonical_dir "${dir:-.}")" ""
  # Замок ступени: strong — только с разрешением владельца в чате, и отказ раньше любых проверок и запусков
  if [ "$tier" = "strong" ] && [ "$owner_approved" -eq 0 ]; then
    die "strong запускается только с разрешения владельца: добавьте --owner-approved, когда владелец разрешил в чате"
  fi
  [ -n "$provider" ] && [ -n "$tier" ] && [ -n "$mode" ] && [ -n "$dir" ] && [ -n "$brief" ] ||
    die "обязательны --provider --tier --mode --dir --brief"
  need_python
  command -v "$CLAUDE_BIN" >/dev/null 2>&1 || die "нет команды $CLAUDE_BIN"

  local profile model efforts cheap_model
  # find_profile считается в подоболочке: причина die оттуда не вернётся — записываем свою
  profile="$(find_profile "$provider")" || { receipt_note "нет профиля провайдера «${provider}»"; exit 1; }
  model="$(prof_get "$profile" "tiers.$tier.model")" || die "в профиле нет ступени «${tier}»"
  RECEIPT_MODEL="$model"
  cheap_model="$(prof_get "$profile" tiers.cheap.model)" || die "в профиле нет tiers.cheap.model"
  efforts="$(prof_get "$profile" efforts)" || die "в профиле нет списка efforts"
  [ -n "$effort" ] || effort="$(prof_get "$profile" defaultEffort)" || die "не задан --effort и нет defaultEffort"
  case ",$efforts," in *",$effort,"*) ;; *) die "уровень «${effort}» не из списка провайдера: $efforts" ;; esac
  if [ -n "$budget" ]; then
    [[ "$budget" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "--budget — число в долларах, например 0.30"
  else
    # Потолок по умолчанию — страховка от зацикливания, maxRunUsd профиля; нет поля — запуск без потолка
    budget="$(prof_get "$profile" maxRunUsd 2>/dev/null || true)"
    [ -z "$budget" ] || [[ "$budget" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "maxRunUsd в профиле — число в долларах"
  fi
  # Без цен в профиле реальную стоимость не посчитать: потолок не применим
  local cap_note=""
  if ! has_price "$profile" "$model"; then
    budget=""
    cap_note="потолок не считается: в профиле нет цен"
  elif [ -z "$budget" ]; then
    cap_note="потолок не задан: в профиле нет maxRunUsd"
  fi
  local log_file profile_log
  if [ -n "${BRIGADIER_WORKER_LOG:-}" ]; then
    log_file="$BRIGADIER_WORKER_LOG"
  else
    profile_log="$(prof_get "$profile" logFile 2>/dev/null || true)"
    log_file="${profile_log:-$DEFAULT_LOG_FILE}"
    case "$log_file" in \~/*) log_file="$HOME/${log_file#\~/}" ;; esac
  fi
  # Каталог worktree: переменная сильнее, затем worktreesDir профиля, затем временный каталог
  # Временный каталог лежит на системном диске, а исполнитель собирает проект внутри своей копии
  if [ -z "${BRIGADIER_WORKER_WORKTREES:-}" ]; then
    local profile_wt
    profile_wt="$(prof_get "$profile" worktreesDir 2>/dev/null || true)"
    case "$profile_wt" in \~/*) profile_wt="$HOME/${profile_wt#\~/}" ;; esac
    if [ -n "$profile_wt" ]; then WORKTREES_ROOT="$profile_wt"; fi
  fi
  case "$mode" in read | write) ;; *) die "--mode: read или write" ;; esac
  [ -d "$dir" ] || die "нет каталога $dir"
  dir="$(cd "$dir" && pwd)"
  if [ "$brief" != "-" ]; then
    [ -f "$brief" ] || die "нет файла брифа $brief"
    # Запуск идёт из каталога --dir, поэтому путь к брифу нужен абсолютный
    brief="$(cd "$(dirname "$brief")" && pwd)/$(basename "$brief")"
  fi

  # Режим write: основное дерево репозитория не трогаем — worktree создаётся ниже, после проверок ключа и брифа
  local make_worktree=0 repo_root=""
  if [ "$mode" = "write" ] && [ "$allow_main" -eq 0 ]; then
    local gd cd_
    gd="$(git -C "$dir" rev-parse --absolute-git-dir 2>/dev/null)" || die "режим write: $dir не в git-репозитории"
    cd_="$(git -C "$dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"
    if [ "$gd" = "$cd_" ]; then make_worktree=1; repo_root="$dir"; fi
  fi

  # --- Wake и общая доска (этап 1 SMAT): состояние строго вне рабочего дерева ---
  local repo_dir="$dir" state_root="" task_dir="" meta_file="" board_dir=""
  local session_id="" meta_session="" meta_workdir="" meta_branch="" meta_base=""
  if [ -n "$task_id" ]; then
    if [ -n "$state_dir" ]; then
      state_root="$state_dir"
    else
      state_root="${BRIGADIER_WORKER_STATE:-$HOME/.cache/brigadier-worker/state}"
    fi
    case "$state_root" in \~/*) state_root="$HOME/${state_root#\~/}" ;; esac
    task_dir="$state_root/tasks/$task_id"
    meta_file="$task_dir/meta.json"
  fi
  if [ "$resume" -eq 1 ]; then
    # Возобновление только по существующей валидной сессии: тихого перехода на новую нет
    [ -f "$meta_file" ] || die "нет сохранённой сессии задачи «${task_id}»: ${meta_file}"
    meta_valid "$meta_file" || die "meta.json задачи «${task_id}» неполон или повреждён: ${meta_file}"
    meta_session="$(meta_get "$meta_file" session_id)"
    meta_workdir="$(meta_get "$meta_file" workdir)"
    meta_branch="$(meta_get "$meta_file" branch)"
    meta_base="$(meta_get "$meta_file" base_ref)"
  fi
  # Доска: явный --board, при возобновлении сохранённая, при --task-id — каталог задачи
  local board_want="$board_arg"
  if [ -z "$board_want" ] && [ "$resume" -eq 1 ]; then board_want="$(meta_get "$meta_file" board)"; fi
  if [ -z "$board_want" ] && [ -n "$task_id" ]; then board_want="$task_dir/board"; fi
  if [ -n "$board_want" ]; then
    board_dir="$(path_real "$board_want")" || die "не раскрыть путь доски ${board_want}"
    [ -n "$board_dir" ] || die "пустой путь доски"
    board_within "$board_dir" "$repo_dir" && die "доска не может лежать внутри рабочего каталога: ${board_dir}"
    mkdir -p "$board_dir" || die "не создать каталог доски ${board_dir}"
  fi

  local key base
  key="$(read_key "$profile")"
  if [ -z "$key" ]; then
    legacy_key_hint "$profile" "$provider" || true
    die "ключ провайдера «${provider}» не найден: worker.sh set-key $provider"
  fi
  base="$(prof_get "$profile" baseUrl)" || die "в профиле нет baseUrl"

  local allowed denied
  if [ "$mode" = "read" ]; then allowed="$READ_ALLOWED"; denied="$READ_DENIED"; else allowed="$WRITE_ALLOWED"; denied="$WRITE_DENIED"; fi
  # Свой абсолютный путь: модель зовёт помощника только командой `bash <этот путь> scout …`
  local recruit_self
  recruit_self="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/$(basename "${BASH_SOURCE[0]}")"
  if [ "$allow_recruit" -eq 1 ]; then
    # Рекрутинг в read: нативного Agent/Task в --bare нет, помощник вызывается только через Bash —
    # разрешаем ровно два паттерна scout, Agent/Task остаются в denied
    allowed="$allowed,Bash(bash ${recruit_self} scout *),Bash(${recruit_self} scout *)"
  fi
  local extra
  for extra in ${bash_allow[@]+"${bash_allow[@]}"}; do allowed="$allowed,$extra"; done

  local out_file err_file brief_file event_file
  out_file="$(mktemp)"; err_file="$(mktemp)"; event_file="$(mktemp)"
  if [ "$brief" = "-" ]; then brief_file="$(mktemp)"; cat >"$brief_file"; else brief_file="$brief"; fi

  # Первая строка брифа нужна для сообщения коммита; бриф со stdin после запуска уже удалён
  local brief_title
  brief_title="$(brief_title_from_file "$brief_file")"

  # Wake: к брифу дописывается указание о продолжении; первая строка-заголовок не меняется
  local brief_temp=0
  if [ "$resume" -eq 1 ]; then
    local resume_brief
    resume_brief="$(mktemp)"
    cat "$brief_file" >"$resume_brief" || die "не прочитать бриф ${brief_file}"
    printf '\n\nЭто продолжение твоей же сессии (Wake). Бриф ниже — дельта/доработка. Не перечитывай файлы, которые уже есть в твоём контексте, если они не менялись. Доска: %s\n' "${board_dir:-выключена}" >>"$resume_brief"
    brief_file="$resume_brief"
    brief_temp=1
  fi

  # Журнал хода: каталог и имя считаются заранее, штамп тот же, что у ветки worktree
  local LIVE_ROOT run_stamp live_file
  LIVE_ROOT="$(live_dir "$profile")"
  run_stamp="$(date +%Y%m%d-%H%M%S)-$$"
  live_file="$LIVE_ROOT/$run_stamp.log"
  mkdir -p "$LIVE_ROOT" || die "не создать каталог журналов $LIVE_ROOT"
  : > "$live_file" || die "не создать журнал хода $live_file"
  clean_live_dir "$LIVE_ROOT"
  printf 'ход вживую: %s\n' "$live_file" >&2

  # Слоты помощников: строго вне рабочего дерева, в корне состояния
  local recruit_slots_dir=""
  if [ "$allow_recruit" -eq 1 ]; then
    local state_base="$state_root"
    if [ -z "$state_base" ]; then
      state_base="${state_dir:-${BRIGADIER_WORKER_STATE:-$HOME/.cache/brigadier-worker/state}}"
      case "$state_base" in \~/*) state_base="$HOME/${state_base#\~/}" ;; esac
    fi
    if [ -n "$task_id" ]; then
      recruit_slots_dir="$state_base/tasks/$task_id/recruit-slots"
    else
      recruit_slots_dir="$state_base/recruit-runs/$run_stamp/slots"
    fi
    board_within "$recruit_slots_dir" "$dir" && die "слоты помощников не могут лежать внутри рабочего каталога: ${recruit_slots_dir}"
    mkdir -p "$recruit_slots_dir" || die "не создать каталог слотов помощников ${recruit_slots_dir}"
  fi

  local wt_path="" wt_branch="" wt_base=""
  if [ "$resume" -eq 1 ]; then
    # Wake: новый worktree не создаётся, работаем в сохранённом каталоге
    dir="$meta_workdir"
    if [ "$mode" = "write" ] && [ -n "$meta_branch" ]; then
      wt_path="$dir"
      wt_branch="$(git -C "$dir" branch --show-current 2>/dev/null || true)"
      [ -n "$wt_branch" ] || wt_branch="$meta_branch"
      wt_base="$meta_base"
      [ -n "$wt_base" ] || wt_base="HEAD"
      repo_root="$(git -C "$dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
      repo_root="${repo_root:-$dir}"
      if [ "$(basename "$repo_root")" = ".git" ]; then repo_root="$(dirname "$repo_root")"; fi
    fi
  elif [ "$make_worktree" -eq 1 ]; then
    # База worktree: --base, по умолчанию HEAD — основное дерево может стоять на чужой ветке
    [ -n "$base_ref" ] || base_ref="HEAD"
    git -C "$dir" rev-parse --verify --quiet "$base_ref^{commit}" >/dev/null ||
      die "в репозитории $dir нет ref «${base_ref}»: worktree не от чего создавать"
    wt_base="$(git -C "$dir" rev-parse --short "$base_ref^{commit}" 2>/dev/null)" || die "в репозитории $dir нет коммитов: нечего брать за основу worktree"
    # Штамп с суффиксом процесса общий с журналом хода: исполнители в одну секунду не совпадают именами
    wt_branch="$BRANCH_PREFIX/$run_stamp"
    mkdir -p "$WORKTREES_ROOT" || die "не создать каталог $WORKTREES_ROOT"
    wt_path="$(mktemp -d "$WORKTREES_ROOT/wt.XXXXXX")" || die "не создать каталог worktree"
    git -C "$dir" worktree add -q -b "$wt_branch" "$wt_path" "$base_ref" >&2 || { rmdir "$wt_path" 2>/dev/null; die "git worktree add не удался"; }
    dir="$wt_path"
  fi

  # Доска не должна оказаться внутри итогового рабочего каталога (worktree в write)
  if [ -n "$board_dir" ]; then
    board_within "$board_dir" "$dir" && die "доска не может лежать внутри рабочего каталога: ${board_dir}"
  fi
  # Автор на доске: явный --agent-id, иначе сохранённый, иначе штамп запуска
  local agent_id="$agent_id_arg"
  if [ -z "$agent_id" ] && [ "$resume" -eq 1 ]; then agent_id="$(meta_get "$meta_file" agent_id)"; fi
  [ -n "$agent_id" ] || agent_id="$run_stamp"
  # Блок доски в системном промпте — только при активной доске; allowed/denied не ослабляются
  # При рекрутинге запрет субагентов из WORKER_PROMPT снимается: помощники разрешены только через scout
  local worker_prompt="$WORKER_PROMPT"
  if [ "$allow_recruit" -eq 1 ]; then
    worker_prompt='Ты внешний исполнитель: делай задачу из брифа сам. Не коммить и не пушь. В конце дай короткий итог: что сделано, что проверено, что не удалось.'
  fi
  local board_prompt="$worker_prompt"
  if [ -n "$board_dir" ]; then
    board_prompt="$worker_prompt

Общая доска: ${board_dir}
Ты — исполнитель с agent_id ${agent_id}. Читать и искать по всем заметкам доски можно всем; создавать и править — только файлы со своим префиксом ${agent_id}__.
Своя заметка: ${board_dir}/${agent_id}__<topic>.md — плоский .md прямо в каталоге доски.
Короткие записи: контракт интерфейса, факт с путём и строкой (путь:строка), решение. Код — в репозиторий, не на доску."
  fi
  # Рекрутинг: помощник вызывается только через Bash-команду scout, лимит закрыт слотами
  if [ "$allow_recruit" -eq 1 ]; then
    board_prompt="$board_prompt

Разрешено запускать read-only помощников-разведчиков ТОЛЬКО командой через инструмент Bash:
  bash ${recruit_self} scout --dir \"${dir}\" --task \"<самодостаточное задание помощнику>\"
Можно добавить --focus \"<пути через запятую>\" и --effort low|high. Максимум ${max_recruits} помощников за весь запуск: лимит занят слотами, лишний вызов откажет.
Помощники только читают и ищут, код не меняют. Главный исполнитель оценивает их результат и сам пишет итог."
  fi
  # Сессия задачи: meta.json пишется до запуска claude и только владельцу
  if [ -n "$task_id" ]; then
    if [ "$resume" -eq 1 ]; then
      session_id="$meta_session"
    else
      session_id="$(python3 -I -c 'import uuid; print(uuid.uuid4())')" || die "не сгенерировать session_id"
      [ -n "$session_id" ] || die "не сгенерировать session_id"
      mkdir -p "$task_dir" || die "не создать каталог задачи ${task_dir}"
      meta_write "$meta_file" "$session_id" "$dir" "$wt_branch" "$wt_base" "$board_dir" "$agent_id" ||
        die "не записать ${meta_file}"
    fi
  fi

  # Общий кэш сборки Cargo выбирается до старта модели: строка в stderr, путь уходит в окружение исполнителя
  local extra_env_cargo=0
  case "$(prof_get "$profile" extraEnv 2>/dev/null || true)" in *CARGO_TARGET_DIR=*) extra_env_cargo=1 ;; esac
  cargo_cache_plan "$dir" "$target_dir" "$extra_env_cargo"
  cargo_cache_print

  # Аргументы проверены, worktree создан: модель стартует ниже, поэтому событие идёт до старта
  # Id запуска — время и pid, тот же штамп, что у журнала хода и ветки worktree
  local run_id="$run_stamp"
  BRIGADIER_RUN_ID="$run_id"
  brigadier_event run-started --run-id "$run_id" --mode "$mode" --model "$model" --effort "$effort"
  BRIGADIER_PHASE=run

  local started claude_rc=-1 run_pid="" report_done=0
  # Рекрутинг: лимит для сторожа run_stream (0 — выключен), поля для отчёта и журнала
  local recruits_max_arg="" recruits_used_arg="" recruit_note_arg="" resumed_arg="0"
  if [ "$allow_recruit" -eq 1 ]; then recruits_max_arg="$max_recruits"; fi
  [ "$resume" -eq 1 ] && resumed_arg="1"
  started="$(date +%s)"
  # Снятие сигналом: сначала запись в журнал, затем гашение потомков
  # Иначе при SIGTERM скрипт умирал молча и запуска в журнале не было вовсе
  on_signal() {
    local sig="$1"
    # Повторный сигнал не должен прервать запись и уборку
    trap '' TERM INT HUP
    # Квитанция снятия: если итог не успеет лечь в файл события, причина останется здесь
    receipt_note "снят сигналом $sig"
    if [ "$report_done" -eq 1 ]; then exit "$((128 + sig))"; fi
    report_done=1
    # claude живёт в своей сессии, её pid записан в снимок: иначе потомок переживёт сигнал
    local claude_pid=""
    if [ -n "${out_file:-}" ] && [ -f "$out_file" ]; then
      claude_pid="$(sed -n 's/.*"procPid": *\([0-9][0-9]*\).*/\1/p' "$out_file" | head -n 1)"
    fi
    if [ -n "$run_pid" ]; then
      # python гасит claude в отдельной сессии сам; здесь — страховка, если сигнал до него не дошёл
      kill -TERM "$run_pid" 2>/dev/null
      if command -v pkill >/dev/null 2>&1; then pkill -TERM -P "$run_pid" 2>/dev/null; fi
      # Ждём запись итога от python, но не дольше срока SIGKILL: зомби уже не живёт, его не ждём
      local i
      for i in $(seq 1 100); do
        kill -0 "$run_pid" 2>/dev/null || break
        case "$(ps -o stat= -p "$run_pid" 2>/dev/null | tr -d ' ')" in Z*) break ;; esac
        sleep 0.1
      done
      kill -KILL "$run_pid" 2>/dev/null
      if command -v pkill >/dev/null 2>&1; then pkill -KILL -P "$run_pid" 2>/dev/null; fi
    fi
    if [ -n "$claude_pid" ] && [ "$claude_pid" != "$$" ]; then kill -KILL -"$claude_pid" 2>/dev/null; fi
    emit_report "${out_file:-}" "${err_file:-}" "$log_file" "$provider" "$tier" "$effort" "$mode" "$dir" "$model" \
      "$claude_rc" "${started:-$(date +%s)}" "${budget:-}" "${cap_note:-}" "$READ_LOOP_INPUT_TOKENS" "$owner_approved" "снят" "${live_file:-}" "${event_file:-}" \
      "${recruits_max_arg:-}" "${recruits_used_arg:-}" "${recruit_note_arg:-}" "${task_id:-}" "${resumed_arg:-0}" || true
    run_event_outcome "${event_file:-}" "$run_id" "$model" "$effort" || true
    rm -f "${out_file:-}" "${err_file:-}"
    exit "$((128 + sig))"
  }
  trap 'on_signal 15' TERM
  trap 'on_signal 2' INT
  # Закрытый терминал или снятая фоновая задача шлют HUP: без ловушки обёртка умирала, а claude оставался
  trap 'on_signal 1' HUP
  # Аргументы claude: без --task-id — как раньше (--no-session-persistence); с задачей — своя сессия или Wake
  local -a claude_args
  claude_args=("$CLAUDE_BIN" -p --bare --output-format stream-json --verbose --model "$model" \
    --permission-mode dontAsk \
    --allowedTools "$allowed" --disallowedTools "$denied")
  if [ -n "$board_dir" ]; then claude_args+=(--add-dir "$board_dir"); fi
  if [ "$resume" -eq 1 ]; then
    claude_args+=(--resume "$session_id")
  elif [ -n "$task_id" ]; then
    claude_args+=(--session-id "$session_id")
  else
    claude_args+=(--no-session-persistence)
  fi
  claude_args+=(--append-system-prompt "$board_prompt")
  # Модель сейчас стартует: ошибки после этой точки — уже не «до старта модели»
  # Подмена сервера — только внутри этой подоболочки; ключ идёт через окружение, не через аргументы
  (
    cd "$dir" || exit 1
    unset CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_MODEL \
      ANTHROPIC_DEFAULT_OPUS_MODEL ANTHROPIC_DEFAULT_SONNET_MODEL ANTHROPIC_DEFAULT_HAIKU_MODEL \
      CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY
    export ANTHROPIC_BASE_URL="$base"
    export ANTHROPIC_AUTH_TOKEN="$key"
    export ANTHROPIC_MODEL="$model"
    export ANTHROPIC_DEFAULT_OPUS_MODEL="$model"
    export ANTHROPIC_DEFAULT_SONNET_MODEL="$model"
    export ANTHROPIC_DEFAULT_HAIKU_MODEL="$cheap_model"
    export CLAUDE_CODE_SUBAGENT_MODEL="$model"
    export CLAUDE_CODE_EFFORT_LEVEL="$effort"
    export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
    export BRIGADIER_WORKER=1
    # Рекрутинг: модель видит только эти переменные; слоты и глубина проверяются в scout
    if [ "$allow_recruit" -eq 1 ]; then
      export BRIGADIER_RECRUIT_ALLOW=1
      export BRIGADIER_RECRUIT_DEPTH=0
      export BRIGADIER_RECRUIT_PARENT="$run_stamp"
      export BRIGADIER_MAX_RECRUITS="$max_recruits"
      export BRIGADIER_RECRUIT_SLOTS_DIR="$recruit_slots_dir"
      if [ -n "$board_dir" ]; then export BRIGADIER_BOARD_DIR="$board_dir"; fi
    fi
    # Pid обёртки для сторожа сироты в python: умерла обёртка — гасится и claude
    export BRIGADIER_OWNER_PID="$$"
    while IFS='=' read -r name value; do
      [ -n "$name" ] && export "$name=$value"
    done < <(prof_get "$profile" extraEnv 2>/dev/null || true)
    # Общий кэш Cargo сильнее extraEnv: профиль не должен задавать один кэш на все запуски
    if [ -n "$CARGO_CACHE_PATH" ]; then export CARGO_TARGET_DIR="$CARGO_CACHE_PATH"; fi
    run_stream "$out_file" "$brief_file" "$err_file" "$profile" "$model" "$budget" "$CHARS_PER_TOKEN" "$KILL_GRACE_SEC" "$READ_LOOP_INPUT_TOKENS" "$NO_USAGE_SEC" "$live_file" \
      ${claude_args[@]+"${claude_args[@]}"}
  ) &
  run_pid=$!
  # Ждём в основном процессе: сигнал прерывает wait и сразу попадает в trap, не дожидаясь конца claude
  wait "$run_pid"
  claude_rc=$?
  run_pid=""
  if [ "$brief" = "-" ] || [ "$brief_temp" -eq 1 ]; then rm -f "$brief_file"; fi

  # Итог рекрутинга: фактически занятые слоты на диске и сумма расходов помощников по журналу
  local stats_file="" recruit_cost=""
  if [ "$allow_recruit" -eq 1 ]; then
    recruits_used_arg="$(find "$recruit_slots_dir" -mindepth 1 -maxdepth 1 -type d -name 'slot-*' 2>/dev/null | wc -l | tr -d ' ')"
    [ -n "$recruits_used_arg" ] || recruits_used_arg="0"
    recruit_cost="$(python3 -I -c '
import json, sys
total = 0.0
known = False
try:
    with open(sys.argv[2], encoding="utf-8") as f:
        for raw in f:
            try:
                rec = json.loads(raw)
            except ValueError:
                continue
            if isinstance(rec, dict) and rec.get("parentRunId") == sys.argv[1]:
                val = rec.get("costUsd")
                if isinstance(val, (int, float)):
                    total += val
                    known = True
except OSError:
    sys.exit(0)
if known:
    print("%.4f" % total)
' "$run_stamp" "$log_file" 2>/dev/null || true)"
    [ -n "$recruit_cost" ] || recruit_cost="0.0000"
  fi

  # Код 128+ значит, что python убит сигналом: до итога он не дошёл, но запись нужна
  local force=""
  if [ "$claude_rc" -ge 128 ]; then force="снят"; fi
  # Флаг ставится до записи: сигнал после этого не должен добавить вторую строку
  report_done=1
  emit_report "$out_file" "$err_file" "$log_file" "$provider" "$tier" "$effort" "$mode" "$dir" "$model" "$claude_rc" "$started" "$budget" "$cap_note" "$READ_LOOP_INPUT_TOKENS" "$owner_approved" "$force" "$live_file" "$event_file" \
    "$recruits_max_arg" "$recruits_used_arg" "$recruit_note_arg" "$task_id" "$resumed_arg"
  local rc=$?
  run_event_outcome "$event_file" "$run_id" "$model" "$effort"
  trap - TERM INT HUP
  rm -f "$out_file" "$err_file"
  if [ -n "$wt_path" ]; then finish_worktree "$wt_path" "$wt_branch" "$wt_base" "$brief_title" "$repo_root"; fi
  # Итог Wake и доски: строки после отчёта, парсеры worktree/ветка/дифф не затронуты
  if [ -n "$task_id" ]; then
    local session_kind="новая"
    [ "$resume" -eq 1 ] && session_kind="возобновлена"
    echo "task-id: ${task_id}"
    echo "session: ${session_id} (${session_kind})"
    if [ -n "$board_dir" ]; then echo "board: ${board_dir}"; fi
  fi
  if [ "$allow_recruit" -eq 1 ]; then
    echo "рекруты: использовано ${recruits_used_arg} из ${max_recruits}"
    printf 'расход рекрутов: $%s\n' "${recruit_cost:-0.0000}"
  fi
  return $rc
}

# Показ журнала хода вживую: путь или самый свежий в каталоге журналов
# Конец — строка итога, тогда tail больше не нужен и команда выходит с кодом 0
cmd_watch() {
  local file="${1:-}" LIVE_ROOT profile="" dir fifo tail_pid line
  if [ -z "$file" ]; then
    need_python
    # Профиль по умолчанию — deepseek; нет его — остаются переменная и общий запасной путь
    profile="$(find_profile deepseek 2>/dev/null)" || profile=""
    LIVE_ROOT="$(live_dir "$profile")"
    file="$(ls -t "$LIVE_ROOT"/*.log 2>/dev/null | head -n 1)"
    [ -n "$file" ] || die "нет журналов хода в $LIVE_ROOT — сначала запустите worker.sh run"
  fi
  [ -f "$file" ] || die "нет журнала хода $file"
  dir="$(mktemp -d)" || die "не создать временный каталог"
  fifo="$dir/watch"
  mkfifo "$fifo" || die "не создать канал для tail"
  tail -n +1 -f "$file" >"$fifo" &
  tail_pid=$!
  # Убираем tail из списка задач: иначе оболочка сообщает о его завершении по сигналу
  disown "$tail_pid" 2>/dev/null || true
  while IFS= read -r line; do
    printf '%s\n' "$line"
    case "$line" in *'■ итог:'*) break ;; esac
  done <"$fifo"
  kill "$tail_pid" 2>/dev/null || true
  rm -rf "$dir"
  return 0
}

# Отпечаток гейтов — дерево коммита, на котором они прошли; лежит в git-каталоге самого worktree
# Вливание сверяет его с деревом ветки: правка после гейтов без перепрогона не вольётся
gates_receipt_file() { printf '%s/brigadier-gates\n' "$(git -C "$1" rev-parse --absolute-git-dir)"; }

# Правки отслеживаемых файлов вне коммита: гейты прошли бы на них, а вольётся коммит без них
tracked_dirty() { ! git -C "$1" diff --quiet HEAD -- 2>/dev/null; }

cmd_gates() {
  local dir="" arg_target=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --dir) dir="${2:-}"; shift 2 ;;
      --target-dir) arg_target="${2:-}"; [ -n "$arg_target" ] || die "gates: --target-dir: нужен путь"; shift 2 ;;
      --) shift; break ;;
      *) die "gates: неизвестный ключ $1; команда гейтов идёт после --" ;;
    esac
  done
  [ -n "$dir" ] || die "gates: нужен --dir <worktree>"
  [ $# -gt 0 ] || die "gates: нужна команда гейтов после --"
  git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "gates: $dir не в git-репозитории"
  local receipt tree head untracked rc=0 cache_note
  receipt="$(gates_receipt_file "$dir")"
  rm -f "$receipt"
  if tracked_dirty "$dir"; then
    die "gates: в $dir есть правки вне коммита — закоммить их до гейтов, иначе отпечаток не про то, что вольётся"
  fi
  tree="$(git -C "$dir" rev-parse 'HEAD^{tree}')"
  head="$(git -C "$dir" rev-parse HEAD)"
  untracked="$(git -C "$dir" ls-files --others --exclude-standard | head -5)"
  if [ -n "$untracked" ]; then
    printf 'gates: неотслеживаемые файлы участвуют в гейтах, но не вольются:\n%s\n' "$untracked" >&2
  fi
  # Каталог сборки Cargo выбирается до запуска гейтов: строка в stderr, путь — в квитанцию
  cargo_cache_plan "$dir" "$arg_target" 0
  cargo_cache_print
  cache_note="$(cargo_cache_receipt)"
  (cd "$dir" && { [ -z "$CARGO_CACHE_PATH" ] || export CARGO_TARGET_DIR="$CARGO_CACHE_PATH"; } && "$@") || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "gates: красные (код $rc) — отпечатка нет"
    return "$rc"
  fi
  if [ "$(git -C "$dir" rev-parse HEAD)" != "$head" ] || tracked_dirty "$dir"; then
    echo "gates: за время гейтов дерево изменилось — отпечатка нет, прогони заново" >&2
    return 1
  fi
  printf 'tree=%s\nhead=%s\nat=%s\ncmd=%s\ncache=%s\n' "$tree" "$head" "$(date '+%Y-%m-%d %H:%M:%S')" "$*" "$cache_note" >"$receipt"
  if [ -n "$CARGO_CACHE_PATH" ]; then
    echo "gates: зелёные, отпечаток ${tree:0:12} записан; cargo cache: $CARGO_CACHE_PATH"
  else
    echo "gates: зелёные, отпечаток ${tree:0:12} записан; cargo cache: не задан — ${CARGO_CACHE_NOTE:-нет причины}"
  fi
}

cmd_merge() {
  local dir="" branch=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --dir) dir="${2:-}"; shift 2 ;;
      --branch) branch="${2:-}"; shift 2 ;;
      *) die "merge: неизвестный ключ $1" ;;
    esac
  done
  [ -n "$dir" ] && [ -n "$branch" ] || die "merge: нужны --dir <основное дерево> и --branch <ветка>"
  local wt receipt want have
  wt="$(git -C "$dir" worktree list --porcelain |
    awk -v b="branch refs/heads/$branch" '/^worktree /{w=substr($0, 10)} $0 == b {print w}')"
  [ -n "$wt" ] || die "merge: у ветки $branch нет worktree, а отпечаток гейтов лежит в нём — отказ"
  receipt="$(gates_receipt_file "$wt")"
  [ -f "$receipt" ] || die "merge: гейты на $branch не прогнаны через worker.sh gates — отказ"
  want="$(sed -n 's/^tree=//p' "$receipt")"
  have="$(git -C "$dir" rev-parse "refs/heads/$branch^{tree}")"
  if [ "$want" != "$have" ]; then
    die "merge: дерево $branch изменилось после гейтов (${want:0:12} → ${have:0:12}) — прогони гейты заново"
  fi
  git -C "$dir" merge --ff-only "refs/heads/$branch"
}

# Помощник-разведчик: вызывается моделью-исполнителем через Bash внутри run --allow-recruit
# Жёсткие правила: только при активном родительском рекрутинге, глубина 0, атомарный слот, read-режим ребёнка
cmd_scout() {
  local dir="" task="" focus="" effort="" max_recruits="" slots_dir="" parent="" depth=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --dir) dir="${2:-}"; shift 2 ;;
      --task) task="${2:-}"; shift 2 ;;
      --focus) focus="${2:-}"; shift 2 ;;
      --effort) effort="${2:-}"; shift 2 ;;
      -h|--help)
        printf 'использование: worker.sh scout --dir <репозиторий> --task "<задание>" [--focus "<пути>"] [--effort low|high]\n'
        printf 'вызывается только из run --mode read --allow-recruit; лимит помощников — по слотам родителя\n'
        exit 0
        ;;
      *) die "scout: неизвестный аргумент: $1" ;;
    esac
  done
  # Рекрутинг включён только в родительском запуске: все переменные обязательны, обходов нет
  parent="${BRIGADIER_RECRUIT_PARENT:-}"
  slots_dir="${BRIGADIER_RECRUIT_SLOTS_DIR:-}"
  max_recruits="${BRIGADIER_MAX_RECRUITS:-}"
  depth="${BRIGADIER_RECRUIT_DEPTH:-0}"
  if [ "${BRIGADIER_RECRUIT_ALLOW:-}" != "1" ] || [ -z "$parent" ] || [ -z "$slots_dir" ] ||
    ! [[ "$max_recruits" =~ ^[1-3]$ ]] || [ -z "$depth" ] || [ "$depth" != "0" ]; then
    die "scout: рекрутинг не включён или превышена глубина (нужен run --mode read --allow-recruit и BRIGADIER_RECRUIT_DEPTH=0)"
  fi
  need_python
  [ -n "$dir" ] || die "scout: нужен --dir <репозиторий>"
  [ -d "$dir" ] || die "scout: нет каталога $dir"
  git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "scout: $dir не git-репозиторий"
  dir="$(cd "$dir" && pwd -P)"
  [ -n "$task" ] || die "scout: --task не должен быть пустым"
  local task_len
  task_len="$(python3 -I -c 'import sys; print(len(sys.argv[1]))' "$task")" || die "scout: не посчитать длину --task"
  [ "$task_len" -le 8000 ] || die "scout: --task длиннее 8000 символов (${task_len})"
  [ -n "$effort" ] || effort="low"
  local profile efforts
  profile="$(find_profile deepseek)" || die "scout: нет профиля провайдера deepseek"
  efforts="$(prof_get "$profile" efforts)" || die "scout: в профиле deepseek нет списка efforts"
  case ",$efforts," in *",$effort,"*) ;; *) die "scout: уровень «${effort}» не из списка провайдера deepseek: $efforts" ;; esac
  mkdir -p "$slots_dir" || die "scout: не создать каталог слотов ${slots_dir}"
  # Атомарное занятие слота: mkdir падает, если каталог уже есть; слот занимается один раз на процесс
  local slot_dir="" slot_num="" i=1
  while [ "$i" -le "$max_recruits" ]; do
    if mkdir "$slots_dir/slot-$i" 2>/dev/null; then
      slot_dir="$slots_dir/slot-$i"; slot_num="$i"; break
    elif [ ! -d "$slots_dir/slot-$i" ]; then
      die "scout: слот помощника не занят: ${slots_dir}/slot-${i}"
    fi
    i=$((i + 1))
  done
  [ -n "$slot_dir" ] || die "scout: лимит помощников исчерпан (максимум ${max_recruits})"
  local brief="${slot_dir}/brief.md"
  # Бриф пишет сам скрипт, только владельцу; секретов внутри нет
  (
    umask 077
    cat >"$brief" <<EOF
Ты — read-only помощник-разведчик основного исполнителя.
Код не меняй, не коммить и не пушь: у тебя режим read, запись запрещена.
Не нанимай помощников сам (технически закрыто глубиной окружения).
Не читай секреты, .env, .git, .license и ключи.

Задача:
${task}

Пути для разведки:
${focus:-не заданы — выбери сам по задаче}

Верни компактный результат со ссылками путь:строка; полную полезную сводку верни текстом в ответе.
EOF
  ) || die "scout: не записать бриф помощника ${brief}"
  chmod 0600 "$brief" 2>/dev/null || true
  local worker_self out_file err_file rc=0
  worker_self="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/$(basename "${BASH_SOURCE[0]}")"
  out_file="$(mktemp)"; err_file="$(mktemp)"
  # Глубина 1 и связь расходов — только в env ребёнка; ключ не передаётся в argv и не печатается,
  # дочерний run берёт его штатно из окружения/связки ключей
  (
    export BRIGADIER_RECRUIT_DEPTH=1
    export BRIGADIER_PARENT_RUN_ID="$parent"
    exec bash "$worker_self" run --provider deepseek --tier cheap --effort "$effort" --mode read \
      --dir "$dir" --brief "$brief" >"$out_file" 2>"$err_file"
  ) || rc=$?
  if [ -s "$err_file" ] && [ "$rc" -ne 0 ]; then tail -n 20 "$err_file" >&2; fi
  # Ответ ребёнка — в stdout модели, хвост до 30000 символов
  python3 -I -c '
import sys
data = open(sys.argv[1], encoding="utf-8", errors="replace").read()
limit = 30000
if len(data) > limit:
    data = "...(начало вывода опущено, показан хвост)...\n" + data[-limit:]
sys.stdout.write(data)
if data and not data.endswith("\n"):
    sys.stdout.write("\n")
' "$out_file"
  local cost_text
  cost_text="$(grep '^стоимость: ' "$out_file" 2>/dev/null | tail -n 1 | sed 's/^стоимость: //; s/;.*//')"
  printf 'расход помощника: %s\n' "${cost_text:-неизвестен}"
  rm -f "$out_file" "$err_file"
  return "$rc"
}

main() {
  [ $# -ge 1 ] || { show_help; exit 1; }
  local sub="$1"
  shift
  case "$sub" in
    help|--help|-h) show_help; exit 0 ;;
    set-key) cmd_set_key "$@" ;;
    import-key) cmd_import_key "$@" ;;
    check) cmd_check "$@" ;;
    watch) cmd_watch "$@" ;;
    run) cmd_run "$@" ;;
    scout) cmd_scout "$@" ;;
    gates) cmd_gates "$@" ;;
    merge) cmd_merge "$@" ;;
    *) echo "worker.sh: неизвестная команда «${sub}» — справка: worker.sh help" >&2; exit 1 ;;
  esac
}

# Квитанция пишется на любом выходе: die, обычный итог, сигнал; cmd_run свои ловушки ставит позже и сам
trap 'receipt_on_exit' EXIT
trap 'receipt_signal 2' INT
trap 'receipt_signal 15' TERM

main "$@"
