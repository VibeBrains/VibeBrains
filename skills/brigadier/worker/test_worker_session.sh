#!/usr/bin/env bash
# Проверка этапа 1 SMAT в worker.sh: Wake (сессия claude по --task-id/--resume) и общая доска (--board/--agent-id)
# Без сети и без настоящего claude: провайдер-пустышка и подменный claude через BRIGADIER_WORKER_CLAUDE
# Запуск: bash skills/brigadier/worker/test_worker_session.sh
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
WORKER="$HERE/worker.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "ПРОВАЛ: $*" >&2; exit 1; }
ok() { echo "ок: $*"; }

# Всё состояние теста — во временном каталоге; связка ключей и домашние файлы не читаются
export BRIGADIER_WORKER=1
export VIBEMEMORY_DIR="$TMP/vibememory"
export BRIGADIER_WORKER_LOG="$TMP/runs.jsonl"
export BRIGADIER_WORKER_LIVE="$TMP/live"
export BRIGADIER_WORKER_WORKTREES="$TMP/worktrees"
export BRIGADIER_WORKER_STATE="$TMP/state"
export BRIGADIER_WORKER_DEEPSEEK_KEY="test-key"
export BRIGADIER_WORKER_PROVIDERS="$TMP/providers"
mkdir -p "$TMP/providers"

# Профиль-пустышка: ключ берётся из переменной окружения, сеть не нужна (claude подменный)
cat >"$TMP/providers/testprov.json" <<'JSON'
{
  "name": "testprov",
  "baseUrl": "http://127.0.0.1:9",
  "secret": {"service": "brigadier-worker-testprov", "env": "BRIGADIER_WORKER_DEEPSEEK_KEY"},
  "tiers": {"cheap": {"model": "test-cheap"}, "strong": {"model": "test-strong"}},
  "efforts": ["low", "high"],
  "defaultEffort": "low",
  "maxRunUsd": 2,
  "prices": {
    "test-cheap": {"inputMiss": 0.3, "inputHit": 0.006, "output": 1.2},
    "test-strong": {"inputMiss": 1.32, "inputHit": 0.044, "output": 3.96}
  },
  "extraEnv": {}
}
JSON

cat >"$TMP/providers/deepseek.json" <<'JSON'
{
  "name": "deepseek",
  "baseUrl": "http://127.0.0.1:9",
  "secret": {"service": "brigadier-worker-deepseek", "env": "BRIGADIER_WORKER_DEEPSEEK_KEY"},
  "tiers": {"cheap": {"model": "deepseek-flash"}, "strong": {"model": "deepseek-v4-pro"}},
  "efforts": ["low", "high"],
  "defaultEffort": "high",
  "maxRunUsd": 2,
  "prices": {
    "deepseek-flash": {"inputMiss": 0.3, "inputHit": 0.006, "output": 1.2},
    "deepseek-v4-pro": {"inputMiss": 1.32, "inputHit": 0.044, "output": 3.96}
  },
  "extraEnv": {}
}
JSON

# Подменный claude: запоминает argv, stdin брифа и окружение, печатает поток (свой из FAKE_CLAUDE_EVENTS или минимальный) и выходит 0
cat >"$TMP/fake-claude" <<'FAKE'
#!/usr/bin/env bash
if [ -n "${FAKE_CLAUDE_COUNTER:-}" ]; then
  printf 'вызван\n' >>"$FAKE_CLAUDE_COUNTER"
fi
if [ -n "${FAKE_CLAUDE_ARGS_FILE:-}" ]; then
  printf '%s\n' "$@" >"$FAKE_CLAUDE_ARGS_FILE"
fi
if [ -n "${FAKE_CLAUDE_STDIN_FILE:-}" ]; then
  cat >"$FAKE_CLAUDE_STDIN_FILE"
fi
if [ -n "${FAKE_CLAUDE_ENV_FILE:-}" ]; then
  {
    printf 'BRIGADIER_WORKER=%s\n' "${BRIGADIER_WORKER:-}"
    printf 'BRIGADIER_RECRUIT_ALLOW=%s\n' "${BRIGADIER_RECRUIT_ALLOW:-}"
    printf 'BRIGADIER_RECRUIT_DEPTH=%s\n' "${BRIGADIER_RECRUIT_DEPTH:-}"
    printf 'BRIGADIER_RECRUIT_PARENT=%s\n' "${BRIGADIER_RECRUIT_PARENT:-}"
    printf 'BRIGADIER_MAX_RECRUITS=%s\n' "${BRIGADIER_MAX_RECRUITS:-}"
    printf 'BRIGADIER_RECRUIT_SLOTS_DIR=%s\n' "${BRIGADIER_RECRUIT_SLOTS_DIR:-}"
  } >"$FAKE_CLAUDE_ENV_FILE"
fi
if [ -n "${FAKE_CLAUDE_EVENTS:-}" ] && [ -f "$FAKE_CLAUDE_EVENTS" ]; then
  cat "$FAKE_CLAUDE_EVENTS"
else
  printf '%s\n' '{"type":"result","result":"ok","usage":{"input_tokens":10,"output_tokens":5}}'
fi
exit 0
FAKE
chmod +x "$TMP/fake-claude"
export BRIGADIER_WORKER_CLAUDE="$TMP/fake-claude"

# Временный git-репозиторий с одним пустым коммитом
REPO="$TMP/repo"
mkdir -p "$REPO"
git -C "$REPO" init -q || fail "git init"
git -C "$REPO" -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m "начальный коммит" ||
  fail "git commit"
BRIEF="$TMP/brief.md"
printf 'Задача (write): проверка Wake и доски\n\nСделай минимальную правку.\n' >"$BRIEF"
BASE_ARGS=(--provider testprov --tier cheap --effort low --dir "$REPO" --brief "$BRIEF")

ARGSFILE=""; STDINFILE=""; CALLSFILE=""; ENVFILE=""; OUT=""; ERR=""; RC=0
EVENTS=""       # путь к файлу потока для подменного claude; пусто — минимальный поток
reset_fake() {
  ARGSFILE="$TMP/args_$1.txt"; STDINFILE="$TMP/stdin_$1.txt"; CALLSFILE="$TMP/calls_$1.txt"; ENVFILE="$TMP/env_$1.txt"
  rm -f "$ARGSFILE" "$STDINFILE" "$CALLSFILE" "$ENVFILE"
}
invoke() { # метка, аргументы worker.sh…
  local tag="$1"
  shift
  reset_fake "$tag"
  OUT="$(FAKE_CLAUDE_ARGS_FILE="$ARGSFILE" FAKE_CLAUDE_STDIN_FILE="$STDINFILE" FAKE_CLAUDE_COUNTER="$CALLSFILE" \
    FAKE_CLAUDE_ENV_FILE="$ENVFILE" FAKE_CLAUDE_EVENTS="$EVENTS" \
    bash "$WORKER" "$@" 2>"$TMP/err_$tag.txt")"
  RC=$?
  ERR="$(cat "$TMP/err_$tag.txt" 2>/dev/null || true)"
}
fake_called() { [ -s "$CALLSFILE" ]; }
# Элемент списка через запятую: точное совпадение, а не подстрока
csv_has() { case ",$1," in *",$2,"*) return 0 ;; esac; return 1; }
# Число паттернов scout в allowed: ровно Bash(bash <путь>/worker.sh scout *) и Bash(<путь>/worker.sh scout *)
allowed_scout_count() {
  printf '%s' "$1" | tr ',' '\n' | grep -Ec '^Bash\((bash )?/.*/worker\.sh scout \*\)$' || true
}
env_has() { [ -f "$ENVFILE" ] && grep -Fxq -- "$1" "$ENVFILE"; }
arg_exact() { [ -f "$ARGSFILE" ] && grep -Fxq -- "$1" "$ARGSFILE"; }
arg_after() { # флаг -> следующая строка argv
  [ -f "$ARGSFILE" ] || return 0
  awk -v flag="$1" 'prev == flag { print; exit } { prev = $0 }' "$ARGSFILE"
}
meta_field() { # файл, поле
  python3 -I -c '
import json, sys
try:
    value = json.load(open(sys.argv[1], encoding="utf-8")).get(sys.argv[2], "")
except (OSError, ValueError):
    value = ""
print(value if isinstance(value, str) else "")
' "$1" "$2"
}

# --- Кейс 1: первый запуск с --task-id ---
invoke first run "${BASE_ARGS[@]}" --mode write --task-id task1
[ "$RC" -eq 0 ] || fail "кейс 1: запуск с --task-id упал (код $RC): $ERR"
fake_called || fail "кейс 1: подменный claude не вызван"
arg_exact --session-id || fail "кейс 1: в argv нет --session-id"
SID="$(arg_after --session-id)"
[[ "$SID" =~ ^[0-9a-fA-F-]{36}$ ]] || fail "кейс 1: --session-id не UUID: $SID"
arg_exact --no-session-persistence && fail "кейс 1: при --task-id передан --no-session-persistence"
arg_exact --add-dir || fail "кейс 1: в argv нет --add-dir доски"
BOARD="$(arg_after --add-dir)"
[ -n "$BOARD" ] || fail "кейс 1: --add-dir без значения"
[ -d "$BOARD" ] || fail "кейс 1: каталог доски не создан: $BOARD"
BOARD_REAL="$(cd "$BOARD" && pwd -P)"
[ "$BOARD_REAL" = "$(cd "$TMP/state/tasks/task1/board" 2>/dev/null && pwd -P)" ] ||
  fail "кейс 1: --add-dir не равен доске задачи: $BOARD"
META="$TMP/state/tasks/task1/meta.json"
[ -f "$META" ] || fail "кейс 1: meta.json не создан: $META"
[ "$(meta_field "$META" session_id)" = "$SID" ] || fail "кейс 1: session_id в meta не совпал с argv"
WORKDIR="$(meta_field "$META" workdir)"
[ -n "$WORKDIR" ] && [ -d "$WORKDIR" ] || fail "кейс 1: workdir из meta не существует: $WORKDIR"
[ "$WORKDIR" != "$REPO" ] || fail "кейс 1: write должен работать в worktree, а не в основном дереве"
[ -n "$(meta_field "$META" branch)" ] || fail "кейс 1: пустая ветка в meta"
[ -n "$(meta_field "$META" base_ref)" ] || fail "кейс 1: пустая base_ref в meta"
[ "$(meta_field "$META" board)" = "$BOARD" ] || fail "кейс 1: board в meta не совпал с --add-dir"
[ -n "$(meta_field "$META" agent_id)" ] || fail "кейс 1: пустой agent_id в meta"
# доска вне worktree и вне репозитория
WORK_REAL="$(cd "$WORKDIR" && pwd -P)"
REPO_REAL="$(cd "$REPO" && pwd -P)"
case "$BOARD_REAL/" in "$WORK_REAL"/*) fail "кейс 1: доска внутри worktree" ;; esac
case "$BOARD_REAL" in "$REPO_REAL" | "$REPO_REAL"/*) fail "кейс 1: доска внутри репозитория" ;; esac
printf '%s\n' "$OUT" | grep -Fq -- "task-id: task1" || fail "кейс 1: в stdout нет task-id"
printf '%s\n' "$OUT" | grep -Fq -- "board: " || fail "кейс 1: в stdout нет board:"
printf '%s\n' "$OUT" | grep -Fq -- "session: $SID (новая)" || fail "кейс 1: в stdout нет session: ... (новая)"
ok "кейс 1: первый запуск с --task-id"

# --- Кейс 2: --resume --task-id на том же task-id ---
WT_COUNT_BEFORE="$(ls -1 "$TMP/worktrees" 2>/dev/null | wc -l | tr -d ' ')"
invoke resume run "${BASE_ARGS[@]}" --mode write --task-id task1 --resume
[ "$RC" -eq 0 ] || fail "кейс 2: --resume упал (код $RC): $ERR"
fake_called || fail "кейс 2: подменный claude не вызван"
arg_exact --resume || fail "кейс 2: в argv нет --resume"
[ "$(arg_after --resume)" = "$SID" ] || fail "кейс 2: --resume не с тем же session_id: $(arg_after --resume)"
arg_exact --session-id && fail "кейс 2: при --resume передан --session-id"
arg_exact --no-session-persistence && fail "кейс 2: при --resume передан --no-session-persistence"
[ "$(arg_after --add-dir)" = "$BOARD" ] || fail "кейс 2: при --resume --add-dir не совпал с доской"
WT_COUNT_AFTER="$(ls -1 "$TMP/worktrees" 2>/dev/null | wc -l | tr -d ' ')"
[ "$WT_COUNT_BEFORE" = "$WT_COUNT_AFTER" ] || fail "кейс 2: --resume создал новый worktree"
[ "$(meta_field "$META" workdir)" = "$WORKDIR" ] || fail "кейс 2: workdir в meta изменился"
[ -f "$STDINFILE" ] || fail "кейс 2: claude не получил бриф на stdin"
grep -Fq -- "продолжение твоей же сессии" "$STDINFILE" ||
  fail "кейс 2: в бриф не попало указание о продолжении сессии"
[ "$(head -n 1 "$STDINFILE")" = "Задача (write): проверка Wake и доски" ] ||
  fail "кейс 2: первая строка брифа изменилась"
printf '%s\n' "$OUT" | grep -Fq -- "session: $SID (возобновлена)" ||
  fail "кейс 2: в stdout нет session: ... (возобновлена)"
ok "кейс 2: продолжение сессии --resume --task-id"

# --- Кейс 3: --resume с несуществующим --task-id ---
invoke noresume run "${BASE_ARGS[@]}" --mode write --task-id net-takoy --resume
[ "$RC" -ne 0 ] || fail "кейс 3: --resume с несуществующим task-id прошёл"
fake_called && fail "кейс 3: при отказе claude всё-таки вызван"
ok "кейс 3: --resume без сохранённой сессии отвергнут"

# --- Кейс 4: невалидные --task-id и --agent-id ---
for BAD in "../evil" "a..b" "плохой/ид" "пробел ид"; do
  invoke badid run "${BASE_ARGS[@]}" --mode write --task-id "$BAD"
  [ "$RC" -ne 0 ] || fail "кейс 4: невалидный --task-id «${BAD}» принят"
  fake_called && fail "кейс 4: при невалидном --task-id «${BAD}» claude вызван"
done
invoke badagent run "${BASE_ARGS[@]}" --mode read --task-id good-id --agent-id "bad__name"
[ "$RC" -ne 0 ] || fail "кейс 4: невалидный --agent-id с __ принят"
fake_called && fail "кейс 4: при невалидном --agent-id claude вызван"
ok "кейс 4: невалидные --task-id и --agent-id отвергнуты до запуска"

# --- Кейс 5: --board внутри --dir (репозитория) ---
invoke boardin run --provider testprov --tier cheap --effort low --mode read --dir "$REPO" --brief "$BRIEF" \
  --board "$REPO/board"
[ "$RC" -ne 0 ] || fail "кейс 5: доска внутри --dir принята"
fake_called && fail "кейс 5: при доске внутри --dir claude вызван"
[ ! -e "$REPO/board" ] || fail "кейс 5: внутри репозитория остался каталог доски"
ok "кейс 5: доска внутри рабочего каталога отвергнута"

# --- Кейс 6: обычный запуск без --task-id и --board ---
invoke plain run --provider testprov --tier cheap --effort low --mode read --dir "$REPO" --brief "$BRIEF"
[ "$RC" -eq 0 ] || fail "кейс 6: обычный запуск упал (код $RC): $ERR"
fake_called || fail "кейс 6: подменный claude не вызван"
arg_exact --no-session-persistence || fail "кейс 6: без --task-id нет --no-session-persistence"
arg_exact --session-id && fail "кейс 6: без --task-id передан --session-id"
arg_exact --add-dir && fail "кейс 6: без доски передан --add-dir"
arg_exact --resume && fail "кейс 6: без --resume передан --resume"
ok "кейс 6: обратная совместимость без --task-id и --board"

# --- Кейс 7: без --allow-recruit — Agent/Task в denied, scout не разрешён, env рекрутинга нет ---
EVENTS=""
invoke recru0 run "${BASE_ARGS[@]}" --mode read
[ "$RC" -eq 0 ] || fail "кейс 7: read без --allow-recruit упал (код $RC): $ERR"
fake_called || fail "кейс 7: подменный claude не вызван"
ALLOWED="$(arg_after --allowedTools)"; DENIED="$(arg_after --disallowedTools)"
csv_has "$DENIED" Agent || fail "кейс 7: без --allow-recruit Agent не в denied: $DENIED"
csv_has "$DENIED" Task || fail "кейс 7: без --allow-recruit Task не в denied: $DENIED"
[ "$(allowed_scout_count "$ALLOWED")" = "0" ] || fail "кейс 7: без --allow-recruit в allowed есть scout: $ALLOWED"
env_has "BRIGADIER_WORKER=1" || fail "кейс 7: в env claude нет BRIGADIER_WORKER=1"
env_has "BRIGADIER_RECRUIT_ALLOW=1" && fail "кейс 7: без --allow-recruit в env есть BRIGADIER_RECRUIT_ALLOW=1"
printf '%s\n' "$OUT" | grep -Fq -- "рекруты: использовано" && fail "кейс 7: без --allow-recruit в stdout есть счётчик рекрутов"
ok "кейс 7: без --allow-recruit Agent/Task запрещены, scout не разрешён, env чистый"

# --- Кейс 8: --allow-recruit в read: scout в allowed, Agent/Task в denied, env рекрутинга, слоты вне worktree ---
invoke recru1 run "${BASE_ARGS[@]}" --mode read --allow-recruit --max-recruits 2
[ "$RC" -eq 0 ] || fail "кейс 8: --allow-recruit в read упал (код $RC): $ERR"
fake_called || fail "кейс 8: подменный claude не вызван"
ALLOWED="$(arg_after --allowedTools)"; DENIED="$(arg_after --disallowedTools)"
[ "$(allowed_scout_count "$ALLOWED")" = "2" ] || fail "кейс 8: в allowed не два паттерна scout: $ALLOWED"
printf '%s' "$ALLOWED" | tr ',' '\n' | grep -Fq 'Bash(*)' && fail "кейс 8: в allowed появился широкий Bash(*): $ALLOWED"
csv_has "$DENIED" Agent || fail "кейс 8: Agent пропал из denied: $DENIED"
csv_has "$DENIED" Task || fail "кейс 8: Task пропал из denied: $DENIED"
for keep in Edit Write NotebookEdit WebFetch WebSearch; do
  csv_has "$DENIED" "$keep" || fail "кейс 8: из denied пропал ${keep}: $DENIED"
done
grep -Fq -- "субагентов не запускай" "$ARGSFILE" && fail "кейс 8: в системном промпте остался запрет субагентов"
grep -Fq -- "scout --dir" "$ARGSFILE" || fail "кейс 8: в системном промпте нет команды scout"
grep -Fq -- "Максимум 2 помощников" "$ARGSFILE" || fail "кейс 8: в системном промпте нет лимита помощников"
env_has "BRIGADIER_RECRUIT_ALLOW=1" || fail "кейс 8: в env нет BRIGADIER_RECRUIT_ALLOW=1"
env_has "BRIGADIER_RECRUIT_DEPTH=0" || fail "кейс 8: в env нет BRIGADIER_RECRUIT_DEPTH=0"
env_has "BRIGADIER_MAX_RECRUITS=2" || fail "кейс 8: в env нет BRIGADIER_MAX_RECRUITS=2"
PARENT_ID="$(sed -n 's/^BRIGADIER_RECRUIT_PARENT=//p' "$ENVFILE")"
[ -n "$PARENT_ID" ] || fail "кейс 8: в env пустой BRIGADIER_RECRUIT_PARENT"
SLOTS_DIR="$(sed -n 's/^BRIGADIER_RECRUIT_SLOTS_DIR=//p' "$ENVFILE")"
[ -n "$SLOTS_DIR" ] && [ -d "$SLOTS_DIR" ] || fail "кейс 8: каталог слотов не создан: $SLOTS_DIR"
SLOTS_REAL="$(cd "$SLOTS_DIR" && pwd -P)"
REPO_REAL="$(cd "$REPO" && pwd -P)"
case "$SLOTS_REAL/" in "$REPO_REAL"/*) fail "кейс 8: слоты внутри репозитория: $SLOTS_REAL" ;; esac
printf '%s\n' "$OUT" | grep -Fq -- "рекруты: использовано 0 из 2" || fail "кейс 8: в stdout нет строки о рекрутах: $OUT"
printf '%s\n' "$OUT" | grep -Fq -- 'расход рекрутов: $0.0000' || fail "кейс 8: в stdout нет расхода рекрутов: $OUT"
grep -Fq -- '"recruitsUsed": 0' "$BRIGADIER_WORKER_LOG" || fail "кейс 8: в журнале нет recruitsUsed"
grep -Fq -- '"parentRunId"' "$BRIGADIER_WORKER_LOG" && fail "кейс 8: у родительского запуска появился parentRunId"
ok "кейс 8: --allow-recruit разрешает только scout и экспортирует env рекрутинга"

# --- Кейс 9: --allow-recruit с --mode write — отказ до вызова claude ---
invoke recru_w run "${BASE_ARGS[@]}" --mode write --allow-recruit
[ "$RC" -ne 0 ] || fail "кейс 9: --allow-recruit с --mode write принят"
fake_called && fail "кейс 9: при отказе claude всё-таки вызван"
ok "кейс 9: --allow-recruit с --mode write отвергнут до запуска"

# --- Кейс 10: вложенный уровень (BRIGADIER_RECRUIT_DEPTH=1) — отказ ---
export BRIGADIER_RECRUIT_DEPTH=1
invoke recru_d run "${BASE_ARGS[@]}" --mode read --allow-recruit
unset BRIGADIER_RECRUIT_DEPTH
[ "$RC" -ne 0 ] || fail "кейс 10: --allow-recruit при BRIGADIER_RECRUIT_DEPTH=1 принят"
fake_called && fail "кейс 10: при отказе по глубине claude всё-таки вызван"
ok "кейс 10: вложенный рекрутинг отвергнут до запуска"

# --- Кейс 11: невалидный --max-recruits (0 и 4) — отказ ---
for BADN in 0 4; do
  invoke "badmax$BADN" run "${BASE_ARGS[@]}" --mode read --allow-recruit --max-recruits "$BADN"
  [ "$RC" -ne 0 ] || fail "кейс 11: --max-recruits ${BADN} принят"
  fake_called && fail "кейс 11: при --max-recruits ${BADN} claude вызван"
done
ok "кейс 11: --max-recruits 0 и 4 отвергнуты до запуска"

# --- Кейс 12: scout напрямую без env рекрутинга — отказ, worker.sh run не вызывается ---
LOG_BEFORE="$(wc -l <"$BRIGADIER_WORKER_LOG" 2>/dev/null | tr -d ' ' || echo 0)"
unset BRIGADIER_RECRUIT_ALLOW BRIGADIER_RECRUIT_SLOTS_DIR BRIGADIER_MAX_RECRUITS BRIGADIER_RECRUIT_PARENT BRIGADIER_RECRUIT_DEPTH
BRIGADIER_RECRUIT_DEPTH=0 invoke scout_noenv scout --dir "$REPO" --task "прочитай alpha.txt"
[ "$RC" -eq 1 ] || fail "кейс 12: scout без env вернул код $RC, ожидался 1"
fake_called && fail "кейс 12: scout без env всё-таки вызвал claude"
printf '%s\n' "$ERR" | grep -Fq -- "рекрутинг не включён или превышена глубина" ||
  fail "кейс 12: нет понятной ошибки отказа: $ERR"
LOG_AFTER="$(wc -l <"$BRIGADIER_WORKER_LOG" 2>/dev/null | tr -d ' ' || echo 0)"
[ "$LOG_BEFORE" = "$LOG_AFTER" ] || fail "кейс 12: scout без env сделал запись в журнал запусков"
ok "кейс 12: scout без env рекрутинга отвергнут до запуска"

# --- Кейс 13: scout при глубине 1, пустом --task и --help ---
SLOTS13="$TMP/state/recruit-runs/scout13/slots"
BRIGADIER_RECRUIT_ALLOW=1 BRIGADIER_RECRUIT_SLOTS_DIR="$SLOTS13" BRIGADIER_MAX_RECRUITS=1 \
  BRIGADIER_RECRUIT_PARENT=parent13 BRIGADIER_RECRUIT_DEPTH=1 \
  invoke scout_depth scout --dir "$REPO" --task "разведка"
[ "$RC" -eq 1 ] || fail "кейс 13: scout при глубине 1 вернул код $RC"
fake_called && fail "кейс 13: scout при глубине 1 вызвал claude"
printf '%s\n' "$ERR" | grep -Fq -- "рекрутинг не включён или превышена глубина" ||
  fail "кейс 13: нет причины отказа по глубине: $ERR"
BRIGADIER_RECRUIT_ALLOW=1 BRIGADIER_RECRUIT_SLOTS_DIR="$SLOTS13" BRIGADIER_MAX_RECRUITS=1 \
  BRIGADIER_RECRUIT_PARENT=parent13 BRIGADIER_RECRUIT_DEPTH=0 \
  invoke scout_empty scout --dir "$REPO" --task ""
[ "$RC" -eq 1 ] || fail "кейс 13: scout с пустым --task вернул код $RC"
fake_called && fail "кейс 13: scout с пустым --task вызвал claude"
printf '%s\n' "$ERR" | grep -Fq -- "--task не должен быть пустым" || fail "кейс 13: нет ошибки про пустой --task: $ERR"
[ ! -e "$SLOTS13/slot-1" ] || fail "кейс 13: отклонённый вызов занял слот"
invoke scout_help scout --help
[ "$RC" -eq 0 ] || fail "кейс 13: scout --help вернул код $RC"
printf '%s\n' "$OUT" | grep -Fq -- "scout --dir" || fail "кейс 13: scout --help без строки использования"
ok "кейс 13: scout при глубине 1, пустом --task и --help отработали верно"

# --- Кейс 14: scout — лимит слотов исчерпан, отказ без вызова API ---
SLOTS14="$TMP/state/recruit-runs/scout14/slots"
mkdir -p "$SLOTS14/slot-1"
LOG_BEFORE="$(wc -l <"$BRIGADIER_WORKER_LOG" 2>/dev/null | tr -d ' ' || echo 0)"
BRIGADIER_RECRUIT_ALLOW=1 BRIGADIER_RECRUIT_SLOTS_DIR="$SLOTS14" BRIGADIER_MAX_RECRUITS=1 \
  BRIGADIER_RECRUIT_PARENT=parent14 BRIGADIER_RECRUIT_DEPTH=0 \
  invoke scout_full scout --dir "$REPO" --task "разведка"
[ "$RC" -eq 1 ] || fail "кейс 14: scout при занятом слоте вернул код $RC"
fake_called && fail "кейс 14: при исчерпанном лимите claude всё-таки вызван"
printf '%s\n' "$ERR" | grep -Fq -- "лимит помощников исчерпан (максимум 1)" ||
  fail "кейс 14: нет ошибки лимита слотов: $ERR"
LOG_AFTER="$(wc -l <"$BRIGADIER_WORKER_LOG" 2>/dev/null | tr -d ' ' || echo 0)"
[ "$LOG_BEFORE" = "$LOG_AFTER" ] || fail "кейс 14: отказ по лимиту сделал запись в журнал запусков"
ok "кейс 14: лимит слотов отказывает до запуска помощника"

# --- Кейс 15: scout занимает слот, пишет бриф 0600 и зовёт дочерний run с parentRunId ---
SLOTS15="$TMP/state/recruit-runs/scout15/slots"
BRIGADIER_RECRUIT_ALLOW=1 BRIGADIER_RECRUIT_SLOTS_DIR="$SLOTS15" BRIGADIER_MAX_RECRUITS=2 \
  BRIGADIER_RECRUIT_PARENT=parent15 BRIGADIER_RECRUIT_DEPTH=0 \
  invoke scout_ok scout --dir "$REPO" --task "Прочитай alpha.txt" --focus "alpha.txt"
[ "$RC" -eq 0 ] || fail "кейс 15: scout с подменным дочерним claude упал (код $RC): $ERR"
[ -d "$SLOTS15/slot-1" ] || fail "кейс 15: слот-1 не занят"
[ ! -e "$SLOTS15/slot-2" ] || fail "кейс 15: зря занят слот-2"
BRIEF15="$SLOTS15/slot-1/brief.md"
[ -f "$BRIEF15" ] || fail "кейс 15: бриф помощника не записан"
MODE15="$(python3 -I -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$BRIEF15")"
[ "$MODE15" = "0o600" ] || fail "кейс 15: права брифа не 0600: $MODE15"
grep -Fq -- "Прочитай alpha.txt" "$BRIEF15" || fail "кейс 15: в брифе нет задачи"
grep -Fq -- "alpha.txt" "$BRIEF15" || fail "кейс 15: в брифе нет путей разведки"
grep -Fq -- "Не нанимай помощников сам" "$BRIEF15" || fail "кейс 15: в брифе нет запрета вложенного рекрутинга"
grep -Fq -- "test-key" "$BRIEF15" && fail "кейс 15: в бриф попал ключ"
printf '%s\n' "$OUT" | grep -Fq -- "ok" || fail "кейс 15: в stdout scout нет ответа ребёнка: $OUT"
printf '%s\n' "$OUT" | grep -Eq '^расход помощника: \$' || fail "кейс 15: в stdout scout нет строки расхода: $OUT"
grep -Eq '"parentRunId": *"parent15"' "$BRIGADIER_WORKER_LOG" || fail "кейс 15: в журнале нет строки ребёнка с parentRunId"
ok "кейс 15: scout занимает слот, пишет бриф и связывает расход с parentRunId"

echo "все проверки прошли"
exit 0
