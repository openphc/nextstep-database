# Database migration image: the numbered SQL files in this repo plus migrate.sh.
# Build from the repo root:  docker build -t nextstep-database .
FROM postgres:18-alpine
# Add a COPY line for each later version folder that has numbered SQL files (v0.6 has none: the event
# queue became RabbitMQ, see v0.6/not-adopted).
COPY v0.5/00*.sql /sql/v0.5/
COPY migrate.sh /usr/local/bin/migrate.sh
USER postgres
ENTRYPOINT ["/usr/local/bin/migrate.sh"]
