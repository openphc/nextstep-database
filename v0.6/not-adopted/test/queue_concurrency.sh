#!/usr/bin/env bash
# Several workers claim from the same queue at once. Checks: every message is delivered once,
# none twice. Usage: queue_concurrency.sh <psql connection args, e.g. "-h localhost -p 5433 -U postgres -d open_phc_test">
set -euo pipefail
PSQL="psql $1 -X -q -v ON_ERROR_STOP=1 -t -A"
N=${N:-2000}; WORKERS=${WORKERS:-4}
$PSQL -c "DROP TABLE IF EXISTS queue.test_claimed; CREATE TABLE queue.test_claimed (worker int, delivery_id bigint);
          DELETE FROM queue.message;"
$PSQL -c "SELECT count(*) FROM (SELECT queue.publish('cce.referral_workplan', 'C-'||g, jsonb_build_object('n', g)) FROM generate_series(1,$N) g) x" >/dev/null
start=$(date +%s.%N)
for w in $(seq 1 $WORKERS); do
  ( while : ; do
      got=$($PSQL -c "WITH c AS (SELECT * FROM queue.claim('journey-service', 25)),
                           l AS (INSERT INTO queue.test_claimed SELECT $w, delivery_id FROM c RETURNING 1),
                           d AS (SELECT queue.complete(delivery_id) FROM c)
                      SELECT (SELECT count(*) FROM l), (SELECT count(*) FROM d)" | cut -d'|' -f1)
      [ "$got" = "0" ] && break
    done ) &
done
wait
end=$(date +%s.%N)
dup=$($PSQL -c "SELECT count(*) FROM (SELECT delivery_id FROM queue.test_claimed GROUP BY 1 HAVING count(*)>1) x")
total=$($PSQL -c "SELECT count(*) FROM queue.test_claimed")
done_n=$($PSQL -c "SELECT count(*) FROM queue.delivery WHERE status='done'")
echo "messages=$N workers=$WORKERS claimed=$total done=$done_n claimed_twice=$dup seconds=$(printf '%.1f' $(echo "$end - $start" | bc))"
[ "$dup" = "0" ] && [ "$total" = "$N" ] && [ "$done_n" = "$N" ] && echo "PASS: each message delivered once" || { echo "FAIL"; exit 1; }
$PSQL -c "DROP TABLE queue.test_claimed; DELETE FROM queue.message;"
