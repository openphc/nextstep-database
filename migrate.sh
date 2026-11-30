#!/bin/sh
# Applies the SQL files under $SQL_DIR once each, in order, and records them in public.schema_migration.
# A file that was applied and later changed stops the run: released files are never edited, a change
# goes in a new numbered file. Connection comes from the usual PG* variables (PGHOST, PGUSER, ...).
set -eu
SQL_DIR="${SQL_DIR:-/sql}"

psql -X -q -v ON_ERROR_STOP=1 -c "CREATE TABLE IF NOT EXISTS public.schema_migration (
  name text PRIMARY KEY, sha256 text NOT NULL, applied_at timestamptz NOT NULL DEFAULT now())"

find "$SQL_DIR" -name '[0-9][0-9][0-9]_*.sql' | sort | while read -r f; do
  name="$(basename "$(dirname "$f")")/$(basename "$f")"
  sum="$(sha256sum "$f" | cut -d' ' -f1)"
  have="$(psql -X -At -v ON_ERROR_STOP=1 -c "SELECT sha256 FROM public.schema_migration WHERE name = '$name'")"
  if [ -z "$have" ]; then
    echo "apply $name"
    psql -X -q -v ON_ERROR_STOP=1 --single-transaction -f "$f" \
         -c "INSERT INTO public.schema_migration (name, sha256) VALUES ('$name', '$sum')"
  elif [ "$have" = "$sum" ]; then
    echo "skip  $name"
  else
    echo "ERROR: $name changed after it was applied. Put the change in a new file." >&2
    exit 1
  fi
done
echo "migrations done"
