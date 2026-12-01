# nextstep-database

The Next Step PostgreSQL schema (database `open_phc`): numbered SQL files per version folder, and the
migration image that applies them.

| Path | What it is |
| --- | --- |
| `v0.5/` | Core design: 19 tables in four schemas (`masterdata`, `member`, `auth`, `audit`), access rules, reference data, ERD, tests |
| `v0.6/004_individual_logins.sql` | Facility staff log in as individual users: switches off the shared-login role and column (OPHC-183) |
| `v0.6/not-adopted/` | The PostgreSQL event queue, built and tested, not adopted: the queue is RabbitMQ (OPHC-27) |
| `migrate.sh`, `Dockerfile` | Applies each numbered file once, records a checksum in `public.schema_migration`, stops if an applied file changed |

## Rules

* A released SQL file is never edited. A change goes in a new numbered file (`005_...sql`) in a new or the current version folder, and gets a `COPY` line in the Dockerfile if it is a new folder.
* One writer per table: only the service that owns a table writes to it. Services may read the shared reference tables. Schemas group tables by subject, not by service.
* Migration files use fully prefixed names (`masterdata.facility`). Application code relies on the database user's `search_path` instead (`ALTER ROLE ... SET search_path = ...`).

## Run locally

```bash
psql -d open_phc -v ON_ERROR_STOP=1 -f v0.5/nextstep_core_v0.5.sql      # all of v0.5 in one file
```

or through the same script CI uses: `SQL_DIR=. PGDATABASE=open_phc ./migrate.sh` (needs `PGHOST`, `PGUSER`; it applies files matching `NNN_*.sql` under each version folder).

## CI

`.github/workflows/ci.yml` builds `ghcr.io/openphc/nextstep-database` and points dev at it through the reusable workflow in `nextstep-deploy`. It needs the repository secret `DEPLOY_REPO_TOKEN` (see the deploy repo's README).

## Licence

Apache License 2.0: see `LICENSE`.
