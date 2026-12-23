#!/usr/bin/env bash
# Свой ключ DeepSeek для сессий ZCode на заданных моделях — отдельный от общей записи связки
#
# Команды:
#   zcode_key.sh set — положить ключ: значение со stdin, в аргументах его нет; перед записью ключ проверяется на сервере
#   zcode_key.sh check — есть ли ключ и отвечает ли он; значения в выводе нет
#   zcode_key.sh current — какой ключ достанется исполнителю в этой оболочке и почему; значения в выводе нет
#   zcode_key.sh remove — удалить запись
#   zcode_key.sh hook — для .zshenv: печатает ключ, только если оболочка принадлежит подходящей сессии ZCode
#
# Когда применять:
#   Несколько агентов дёргают DeepSeek одним ключом, а учёт расходов и лимиты хотят развести
#   Свой ключ получают сессии ZCode, работающие на моделях из списка PROVIDERS (по умолчанию zai-api — GLM)
#   Сессия ZCode на другой модели (например Kimi) идёт по общей записи, как Kimi CLI, Claude Code и терминал
#
# Как работает: оба исполнителя сначала смотрят переменную BRIGADIER_WORKER_DEEPSEEK_KEY,
# и только если она пуста — общую запись brigadier-worker-deepseek. Переменная ставится только в оболочке ZCode
# и только если сессия работает на модели из списка; модель сессии берётся из журнала ZCode (база sqlite).
# Отличать по одному приложению нельзя: в ZCode работают и GLM, и Kimi, у обеих сессий есть ZCODE_SESSION_ID
# Ключ для ZCode: второй, созданный в кабинете DeepSeek — https://platform.deepseek.com/api_keys
#
# Настройки окружением: BRIGADIER_ZCODE_KEY_PROVIDERS (список провайдеров через запятую), ZCODE_DB (база журнала ZCode)

set -euo pipefail

# Запись связки; BRIGADIER_ZCODE_KEY_SERVICE нужен только тесту
SERVICE="${BRIGADIER_ZCODE_KEY_SERVICE:-brigadier-worker-deepseek-zcode}"
SHARED_SERVICE="brigadier-worker-deepseek"
ENV_NAME="BRIGADIER_WORKER_DEEPSEEK_KEY"
# Провайдеры ZCode, сессии на которых получают свой ключ; можно переопределить окружением
PROVIDERS="${BRIGADIER_ZCODE_KEY_PROVIDERS:-zai-api}"
ZCODE_DB="${ZCODE_DB:-$HOME/.zcode/cli/db/db.sqlite}"

die() { echo "zcode_key: $*" >&2; exit 1; }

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

read_store() {
  local service="$1" value=""
  case "$(uname -s)" in
    Darwin) value="$(security find-generic-password -s "$service" -a "$USER" -w 2>/dev/null || true)" ;;
    *) die "своя запись сделана только для macOS" ;;
  esac
  printf '%s' "$value"
}

# Модель сессии ZCode: «провайдер|модель» последнего запроса этой сессии из журнала ZCode
# Нет сессии, базы или sqlite3, база не открылась — пусто: сессия считается неизвестной
session_model() {
  local session="${ZCODE_SESSION_ID:-}" out=""
  case "$session" in *[!A-Za-z0-9_-]*|"") return 0 ;; esac
  [ -r "$ZCODE_DB" ] && command -v sqlite3 >/dev/null 2>&1 || return 0
  out="$(sqlite3 -cmd ".timeout 300" "file:$ZCODE_DB?mode=ro" \
    "SELECT provider_id || '|' || model_id FROM model_usage WHERE session_id='$session' ORDER BY started_at DESC LIMIT 1;" \
    2>/dev/null || true)"
  printf '%s' "$out"
}

# Получает ли сессия этой оболочки свой ключ: код 0 — да
session_gets_own_key() {
  local provider="${1%%|*}" pattern
  [ -n "$provider" ] || return 1
  IFS=',' read -ra patterns <<<"$PROVIDERS"
  for pattern in "${patterns[@]}"; do
    case "$provider" in "$pattern") return 0 ;; esac
  done
  return 1
}

# Проверка ключа на сервере: код HTTP списка моделей; ключ идёт curl через stdin, в argv его нет
probe_key() {
  local key="$1"
  printf 'Authorization: Bearer %s\n' "$key" | curl -sS -o /dev/null -w '%{http_code}' -m 20 -H @- https://api.deepseek.com/models
}

cmd_set() {
  local value shared
  IFS= read -r value || true
  [ -n "$value" ] || die "пустой ключ"
  case "$value" in *[[:space:]]*) die "в ключе есть пробел" ;; esac
  case "$value" in *\'*|*\"*|*\\*) die "в ключе недопустимый символ" ;; esac

  local code
  code="$(probe_key "$value")"
  [ "$code" = "200" ] || die "DeepSeek не принял ключ (HTTP $code) — в связку не записано"

  shared="$(read_store "$SHARED_SERVICE")"
  if [ -n "$shared" ] && [ "$shared" = "$value" ]; then
    die "это тот же ключ, что лежит в общей записи $SHARED_SERVICE — здесь нужен второй, созданный в кабинете DeepSeek"
  fi

  # `security -i` читает команды со stdin; printf — встроенная команда, значение в argv не попадает
  local out
  out="$(printf 'add-generic-password -U -s "%s" -a "%s" -w "%s"\n' "$SERVICE" "$USER" "$value" | security -i 2>&1)" ||
    die "связка macOS не приняла ключ"
  case "$out" in *rror*) die "связка macOS не приняла ключ" ;; esac
  echo "zcode_key: ключ положен в связку ($SERVICE)"
}

cmd_check() {
  local value code
  value="$(read_store "$SERVICE")"
  [ -n "$value" ] || die "записи $SERVICE нет — zcode_key.sh set"
  code="$(probe_key "$value")"
  [ "$code" = "200" ] || die "запись есть, но DeepSeek не принимает ключ (HTTP $code)"
  echo "zcode_key: запись на месте, DeepSeek отвечает; свой ключ получают сессии ZCode на провайдерах: $PROVIDERS"
}

# Какой ключ достанется исполнителю в этой оболочке и почему; диагностика «чей ключ работает»
cmd_current() {
  local model own="" verdict
  model="$(session_model)"
  if [ -z "${ZCODE_SESSION_ID:-}" ]; then
    echo "zcode_key: оболочка вне ZCode — сессии нет"
  elif [ -z "$model" ]; then
    echo "zcode_key: сессия ${ZCODE_SESSION_ID} — модель в журнале ZCode не найдена, сессия считается неизвестной"
  else
    echo "zcode_key: сессия ${ZCODE_SESSION_ID} — ${model%%|*}, модель ${model#*|}"
  fi
  if session_gets_own_key "$model"; then
    own="ключ из своей записи $SERVICE"
  else
    own="ключ из общей записи $SHARED_SERVICE"
  fi
  if [ -n "${!ENV_NAME:-}" ]; then
    if [ "${!ENV_NAME}" = "$(read_store "$SERVICE")" ]; then
      verdict="свой — переменная $ENV_NAME уже задана и равна записи $SERVICE"
    elif [ "${!ENV_NAME}" = "$(read_store "$SHARED_SERVICE")" ]; then
      verdict="общий — переменная $ENV_NAME задана и равна записи $SHARED_SERVICE"
    else
      verdict="переменная $ENV_NAME задана извне и не совпадает ни с одной записью"
    fi
  else
    verdict="исполнитель возьмёт ${own}"
  fi
  echo "zcode_key: ключ в этой оболочке — $verdict"
}

cmd_remove() {
  local value
  value="$(read_store "$SERVICE")"
  [ -n "$value" ] || die "записи $SERVICE нет"
  security delete-generic-password -s "$SERVICE" -a "$USER" >/dev/null 2>&1 || die "не удалось удалить запись"
  echo "zcode_key: запись $SERVICE удалена — сессии вернутся к общему ключу"
}

# Значение для строки .zshenv: печатает ключ на stdout, чтобы оболочка взяла его подстановкой `$(…)`
# Переменная уже задана, это не подходящая сессия ZCode или записи нет — пустой вывод; без ошибок, чтобы не мешать запуску оболочки
cmd_hook() {
  [ -n "${ZCODE_SESSION_ID:-}" ] || return 0
  [ -z "${!ENV_NAME:-}" ] || return 0
  session_gets_own_key "$(session_model)" || return 0
  read_store "$SERVICE" 2>/dev/null || true
  return 0
}

[ $# -ge 1 ] || { show_help; exit 1; }
case "$1" in
  help|--help|-h) show_help; exit 0 ;;
  set) cmd_set ;;
  check) cmd_check ;;
  current) cmd_current ;;
  remove) cmd_remove ;;
  hook) cmd_hook ;;
  *) echo "zcode_key.sh: неизвестная команда «$1» — справка: zcode_key.sh help" >&2; exit 1 ;;
esac
