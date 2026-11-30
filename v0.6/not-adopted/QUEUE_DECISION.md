# OPHC-27: event queue, PostgreSQL tables or Pub/Sub

Status: NOT ADOPTED. On 30 Nov 2026 the team chose RabbitMQ (the broker UHIS already runs) for the event queue (OPHC-27). This PostgreSQL design was built and tested (22 checks, parallel-worker test) and is kept here for reference. It would have been enough for the pilot's volume, but it is not designed for heavy traffic, so it was not adopted. The text below is the recommendation as written before that decision.

## Recommendation

Use PostgreSQL tables for the pilot (`004_queue.sql`, schema `queue`). Keep the calls (`publish`, `claim`, `complete`, `fail`) as the only way services touch the queue, so Pub/Sub can replace the tables later without changing the consumers.

## Why

- **No GCP needed to start.** The GCP projects are not ready (OPHC-34) and dev runs on the existing server (OPHC-176). Pub/Sub does not exist there. Tables work on that server and on Cloud SQL alike.
- **Same transaction as the business change.** A service writes its row and publishes in one transaction. With Pub/Sub it would need an outbox table anyway, then a relay.
- **Store before acknowledge.** CCE sends each referral workplan event only once (26 Nov). The beckn-service inserts the message and commits, then acknowledges. No second system can lose it in between.
- **Volume is tiny.** 50 to 100 users. Measured on a laptop with Postgres 18: 20,000 messages with 8 parallel workers, each delivered exactly once, in 2.8 seconds; 10,000 publishes (two deliveries each) in 0.4 seconds.
- **One thing fewer to run, secure and monitor** (no extra service account, topic, subscription or dead-letter topic).

## How it behaves

| Need | How |
| --- | --- |
| Several readers of one message | One `delivery` row per subscribed consumer (journey and notification read alerts; journey reads referral workplan events) |
| Same message arrives twice | `publish` ignores a repeat of the same topic and dedupe key (alertId or CCE message ID) |
| Several workers, no double delivery | `claim` uses `FOR UPDATE SKIP LOCKED` |
| Worker dies | The claim is a lease; after it ends the row is claimed again; attempts count every claim |
| Failure | Retry with delays of 1x, 2x, 4x the base (capped at 1 hour), then `dead` after `max_attempts` |
| Admin portal dead-letter list (OPHC-83) | View `queue.dead_letter`; `queue.requeue(id)` puts one back |
| Housekeeping | `queue.purge()` removes only fully delivered, old transport copies |

The queue is transport only. Referral events and alerts are business records in the journey tables and are never deleted (26 Nov).

## What it costs

- Polling, or LISTEN/NOTIFY as a wake-up (`publish` already sends one on channel `queue`). Delay of a second or two is fine for alerts.
- It shares the database with the business data. At this volume the load is negligible; a long-running purge should run off-peak.
- No built-in fan-out beyond the subscription table. Adding a consumer later means adding a subscription row; it does not receive older messages.
- Ordering is by delivery id per consumer, not guaranteed across parallel workers. Consumers must not depend on order (alerts and workplan events are independent; the journey service applies each by ID).

## When to move to Pub/Sub

If message volume grows by orders of magnitude, or another system needs to subscribe without database access. The switch replaces `publish` and `claim` only.

## Still to do (outside this file)

- Java consumer and publisher classes in journey-service and beckn-service (v1).
- Schedule `queue.purge()`.
- Update the infra task for the queue (OPHC-27 acceptance) and record the decision in the Detailed Architecture page (O23) once confirmed.

## Files

- `004_queue.sql`: schema and functions.
- `test/queue_test.sql`: 22 checks.
- `test/queue_concurrency.sh`: parallel workers, checks each message is delivered once.
