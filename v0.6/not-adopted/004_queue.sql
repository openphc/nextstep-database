-- Next Step DB design v0.6 (OPHC-27): the event queue as tables in PostgreSQL.
-- Layers on v0.5 (001 to 003). Plain PostgreSQL, no extension. Tested on 18.
--
-- What it is: one row per message (queue.message), one row per consumer that must read it
-- (queue.delivery). A consumer claims rows with FOR UPDATE SKIP LOCKED, so several workers can
-- run at once and no row is handed out twice. A claim is a lease: a worker that dies leaves the
-- row to be claimed again after the lease ends. A failed row is retried with growing delays and
-- goes to a dead-letter list after max_attempts.
--
-- What it is not: the business record. Referral events and alerts are kept in the journey tables
-- and are never deleted (decided 26 Nov). Only this transport copy is purged once delivered.
--
-- Moving to GCP Pub/Sub later means replacing publish() and claim() behind the same calls.

CREATE SCHEMA IF NOT EXISTS queue;

-- Who reads which topic. A message published to a topic gets one delivery per row here.
CREATE TABLE IF NOT EXISTS queue.subscription (
  topic        text NOT NULL,
  consumer     text NOT NULL,
  max_attempts int  NOT NULL DEFAULT 8 CHECK (max_attempts > 0),
  PRIMARY KEY (topic, consumer)
);

CREATE TABLE IF NOT EXISTS queue.message (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  topic       text  NOT NULL,
  dedupe_key  text  NOT NULL,           -- alertId, or the CCE message ID: a repeat is ignored
  payload     jsonb NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now(),
  UNIQUE (topic, dedupe_key)
);

CREATE TABLE IF NOT EXISTS queue.delivery (
  id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  message_id   uuid NOT NULL REFERENCES queue.message (id) ON DELETE CASCADE,
  topic        text NOT NULL,
  consumer     text NOT NULL,
  status       text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'done', 'dead')),
  attempts     int  NOT NULL DEFAULT 0,
  available_at timestamptz NOT NULL DEFAULT now(),
  locked_until timestamptz,
  last_error   text,
  created_at   timestamptz NOT NULL DEFAULT now(),
  done_at      timestamptz,
  UNIQUE (message_id, consumer)
);
CREATE INDEX IF NOT EXISTS delivery_ready_idx
  ON queue.delivery (consumer, available_at) WHERE status = 'pending';
CREATE INDEX IF NOT EXISTS delivery_dead_idx
  ON queue.delivery (consumer) WHERE status = 'dead';

-- Publish in the same transaction as the business change. Returns the message id, or NULL when
-- the same (topic, dedupe_key) was published before (nothing new is queued).
CREATE OR REPLACE FUNCTION queue.publish(p_topic text, p_dedupe_key text, p_payload jsonb)
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE
  v_id uuid;
BEGIN
  INSERT INTO queue.message (topic, dedupe_key, payload)
  VALUES (p_topic, p_dedupe_key, p_payload)
  ON CONFLICT (topic, dedupe_key) DO NOTHING
  RETURNING id INTO v_id;

  IF v_id IS NULL THEN
    RETURN NULL;
  END IF;

  INSERT INTO queue.delivery (message_id, topic, consumer)
  SELECT v_id, s.topic, s.consumer FROM queue.subscription s WHERE s.topic = p_topic;

  PERFORM pg_notify('queue', p_topic);   -- optional wake-up; polling still works without it
  RETURN v_id;
END $$;

-- Take up to p_limit ready deliveries for one consumer and lease them for p_lease.
-- attempts counts every claim, so a worker that keeps dying cannot loop forever.
-- Times use clock_timestamp(), so a lease is measured from the real moment of the claim even
-- when the caller is inside a long transaction.
CREATE OR REPLACE FUNCTION queue.claim(p_consumer text, p_limit int DEFAULT 10,
                                       p_lease interval DEFAULT interval '60 seconds')
RETURNS TABLE (delivery_id bigint, message_id uuid, topic text, payload jsonb, attempts int)
LANGUAGE plpgsql AS $$
BEGIN
  -- Leases that ran out too many times: stop retrying, show them in the dead-letter list.
  UPDATE queue.delivery d
     SET status = 'dead', locked_until = NULL,
         last_error = coalesce(d.last_error, 'lease expired too many times')
    FROM queue.subscription s
   WHERE d.consumer = p_consumer AND d.status = 'pending'
     AND d.locked_until < clock_timestamp()
     AND s.topic = d.topic AND s.consumer = d.consumer
     AND d.attempts >= s.max_attempts;

  RETURN QUERY
  WITH picked AS (
    SELECT d.id
      FROM queue.delivery d
     WHERE d.consumer = p_consumer AND d.status = 'pending'
       AND d.available_at <= clock_timestamp()
       AND (d.locked_until IS NULL OR d.locked_until < clock_timestamp())
     ORDER BY d.id
     LIMIT p_limit
       FOR UPDATE SKIP LOCKED
  ), taken AS (
    UPDATE queue.delivery d
       SET locked_until = clock_timestamp() + p_lease, attempts = d.attempts + 1
      FROM picked WHERE d.id = picked.id
    RETURNING d.id, d.message_id, d.topic, d.attempts
  )
  SELECT t.id, t.message_id, t.topic, m.payload, t.attempts
    FROM taken t JOIN queue.message m ON m.id = t.message_id
   ORDER BY t.id;
END $$;

-- The consumer finished: mark done. Call it in the same transaction as the business write.
CREATE OR REPLACE FUNCTION queue.complete(p_delivery_id bigint) RETURNS boolean
LANGUAGE sql AS $$
  WITH u AS (
    UPDATE queue.delivery
       SET status = 'done', done_at = clock_timestamp(), locked_until = NULL
     WHERE id = p_delivery_id AND status = 'pending'
    RETURNING 1)
  SELECT EXISTS (SELECT 1 FROM u);
$$;

-- The consumer could not process it: retry later (1x, 2x, 4x ... the base delay, capped at 1 hour),
-- or dead-letter it once max_attempts is reached. Returns the new status.
CREATE OR REPLACE FUNCTION queue.fail(p_delivery_id bigint, p_error text,
                                      p_base_delay interval DEFAULT interval '30 seconds')
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
  v_status text;
BEGIN
  UPDATE queue.delivery d
     SET last_error   = p_error,
         locked_until = NULL,
         status       = CASE WHEN d.attempts >= s.max_attempts THEN 'dead' ELSE 'pending' END,
         available_at = clock_timestamp() + least(p_base_delay * power(2, greatest(d.attempts - 1, 0)),
                                      interval '1 hour')
    FROM queue.subscription s
   WHERE d.id = p_delivery_id AND d.status = 'pending'
     AND s.topic = d.topic AND s.consumer = d.consumer
  RETURNING d.status INTO v_status;
  RETURN v_status;   -- NULL when the delivery was not pending
END $$;

-- The list the admin portal shows (OPHC-83).
CREATE OR REPLACE VIEW queue.dead_letter AS
  SELECT d.id AS delivery_id, d.consumer, d.topic, d.attempts, d.last_error,
         d.created_at, m.dedupe_key, m.payload
    FROM queue.delivery d JOIN queue.message m ON m.id = d.message_id
   WHERE d.status = 'dead';

-- Put a dead delivery back in line (after the cause is fixed).
CREATE OR REPLACE FUNCTION queue.requeue(p_delivery_id bigint) RETURNS boolean
LANGUAGE sql AS $$
  WITH u AS (
    UPDATE queue.delivery
       SET status = 'pending', attempts = 0, available_at = now(), locked_until = NULL
     WHERE id = p_delivery_id AND status = 'dead'
    RETURNING 1)
  SELECT EXISTS (SELECT 1 FROM u);
$$;

-- Housekeeping: drop messages whose every delivery is done and older than p_older.
-- The business records (referral events, alerts) are not here and are never purged.
CREATE OR REPLACE FUNCTION queue.purge(p_older interval DEFAULT interval '14 days') RETURNS bigint
LANGUAGE sql AS $$
  WITH gone AS (
    DELETE FROM queue.message m
     WHERE m.created_at < now() - p_older
       AND NOT EXISTS (SELECT 1 FROM queue.delivery d
                        WHERE d.message_id = m.id AND d.status <> 'done')
    RETURNING 1)
  SELECT count(*) FROM gone;
$$;

-- Topics and readers for the pilot. OPHC-84 and OPHC-137: alerts and referral workplan events
-- are read by the journey service and (alerts only) by the notification service.
INSERT INTO queue.subscription (topic, consumer) VALUES
  ('cce.alert',             'journey-service'),
  ('cce.alert',             'notification-service'),
  ('cce.referral_workplan', 'journey-service')
ON CONFLICT DO NOTHING;

-- The application role from 002 may use the queue; the schema is otherwise closed.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'nextstep_app') THEN
    GRANT USAGE ON SCHEMA queue TO nextstep_app;
    GRANT SELECT, INSERT, UPDATE, DELETE ON queue.message, queue.delivery TO nextstep_app;
    GRANT SELECT ON queue.subscription, queue.dead_letter TO nextstep_app;
    GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA queue TO nextstep_app;
  END IF;
END $$;
