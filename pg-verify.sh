#!/usr/bin/env bash
# Ночная проверка последнего дампа: свежесть, полное чтение, пробное восстановление
# на отдельном сервере и сверка содержимого с боевой базой. Результат — метрики для Prometheus.
set -uo pipefail

DB=${DB:-shop}                                   # какую базу проверяем
DIR=${DIR:-/backup/pg}                           # где лежат дампы
PROD=${PROD:-"host=db1 dbname=$DB"}              # боевая база, только чтение
TEST=${TEST:-"host=localhost"}                   # сервер для пробного восстановления (не боевой!)
TABLE=${TABLE:-orders}; TS=${TS:-created_at}     # ключевая таблица и колонка с датой записи
MAX_FILE_AGE_H=${MAX_FILE_AGE_H:-26}             # дамп не старше, часов
MAX_DATA_AGE_H=${MAX_DATA_AGE_H:-26}             # последняя запись в дампе не старше, часов
MAX_LOSS_PCT=${MAX_LOSS_PCT:-1}                  # допустимая доля пропавших строк, %
PROM=${PROM:-/var/lib/prometheus/node-exporter/backup_$DB.prom}
VDB="verify_$DB"           # при провале база остаётся на сервере проверки для разбора
export PGOPTIONS="-c client_min_messages=warning"

q()  { psql -XAt -v ON_ERROR_STOP=1 "$1" -c "$2"; }
fail() { echo "ПРОВАЛ [$DB]: $*" >&2; write_prom 0; exit 1; }
write_prom() {
  [ -d "$(dirname "$PROM")" ] || return 0
  local now last
  now=$(date +%s)
  # время последнего успеха храним между запусками: по нему срабатывает алерт
  last=$(awk '/^backup_verify_last_success/ {print $2}' "$PROM" 2>/dev/null)
  if [ "$1" = 1 ]; then last=$now; fi
  {
    echo "backup_verify_ok{db=\"$DB\"} $1"
    echo "backup_verify_run_timestamp_seconds{db=\"$DB\"} $now"
    echo "backup_verify_last_success_timestamp_seconds{db=\"$DB\"} ${last:-0}"
    if [ -n "${rto:-}" ]; then echo "backup_restore_seconds{db=\"$DB\"} $rto"; fi
  } > "$PROM.tmp"
  mv "$PROM.tmp" "$PROM"
}

# 1. Есть ли свежий файл
f=$(ls -1t -- "$DIR/${DB}_"*.dump 2>/dev/null | head -1)
[ -n "$f" ] || fail "нет ни одного дампа в $DIR"
age_h=$(( ($(date +%s) - $(stat -c %Y "$f")) / 3600 ))
[ "$age_h" -le "$MAX_FILE_AGE_H" ] || fail "последний дамп $f старше $age_h ч"

# 2. Читается ли архив целиком
pg_restore -f /dev/null "$f" 2>/dev/null || fail "архив $f повреждён (полное чтение)"

# 3. Пробное восстановление. Без --no-owner: если на сервере нет нужных ролей, это надо узнать сейчас.
psql -XAtq "$TEST dbname=postgres" -c "drop database if exists $VDB" -c "create database $VDB" || fail "не создать $VDB"
start=$(date +%s)
pg_restore --exit-on-error -d "$TEST dbname=$VDB" "$f" 2>"/tmp/$VDB.log" \
  || fail "восстановление упало: $(grep -m1 -i error "/tmp/$VDB.log")"
rto=$(( $(date +%s) - start ))

# 4. Сверка содержимого с боевой базой
r_max=$(q "$TEST dbname=$VDB" "select ceil(extract(epoch from max($TS)))::bigint from $TABLE")
r_cnt=$(q "$TEST dbname=$VDB" "select count(*) from $TABLE")
data_age_h=$(( ($(date +%s) - ${r_max:-0}) / 3600 ))
[ "$data_age_h" -le "$MAX_DATA_AGE_H" ] || fail "в дампе нет свежих данных: последняя запись $data_age_h ч назад"

# Сколько строк было в боевой базе на момент последней записи дампа
p_cnt=$(q "$PROD" "select count(*) from $TABLE where $TS <= to_timestamp($r_max)")
loss=$(( (p_cnt - r_cnt) * 100 / (p_cnt > 0 ? p_cnt : 1) ))
[ "$loss" -le "$MAX_LOSS_PCT" ] || fail "в дампе $r_cnt строк $TABLE, в боевой базе $p_cnt (не хватает $loss%)"

cons="select count(*) from pg_constraint c join pg_namespace n on n.oid = c.connamespace
      where n.nspname not in ('pg_catalog','information_schema')"
[ "$(q "$TEST dbname=$VDB" "$cons")" = "$(q "$PROD" "$cons")" ] || fail "число ограничений (ключей) не совпадает"

q "$TEST dbname=postgres" "drop database $VDB" >/dev/null
write_prom 1
echo "OK [$DB]: $f, восстановлен за $rto с, строк $r_cnt, свежесть $data_age_h ч"
