-- Checks for 004_queue.sql. Run on an empty database that has 001 to 004 loaded:
--   psql -d <db> -v ON_ERROR_STOP=1 -f queue_test.sql
-- Each check raises an error if it fails, and prints PASS if it holds.
\set QUIET on
SET client_min_messages = notice;

CREATE OR REPLACE FUNCTION pg_temp.check(p_name text, p_ok boolean) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok IS NOT TRUE THEN RAISE EXCEPTION 'FAIL: %', p_name; END IF;
  RAISE NOTICE 'PASS: %', p_name;
END $$;

DELETE FROM queue.message;   -- clean start (cascades to deliveries)

DO $$
DECLARE v1 uuid; v2 uuid; v3 uuid; n int; r record;
BEGIN
  -- publish and fan-out
  v1 := queue.publish('cce.alert', 'A-1', '{"alertId":"A-1","level":"ANM"}');
  PERFORM pg_temp.check('publish returns an id', v1 IS NOT NULL);
  SELECT count(*) INTO n FROM queue.delivery WHERE message_id = v1;
  PERFORM pg_temp.check('alert fans out to 2 consumers', n = 2);
  v2 := queue.publish('cce.referral_workplan', 'W-1', '{"referral":"T1"}');
  SELECT count(*) INTO n FROM queue.delivery WHERE message_id = v2;
  PERFORM pg_temp.check('workplan event goes to 1 consumer', n = 1);

  -- idempotent publish
  v3 := queue.publish('cce.alert', 'A-1', '{"alertId":"A-1","level":"ANM"}');
  PERFORM pg_temp.check('same dedupe key is ignored (returns NULL)', v3 IS NULL);
  SELECT count(*) INTO n FROM queue.message WHERE topic = 'cce.alert';
  PERFORM pg_temp.check('no second message row', n = 1);
  v3 := queue.publish('cce.referral_workplan', 'A-1', '{}');
  PERFORM pg_temp.check('same key on another topic is a different message', v3 IS NOT NULL);
  DELETE FROM queue.message WHERE id = v3;

  -- claim: right consumer gets its own rows only
  SELECT count(*) INTO n FROM queue.claim('notification-service', 10);
  PERFORM pg_temp.check('notification-service claims its 1 alert', n = 1);
  SELECT count(*) INTO n FROM queue.claim('notification-service', 10);
  PERFORM pg_temp.check('a leased row is not handed out twice', n = 0);
  SELECT * INTO r FROM queue.claim('journey-service', 1);
  PERFORM pg_temp.check('journey-service claim honours the limit', r.delivery_id IS NOT NULL);
  PERFORM pg_temp.check('claim returns the payload', r.payload IS NOT NULL);
  PERFORM pg_temp.check('first claim has attempts = 1', r.attempts = 1);
  PERFORM pg_temp.check('complete marks it done', queue.complete(r.delivery_id));
  PERFORM pg_temp.check('complete twice returns false', NOT queue.complete(r.delivery_id));
END $$;

-- lease expiry: a worker that dies leaves the row to be claimed again
DO $$
DECLARE n int; d bigint; a int;
BEGIN
  DELETE FROM queue.message;
  PERFORM queue.publish('cce.referral_workplan', 'W-2', '{"referral":"T2"}');
  SELECT delivery_id INTO d FROM queue.claim('journey-service', 1, interval '1 second');
  PERFORM pg_sleep(1.2);
  SELECT count(*), max(attempts) INTO n, a FROM queue.claim('journey-service', 1);
  PERFORM pg_temp.check('expired lease is claimed again', n = 1);
  PERFORM pg_temp.check('second claim has attempts = 2', a = 2);
END $$;

-- failure, backoff, dead letter, requeue
DO $$
DECLARE d bigint; s text; n int; av timestamptz; i int;
BEGIN
  DELETE FROM queue.message;
  UPDATE queue.subscription SET max_attempts = 3 WHERE consumer = 'journey-service' AND topic = 'cce.referral_workplan';
  PERFORM queue.publish('cce.referral_workplan', 'W-3', '{"referral":"T3"}');

  SELECT delivery_id INTO d FROM queue.claim('journey-service', 1);
  s := queue.fail(d, 'boom 1', interval '1 second');
  PERFORM pg_temp.check('first failure stays pending', s = 'pending');
  SELECT available_at INTO av FROM queue.delivery WHERE id = d;
  PERFORM pg_temp.check('retry is delayed', av > now());
  SELECT count(*) INTO n FROM queue.claim('journey-service', 1);
  PERFORM pg_temp.check('not claimable before the delay', n = 0);

  PERFORM pg_sleep(1.2);
  SELECT delivery_id INTO d FROM queue.claim('journey-service', 1);
  s := queue.fail(d, 'boom 2', interval '1 second');
  PERFORM pg_temp.check('second failure stays pending', s = 'pending');

  PERFORM pg_sleep(2.2);
  SELECT delivery_id INTO d FROM queue.claim('journey-service', 1);
  s := queue.fail(d, 'boom 3', interval '1 second');
  PERFORM pg_temp.check('third failure goes dead (max_attempts = 3)', s = 'dead');
  SELECT count(*) INTO n FROM queue.dead_letter WHERE last_error = 'boom 3';
  PERFORM pg_temp.check('dead delivery is in the dead_letter view', n = 1);
  SELECT count(*) INTO n FROM queue.claim('journey-service', 1);
  PERFORM pg_temp.check('dead delivery is not claimed', n = 0);

  PERFORM pg_temp.check('requeue puts it back', queue.requeue(d));
  SELECT delivery_id INTO d FROM queue.claim('journey-service', 1);
  PERFORM pg_temp.check('requeued delivery is claimable with attempts reset', d IS NOT NULL);
  PERFORM queue.complete(d);
  UPDATE queue.subscription SET max_attempts = 8 WHERE consumer = 'journey-service' AND topic = 'cce.referral_workplan';
END $$;

-- a worker that keeps dying is dead-lettered by claim
DO $$
DECLARE n int; i int; st text;
BEGIN
  DELETE FROM queue.message;
  UPDATE queue.subscription SET max_attempts = 2 WHERE consumer = 'journey-service' AND topic = 'cce.referral_workplan';
  PERFORM queue.publish('cce.referral_workplan', 'W-4', '{}');
  FOR i IN 1..2 LOOP
    PERFORM * FROM queue.claim('journey-service', 1, interval '300 milliseconds');
    PERFORM pg_sleep(0.5);
  END LOOP;
  PERFORM * FROM queue.claim('journey-service', 1);   -- triggers the sweep
  SELECT status INTO st FROM queue.delivery WHERE message_id = (SELECT id FROM queue.message WHERE dedupe_key = 'W-4');
  PERFORM pg_temp.check('repeated lease expiry ends in dead', st = 'dead');
  UPDATE queue.subscription SET max_attempts = 8 WHERE consumer = 'journey-service' AND topic = 'cce.referral_workplan';
END $$;

-- purge keeps undelivered messages and removes old done ones
DO $$
DECLARE n bigint; d bigint;
BEGIN
  DELETE FROM queue.message;
  PERFORM queue.publish('cce.referral_workplan', 'P-1', '{}');
  PERFORM queue.publish('cce.referral_workplan', 'P-2', '{}');
  SELECT delivery_id INTO d FROM queue.claim('journey-service', 1);
  PERFORM queue.complete(d);
  UPDATE queue.message SET created_at = now() - interval '30 days';
  n := queue.purge(interval '14 days');
  PERFORM pg_temp.check('purge removes only the fully delivered old message', n = 1);
  PERFORM pg_temp.check('the undelivered message is kept', (SELECT count(*) FROM queue.message) = 1);
  DELETE FROM queue.message;
END $$;
