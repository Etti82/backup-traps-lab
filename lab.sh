#!/usr/bin/env bash
# Стенд к статье «Сломал резервные копии семью способами».
# Поднимает PostgreSQL 17, реплику, PostgreSQL 14, restic rest-server и по очереди
# воспроизводит тихие поломки копий. Для каждой печатает, что показали проверки.
#
# Нужно: Docker и около 2 ГБ на диске. Время: 3–5 минут.
#   bash lab.sh         — прогнать все опыты
#   bash lab.sh clean   — удалить контейнеры, сеть и том стенда
set -u

clean() {
  docker rm -f bk-prod bk-replica bk-new bk-old bk-rest >/dev/null 2>&1
  docker volume rm bk-files >/dev/null 2>&1
  docker network rm bklab >/dev/null 2>&1
}
if [ "${1:-}" = clean ]; then clean; echo "Стенд удалён."; exit 0; fi

say()  { printf '\n\033[1m=== %s\033[0m\n' "$*"; }
pgw()  { for _ in $(seq 1 90); do docker exec "$1" pg_isready -q -U postgres 2>/dev/null && return 0; sleep 1; done; echo "$1 не поднялся"; exit 1; }
prod() { docker exec -i bk-prod bash -c "$1"; }
restic_() { docker run --rm --hostname srv1 --network bklab -e RESTIC_PASSWORD="${PASS:-lab-secret}" \
              -e RESTIC_REPOSITORY=rest:http://bk-rest:8000/srv1 -v bk-files:/data restic/restic "$@"; }

clean
docker network create bklab >/dev/null

say "Подготовка: боевой PostgreSQL 17, база shop, 1 000 000 заказов, владелец — роль app"
docker run -d --name bk-prod --network bklab -e POSTGRES_PASSWORD=lab -e TZ=Europe/Moscow postgres:17 >/dev/null
pgw bk-prod
free_mb=$(docker exec bk-prod df -Pm /var/lib/postgresql | awk 'NR==2 {print $4}')
if [ "${free_mb:-0}" -lt 2048 ]; then
  echo "ВНИМАНИЕ: у Docker свободно ${free_mb} МБ, стенду нужно около 2 ГБ. Опыты могут упасть с нехваткой места."
fi
prod 'psql -U postgres -v ON_ERROR_STOP=1 -q' <<'SQL'
create role app login password 'app';
create database shop owner app;
\c shop
set role app;
create table customers(id int primary key, name text not null);
create table orders(id bigint primary key, customer_id int references customers,
                    created_at timestamptz not null, total numeric(12,2), note text);
insert into customers select g, 'Клиент '||g from generate_series(1,5000) g;
insert into orders select g, 1+(g%5000), now() - interval '23 days' + g*interval '1.7 seconds',
       (random()*10000)::numeric(12,2), md5(g::text)||md5((g*7)::text)
  from generate_series(1,1000000) g;
SQL
prod 'mkdir -p /backup; echo "host replication all all scram-sha-256" >> "$PGDATA/pg_hba.conf"; psql -U postgres -Atqc "select pg_reload_conf()" >/dev/null'
prod 'psql -U postgres -d shop -Atc "select format(\$\$заказов %s, последний %s, размер базы %s\$\$, count(*), max(created_at)::timestamp(0), pg_size_pretty(pg_database_size(current_database()))) from orders"'

# ---------------------------------------------------------------------------
say "Опыт 1. pg_dump | gzip без pipefail, соединение оборвано посреди выгрузки"
prod '
( sleep 1.5; psql -U postgres -Atc "select pg_terminate_backend(pid) from pg_stat_activity where application_name=\$\$pg_dump\$\$" >/dev/null ) &
pg_dump -U postgres shop 2>/tmp/err | gzip > /backup/shop.sql.gz
echo "код возврата задания:      $?"; wait
echo "размер архива:             $(stat -c%s /backup/shop.sql.gz) байт"
gzip -t /backup/shop.sql.gz && echo "gzip -t:                   OK"
createdb -U postgres r1
zcat /backup/shop.sql.gz | psql -U postgres -d r1 -q >/tmp/r1.log 2>&1
echo "восстановление psql:       код $?, строк ERROR в выводе: $(grep -c ERROR /tmp/r1.log)"
echo "заказов: боевая $(psql -U postgres -d shop -Atc "select count(*) from orders"), восстановленная $(psql -U postgres -d r1 -Atc "select count(*) from orders")"
c="select count(*) from pg_constraint c join pg_namespace n on n.oid=c.connamespace where nspname=\$\$public\$\$"
echo "ключей и ограничений: боевая $(psql -U postgres -d shop -Atc "$c"), восстановленная $(psql -U postgres -d r1 -Atc "$c")"
echo "последняя строка дампа:    $(zcat /backup/shop.sql.gz | grep -v "^$" | tail -1 | cut -c1-60)"
echo "--- то же с set -o pipefail:"
( sleep 1.5; psql -U postgres -Atc "select pg_terminate_backend(pid) from pg_stat_activity where application_name=\$\$pg_dump\$\$" >/dev/null ) &
bash -c "set -o pipefail; pg_dump -U postgres shop 2>/dev/null | gzip > /backup/p.sql.gz"; echo "код возврата задания:      $?"; wait'

# ---------------------------------------------------------------------------
say "Опыт 2. Архив -Fc: обрезан (недокачан) и с одним испорченным участком (память, диск)"
prod '
cd /backup; pg_dump -U postgres -Fc -f shop.dump shop 2>/tmp/d.err || { echo "СБОЙ СТЕНДА: pg_dump не снял дамп: $(cat /tmp/d.err)"; exit 1; }; S=$(stat -c%s shop.dump)
head -c $((S*6/10)) shop.dump > cut.dump
cp shop.dump flip.dump; printf "\xff\xff\xff\xff" | dd of=flip.dump bs=1 seek=$((S/2)) conv=notrunc status=none
for f in shop cut flip; do
  pg_restore -l $f.dump >/dev/null 2>&1; a=$?
  pg_restore -f /dev/null $f.dump 2>/tmp/e; b=$?
  printf "%-10s pg_restore -l: код %s   pg_restore -f /dev/null: код %s  %s\n" $f.dump $a $b "$(head -1 /tmp/e | cut -c1-70)"
done'

# ---------------------------------------------------------------------------
say "Опыт 3. Дамп снимают с реплики, а реплика остановилась"
docker run -d --name bk-replica --network bklab -e PGPASSWORD=lab --entrypoint bash postgres:17 -c '
  mkdir -p "$PGDATA" && chown postgres "$PGDATA" && chmod 700 "$PGDATA"
  gosu postgres pg_basebackup -h bk-prod -U postgres -D "$PGDATA" -R -X stream -c fast && exec gosu postgres postgres' >/dev/null
pgw bk-replica
docker exec bk-replica psql -U postgres -Atqc "select pg_wal_replay_pause()" >/dev/null
prod 'psql -U postgres -d shop -Atqc "set role app; insert into orders select 2000000+g, 1, now()-interval \$\$3 days\$\$+g*interval \$\$1 minute\$\$, 100, \$\$new\$\$ from generate_series(1,4000) g"'
docker exec bk-replica bash -c '
pg_dump -U postgres -Fc -f /tmp/replica.dump shop 2>/tmp/d.err; echo "код возврата задания:      $? $(head -c 300 /tmp/d.err)"
echo "файл:                      $(ls -l --time-style=+%F\ %T /tmp/replica.dump | cut -d" " -f5-)"
pg_restore -f /dev/null /tmp/replica.dump && echo "полное чтение архива:      OK"
echo "в дампе последний заказ:   $(psql -U postgres -d shop -Atc "select max(created_at)::timestamp(0) from orders")"'
prod 'echo "в боевой базе:             $(psql -U postgres -d shop -Atc "select max(created_at)::timestamp(0) from orders")"
psql -U postgres -Atc "select format(\$\$pg_stat_replication: state=%s, отставание %s\$\$, state, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn))) from pg_stat_replication"'

# ---------------------------------------------------------------------------
say "Опыт 4. Восстановление на сервер, где нет ролей, и на старую версию"
docker run -d --name bk-new --network bklab -e POSTGRES_PASSWORD=lab postgres:17 >/dev/null
docker run -d --name bk-old --network bklab -e POSTGRES_PASSWORD=lab postgres:14 >/dev/null
pgw bk-new; pgw bk-old; sleep 2
prod 'export PGPASSWORD=lab
createdb -h bk-new -U postgres shop; pg_restore -h bk-new -U postgres -d shop /backup/shop.dump >/tmp/o 2>&1
echo "PG17 без ролей:            код $?; $(grep -m1 error: /tmp/o | cut -c1-80)"
createdb -h bk-new -U postgres shop_no; pg_restore -h bk-new -U postgres -d shop_no --no-owner --no-privileges /backup/shop.dump >/tmp/o 2>&1
echo "то же с --no-owner:        код $? (проверка зелёная, а приложение не войдёт: роли app нет)"
createdb -h bk-old -U postgres shop; pg_restore -h bk-old -U postgres -d shop --no-owner /backup/shop.dump >/tmp/o 2>&1
echo "PG14, pg_restore 17:       код $?; $(grep -m1 error: /tmp/o | cut -c1-90)"'
docker cp bk-prod:/backup/shop.dump - | docker cp - bk-old:/tmp/
docker exec bk-old bash -c 'pg_restore -l /tmp/shop.dump >/dev/null 2>/tmp/e; echo "PG14, свой pg_restore 14:  код $?; $(cat /tmp/e)"'

# ---------------------------------------------------------------------------
say "Опыт 5. Ротация find -mtime +7 -delete, дампы перестали сниматься на 11-й день"
prod '
mkdir -p /rot; cd /rot
run() { rm -f /rot/*; for day in $(seq 1 22); do
    for f in /rot/*; do [ -e "$f" ] && touch -d "@$(( $(stat -c %Y "$f") - 86400 ))" "$f"; done
    [ $day -le 10 ] && echo data > /rot/shop_day$day.dump
    eval "$1"
    case $day in 10|12|14|16|17|18|22) echo "  день $day: копий $(ls /rot | wc -l)";; esac
  done; }
echo "find /backup -mtime +7 -delete:"; run "find /rot -name \"*.dump\" -mtime +7 -delete"
echo "ls -1t | tail -n +8 | xargs rm (хранить 7 последних):"; run "ls -1t /rot/*.dump | tail -n +8 | xargs -r rm --"'

# ---------------------------------------------------------------------------
say "Опыт 6. restic: испорчен один файл данных в хранилище"
docker run -d --name bk-rest --network bklab -e OPTIONS="--append-only --no-auth" restic/rest-server >/dev/null
docker run --rm -v bk-files:/data postgres:17 bash -c 'mkdir -p /data/docs; cp -r /etc /data/; for i in $(seq 1 200); do head -c 200000 /dev/urandom > /data/docs/f$i.bin; done'
sleep 2
restic_ init >/dev/null 2>&1; restic_ backup -q /data; restic_ backup -q /data
docker exec bk-rest sh -c 'f=$(find /data/srv1/data -type f -size +1024k | head -1); printf "\x00\x00\x00\x00" | dd of=$f bs=1 seek=500000 conv=notrunc 2>/dev/null'
restic_ check >/dev/null 2>&1;                     echo "restic check:                       код $?"
restic_ check --read-data-subset=5% >/dev/null 2>&1; echo "restic check --read-data-subset=5%: код $? (подмножество случайное, может и поймать)"
restic_ check --read-data >/dev/null 2>&1;         echo "restic check --read-data:           код $?"
restic_ restore latest --target /tmp/r >/tmp/lab-r.log 2>&1; echo "restic restore:                     код $?; $(grep -m1 'ignoring error' /tmp/lab-r.log | cut -c1-60)"

# ---------------------------------------------------------------------------
say "Опыт 7. Заражённый сервер пытается удалить свои копии (хранилище append-only)"
restic_ forget --host srv1 --keep-last 1 --prune >/tmp/lab-f.log 2>&1
echo "restic forget --prune:     код $?; $(grep -m1 -o '403 Forbidden' /tmp/lab-f.log)"
echo "снимков осталось:          $(restic_ snapshots --host srv1 2>/dev/null | tail -1)"
echo "без пароля репозитория:    $(PASS=wrong restic_ snapshots 2>&1 | tail -1)"

say "Готово. Удалить стенд: bash lab.sh clean"
