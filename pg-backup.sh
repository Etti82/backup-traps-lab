#!/usr/bin/env bash
# Дамп всех баз PostgreSQL без тихих поломок.
# Запуск от postgres из cron или systemd-таймера, раз в сутки.
set -euo pipefail                       # pipefail: ошибка в любом звене конвейера = ошибка задания

DIR=${DIR:-/backup/pg}                  # куда класть дампы
KEEP=${KEEP:-7}                         # сколько последних копий каждой базы хранить
ts=$(date +%F_%H%M)
tmp=""
trap '[ -n "$tmp" ] && rm -f -- "$tmp"' EXIT   # недописанный файл не останется в каталоге

# Роли и пароли (хеши). pg_dump их не сохраняет. Файл секретный: права 600.
umask 077
tmp="$DIR/globals_$ts.sql.tmp"
pg_dumpall --globals-only -f "$tmp"
mv -- "$tmp" "$DIR/globals_$ts.sql"

# Список баз берём у сервера, а не из скрипта: новая база попадёт в копии сама.
for db in $(psql -XAtc "select datname from pg_database
                        where datallowconn and not datistemplate and datname <> 'postgres'"); do
  tmp="$DIR/${db}_$ts.dump.tmp"
  pg_dump -Fc -f "$tmp" "$db"
  pg_restore -f /dev/null "$tmp"        # читает архив целиком; pg_restore -l смотрит только оглавление
  mv -- "$tmp" "$DIR/${db}_$ts.dump"
  tmp=""
  # Ротация по числу копий и только после удачного дампа: если дампы перестанут сниматься,
  # старые копии останутся, а не исчезнут через неделю.
  ls -1t -- "$DIR/${db}_"*.dump | tail -n +$((KEEP + 1)) | xargs -r rm --
done
ls -1t -- "$DIR"/globals_*.sql | tail -n +$((KEEP + 1)) | xargs -r rm --

date +%s > "$DIR/.last_success"
