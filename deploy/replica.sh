#!/bin/sh
set -e
PGDATA=/var/lib/postgresql/data
if [ ! -s "$PGDATA/PG_VERSION" ]; then
  mkdir -p "$PGDATA"
  chown postgres:postgres "$PGDATA"
  chmod 700 "$PGDATA"
  until pg_isready -h postgres -U gwitter; do sleep 1; done
  PGPASSWORD=replicator gosu postgres pg_basebackup \
    -h postgres -U replicator -D "$PGDATA" -X stream -R
  echo "primary_conninfo = 'host=postgres port=5432 user=replicator password=replicator application_name=replica'" >> "$PGDATA/postgresql.auto.conf"
fi
exec docker-entrypoint.sh "$@"
