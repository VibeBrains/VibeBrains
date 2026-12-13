#!/usr/bin/env bash
# Свой ключ DeepSeek для клиента ZCode — отдельный от общей записи связки, которую читают Kimi и Claude Code
#   zcode_key.sh set      — положить ключ: значение со stdin, в аргументах его нет; перед записью ключ проверяется на сервере
#   zcode_key.sh check    — есть ли ключ и отвечает ли он; значения в выводе нет
#   zcode_key.sh remove   — удалить запись
#   zcode_key.sh hook     — для .zshenv: печатает ключ, только если оболочка принадлежит ZCode (ZCODE_SESSION_ID)
#
# Как работает: оба исполнителя (worker.sh и kimi_worker.py) сначала смотрят переменную BRIGADIER_WORKER_DEEPSEEK_KEY,
# и только если она пуста — общую запись brigadier-worker-deepseek. Переменная ставится только в оболочке ZCode
# (по ZCODE_SESSION_ID), поэтому Kimi и Claude Code продолжают ходить по общему ключу, не меняясь.
# Ключ для ZCode: второй, созданный в кабинете DeepSeek — https://platform.deepseek.com/api_keys

set -euo pipefail

SERVICE="brigadier-worker-deepseek-zcode"
SHARED_SERVICE="brigadier-worker-deepseek"
ENV_NAME="BRIGADIER_WORKER_DEEPSEEK_KEY"
MARKER="# brigadier: свой ключ DeepSeek для ZCode"

die() { echo "zcode_key: $*" >&2; exit 1; }

read_store() {
  local service="$1" value=""
  case "$(uname -s)" in
    Darwin) value="$(security find-generic-password -s "$service" -a "$USER" -w 2>/dev/null || true)" ;;
    *) die "своя запись для ZCode сделана только для macOS" ;;
  esac
  printf '%s' "$value"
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
    die "это тот же ключ, что лежит в общей записи $SHARED_SERVICE — для ZCode нужен второй, созданный в кабинете DeepSeek"
  fi

  # `security -i` читает команды со stdin; printf — встроенная команда, значение в argv не попадает
  local out
  out="$(printf 'add-generic-password -U -s "%s" -a "%s" -w "%s"\n' "$SERVICE" "$USER" "$value" | security -i 2>&1)" ||
    die "связка macOS не приняла ключ"
  case "$out" in *rror*) die "связка macOS не приняла ключ" ;; esac
  echo "zcode_key: ключ ZCode положен в связку ($SERVICE)"
}

cmd_check() {
  local value code
  value="$(read_store "$SERVICE")"
  [ -n "$value" ] || die "записи $SERVICE нет — zcode_key.sh set"
  code="$(probe_key "$value")"
  [ "$code" = "200" ] || die "запись есть, но DeepSeek не принимает ключ (HTTP $code)"
  if [ -n "${ZCODE_SESSION_ID:-}" ]; then
    [ "${!ENV_NAME:-}" = "$value" ] || echo "zcode_key: запись есть, но $ENV_NAME в этой оболочке другая или пуста — нет строки hooks в .zshenv" >&2
  fi
  echo "zcode_key: ключ ZCode на месте, DeepSeek отвечает"
}

cmd_remove() {
  local value
  value="$(read_store "$SERVICE")"
  [ -n "$value" ] || die "записи $SERVICE нет"
  security delete-generic-password -s "$SERVICE" -a "$USER" >/dev/null 2>&1 || die "не удалось удалить запись"
  echo "zcode_key: запись $SERVICE удалена — ZCode вернётся к общему ключу"
}

# Значение для строки .zshenv: печатает ключ на stdout, чтобы оболочка взяла его подстановкой `$(…)`
# Переменная уже задана или записи нет — пустой вывод; без ошибок, чтобы не мешать запуску оболочки
cmd_hook() {
  [ -n "${ZCODE_SESSION_ID:-}" ] || return 0
  [ -z "${!ENV_NAME:-}" ] || return 0
  read_store "$SERVICE" 2>/dev/null || true
  return 0
}

case "${1:-}" in
  set) cmd_set ;;
  check) cmd_check ;;
  remove) cmd_remove ;;
  hook) cmd_hook ;;
  *) sed -n '2,8p' "$0" | sed -E 's/^# ?//'; exit 1 ;;
esac
