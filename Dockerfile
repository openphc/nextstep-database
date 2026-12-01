# Database migration image: the numbered SQL files in this repo plus migrate.sh.
# Build from the repo root:  docker build -t nextstep-database .
FROM postgres:18-alpine
# Add a COPY line for each later version folder that has numbered SQL files. v0.6/not-adopted holds the
# PostgreSQL event queue that was not used (the queue is RabbitMQ) and is not copied.
COPY v0.5/00*.sql /sql/v0.5/
COPY v0.6/00*.sql /sql/v0.6/
COPY migrate.sh /usr/local/bin/migrate.sh
USER postgres
ENTRYPOINT ["/usr/local/bin/migrate.sh"]
