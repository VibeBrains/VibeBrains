#!/usr/bin/env bash
# Проверка единой справки worker.sh, heavy и zcode_key.sh: help/--help/-h дают одинаковый вывод и код 0,
# без аргументов — та же справка в stdout и код 1, неизвестная команда — подсказка про help в stderr и код 1,
# каждая команда из последнего case-блока названа в справке
# Запуск: bash skills/brigadier/worker/test_help.sh
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
WORKER="$ROOT/worker/worker.sh"
HEAVY="$ROOT/heavy/heavy"
ZCODE="$ROOT/worker/zcode_key.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
# heavy создаёт каталог очереди; уводим его из пользовательского кэша
export HEAVY_DIR="$TMP/heavy"

fail() { echo "ПРОВАЛ: $*" >&2; exit 1; }

check_eq() { # описание, ожидаемое, фактическое
  [ "$2" = "$3" ] || fail "$1: ожидалось «$2», получено «$3»"
}

# Последний блок case … esac: от последней строки-заголовка case (кончается на in) до строки esac
# Однострочные case … esac пропускаются: у них заголовок не кончается на in
last_case_block() {
  awk '
    { lines[NR] = $0 }
    /^[[:space:]]*case[[:space:]].*[[:space:]]in[[:space:]]*$/ { start = NR }
    /^[[:space:]]*esac[[:space:]]*$/ && start { block_start = start; block_end = NR; start = 0 }
    END { for (i = block_start; i <= block_end; i++) print lines[i] }
  ' "$1"
}

# Метки команд блока: строки вида «метка|метка) …», без help/-h/--help/*)/пустых
case_labels() {
  awk '
    /^[[:space:]]*#/ { next }
    /\)/ {
      line = $0
      sub(/^[[:space:]]*/, "", line)
      sub(/\).*/, "", line)
      n = split(line, parts, "[|]")
      for (i = 1; i <= n; i++) {
        label = parts[i]
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", label)
        if (label == "" || label == "*" || label == "help" || label == "-h" || label == "--help") continue
        print label
      }
    }
  ' "$1"
}

# Вызов инструмента: RC, OUT, ERR; stderr — во временный файл
run_tool() { # путь, аргументы…
  local tool="$1"
  shift
  OUT="$(bash "$tool" "$@" 2>"$TMP/err")"
  RC=$?
  ERR="$(cat "$TMP/err")"
}

check_tool() { # путь, имя для подсказки
  local tool="$1" name="$2"
  local help_out dashdash_out h_out label head_line

  # Справка: три равнозначных вызова, код 0, вывод одинаковый
  run_tool "$tool" help
  check_eq "$name help: код" "0" "$RC"
  help_out="$OUT"
  run_tool "$tool" --help
  check_eq "$name --help: код" "0" "$RC"
  dashdash_out="$OUT"
  run_tool "$tool" -h
  check_eq "$name -h: код" "0" "$RC"
  h_out="$OUT"
  check_eq "$name: help и --help одинаковы" "$help_out" "$dashdash_out"
  check_eq "$name: help и -h одинаковы" "$help_out" "$h_out"

  # Справка напечатана из шапки, а не только из подвала
  head_line="$(sed -n '2s/^# //p' "$tool")"
  [ -n "$head_line" ] || fail "$name: во второй строке нет шапки-комментария"
  printf '%s\n' "$help_out" | grep -Fq -- "$head_line" ||
    fail "$name: в справке нет строки из шапки «${head_line}»"

  # Каждая метка последнего case-блока названа в справке
  last_case_block "$tool" >"$TMP/case"
  case_labels "$TMP/case" >"$TMP/labels"
  [ -s "$TMP/labels" ] || fail "$name: в последнем case-блоке нет меток команд"
  while IFS= read -r label; do
    printf '%s\n' "$help_out" | grep -Fq -- "$label" ||
      fail "$name: метка «${label}» не упомянута в справке"
  done <"$TMP/labels"
  echo "ок: $name — команды из case-блока названы в справке"

  # Без аргументов: та же справка в stdout, код 1
  run_tool "$tool"
  check_eq "$name без аргументов: код" "1" "$RC"
  check_eq "$name без аргументов: та же справка" "$help_out" "$OUT"
  echo "ок: $name — без аргументов печатает справку и код 1"

  # Неизвестная команда: код 1 и подсказка про help в stderr
  run_tool "$tool" __no-such-command__
  check_eq "$name неизвестная команда: код" "1" "$RC"
  printf '%s\n' "$ERR" | grep -Fq -- "help" ||
    fail "$name неизвестная команда: в stderr нет подсказки про help: $ERR"
  echo "ок: $name — неизвестная команда подсказывает help"
}

# Имя переменной перед закрывающей «ёлочкой» — только в фигурных скобках
# bash 3.2 (macOS) включает первый байт закрывающей ёлочки в имя переменной: unbound variable вместо сообщения об ошибке
for tool in "$WORKER" "$HEAVY" "$ZCODE" "$HERE/test_help.sh"; do
  if grep -nE '«\$[A-Za-z_]' "$tool" >/dev/null; then
    fail "$(basename "$tool"): переменная перед «»» без фигурных скобок: $(grep -nE '«\$[A-Za-z_]' "$tool" | cut -d: -f1 | tr '\n' ',' )"
  fi
done
echo "ок: перед закрывающей «ёлочкой» все переменные в фигурных скобках"

# Подвал «Соседние инструменты» одинаков у всех трёх инструментов: он повторён в файлах и может разойтись
footer() { bash "$1" help | sed -n '/^Соседние инструменты навыка:/,$p'; }
FOOTER="$(footer "$WORKER")"
[ "$(printf '%s\n' "$FOOTER" | wc -l)" -ge 5 ] || fail "подвал справки worker.sh короче пяти строк"
for tool in "$HEAVY" "$ZCODE"; do
  check_eq "$(basename "$tool"): подвал как у worker.sh" "$FOOTER" "$(footer "$tool")"
done
echo "ок: подвал «Соседние инструменты» одинаков у трёх инструментов"

# Выбор по модели сессии: свой ключ получают только сессии ZCode на провайдерах из списка
# Временная запись связки с пустышкой и временная база журнала; настоящие записи не читаются и не пишутся
if command -v security >/dev/null 2>&1 && command -v sqlite3 >/dev/null 2>&1; then
  TEST_SERVICE="brigadier-worker-deepseek-zcode-test-$$"
  TEST_KEY="test-key-value-$$"
  TEST_DB="$TMP/zcode.db"
  cleanup_test_key() { security delete-generic-password -s "$TEST_SERVICE" -a "$USER" >/dev/null 2>&1 || true; }
  trap 'rm -rf "$TMP"; cleanup_test_key' EXIT
  cleanup_test_key
  printf 'add-generic-password -U -s "%s" -a "%s" -w "%s"\n' "$TEST_SERVICE" "$USER" "$TEST_KEY" | security -i >/dev/null 2>&1 ||
    fail "не удалось создать временную запись связки"
  sqlite3 "$TEST_DB" "CREATE TABLE model_usage (session_id text, provider_id text, model_id text, started_at integer);
    INSERT INTO model_usage VALUES ('s-glm','zai-api','GLM-5.4',1),('s-kimi','kimi-code-intl','k3.1-pro',1);"
  # Вывод hook для сессии: база и список провайдеров — через окружение, переменная ключа снята
  hook_for() { # сессия, база, список
    env -u BRIGADIER_WORKER_DEEPSEEK_KEY ZCODE_SESSION_ID="$1" ZCODE_DB="$2" \
      BRIGADIER_ZCODE_KEY_PROVIDERS="$3" BRIGADIER_ZCODE_KEY_SERVICE="$TEST_SERVICE" bash "$ZCODE" hook
  }
  check_eq "сессия на модели из списка получает свой ключ" "$TEST_KEY" "$(hook_for s-glm "$TEST_DB" zai-api)"
  check_eq "сессия ZCode на другой модели ключ не получает" "" "$(hook_for s-kimi "$TEST_DB" zai-api)"
  check_eq "неизвестная сессия ключ не получает" "" "$(hook_for s-nobody "$TEST_DB" zai-api)"
  check_eq "нет базы журнала — ключ не выдаётся" "" "$(hook_for s-glm "$TMP/no.db" zai-api)"
  check_eq "сессия вне ZCode ключ не получает" "" "$(env -u BRIGADIER_WORKER_DEEPSEEK_KEY -u ZCODE_SESSION_ID ZCODE_DB="$TEST_DB" BRIGADIER_ZCODE_KEY_SERVICE="$TEST_SERVICE" bash "$ZCODE" hook)"
  check_eq "список провайдеров переопределяется" "$TEST_KEY" "$(hook_for s-kimi "$TEST_DB" kimi-code-intl)"
  check_eq "по переопределённому списку другая модель ключ не получает" "" "$(hook_for s-glm "$TEST_DB" kimi-code-intl)"
  # Переменная уже задана — hook молчит: строка .zshenv оставляет её как есть
  check_eq "уже заданная переменная не перебивается" "" "$(env BRIGADIER_WORKER_DEEPSEEK_KEY=ручное ZCODE_SESSION_ID=s-glm ZCODE_DB="$TEST_DB" BRIGADIER_ZCODE_KEY_SERVICE="$TEST_SERVICE" bash "$ZCODE" hook)"
  echo "ок: свой ключ получают только сессии ZCode на моделях из списка"

  # current: называет ключ и причину, значения ключа в выводе нет
  current_for() { # сессия
    env -u BRIGADIER_WORKER_DEEPSEEK_KEY ZCODE_SESSION_ID="$1" ZCODE_DB="$TEST_DB" \
      BRIGADIER_ZCODE_KEY_SERVICE="$TEST_SERVICE" bash "$ZCODE" current
  }
  OUT="$(current_for s-glm)"
  printf '%s\n' "$OUT" | grep -Fq -- "ключ из своей записи $TEST_SERVICE" || fail "current: сессии на модели из списка не названа своя запись"
  printf '%s\n' "$OUT" | grep -Fq -- "GLM-5.4" || fail "current: не названа модель сессии"
  OUT="$(current_for s-kimi)"
  printf '%s\n' "$OUT" | grep -Fq -- "ключ из общей записи" || fail "current: сессии на другой модели не названа общая запись"
  OUT="$(current_for s-nobody)"
  printf '%s\n' "$OUT" | grep -Fq -- "не найдена" || fail "current: неизвестная сессия не названа неизвестной"
  printf '%s\n' "$OUT" | grep -Fq -- "$TEST_KEY" && fail "current: в выводе есть значение ключа"
  OUT="$(env BRIGADIER_WORKER_DEEPSEEK_KEY="$TEST_KEY" ZCODE_SESSION_ID=s-glm ZCODE_DB="$TEST_DB" BRIGADIER_ZCODE_KEY_SERVICE="$TEST_SERVICE" bash "$ZCODE" current)"
  printf '%s\n' "$OUT" | grep -Fq -- "свой" || fail "current: заданная своя переменная не распознана"
  printf '%s\n' "$OUT" | grep -Fq -- "$TEST_KEY" && fail "current: в выводе есть значение ключа"
  echo "ок: current называет ключ и причину без значения ключа"
else
  echo "пропущено: выбор по модели сессии (нужны security и sqlite3)"
fi

check_tool "$WORKER" worker.sh
check_tool "$HEAVY" heavy
check_tool "$ZCODE" zcode_key.sh

echo "всё прошло"
