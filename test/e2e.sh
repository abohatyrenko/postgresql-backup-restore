#!/usr/bin/env bash
#
# End-to-end test: builds the image and runs backup/restore against real
# PostgreSQL servers (plain and TLS) and an S3-compatible endpoint (SeaweedFS) in Docker.
#
# Usage: test/e2e.sh [image-tag]
#
# Environment:
#   SOURCE_PG_VERSION  postgres version to back up from (default 15)
#   TARGET_PG_VERSION  postgres version to restore into, also used for the TLS server (default 19)
#   SKIP_BUILD         set to reuse an already built image
#   S3_IMAGE           S3-compatible server image (default chrislusf/seaweedfs:4.53)

set -Eeuo pipefail

cd "$(dirname "$0")/.."

IMAGE="${1:-postgresql-backup-restore:e2e}"
SOURCE_PG_VERSION="${SOURCE_PG_VERSION:-15}"
TARGET_PG_VERSION="${TARGET_PG_VERSION:-19}"
S3_IMAGE="${S3_IMAGE:-chrislusf/seaweedfs:4.53}"
ID="pgbr-e2e-$$"
NET="$ID"
PASS="s3cr3t:p@ss'word"

log() { printf '\n==> %s\n' "$*"; }
fail() { printf '\nFAIL: %s\n' "$*" >&2; exit 1; }

cleanup() {
  # Containers still being started in the background would be left behind
  if [[ -n "${servers_pid:-}" ]]; then wait "$servers_pid" 2>/dev/null || true; fi
  docker rm -f "$ID-src" "$ID-dst" "$ID-tls" "$ID-s3" >/dev/null 2>&1 || true
  docker volume rm "$ID-certs" "$ID-aws" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
}
trap cleanup EXIT

# Checks over TCP: on first start the image runs a temporary socket-only server for
# initialization and restarts it, so a socket check can succeed too early.
wait_pg() {
  for _ in $(seq 60); do
    docker exec "$1" pg_isready -h 127.0.0.1 -U postgres -q && return 0
    sleep 1
  done
  fail "postgres $1 did not become ready"
}

psql_in() {
  local container="$1" db="$2" sql="$3"
  docker exec -e PGPASSWORD="$PASS" "$container" psql -U postgres -d "$db" -tAX -v ON_ERROR_STOP=1 -c "$sql"
}

# In the background, so that pulling the images and starting the servers overlap with the build
start_servers() {
  log "generating TLS certificates (test CA, server certificate for $ID-tls, unrelated CA)"
  docker volume create "$ID-certs" >/dev/null
  docker run --rm -v "$ID-certs:/certs" alpine:3.24 sh -euc "
  apk add --no-cache -q openssl >/dev/null
  cd /certs
  for ca in ca other-ca; do
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj \"/CN=\$ca\" -keyout \$ca.key -out \$ca.crt 2>/dev/null
  done
  openssl req -newkey rsa:2048 -nodes -subj '/CN=$ID-tls' -keyout server.key -out server.csr 2>/dev/null
  echo 'subjectAltName=DNS:$ID-tls' >san.ext
  openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 1 -extfile san.ext -out server.crt 2>/dev/null
  chown 70:70 server.key server.crt
  chmod 600 server.key
  chmod 644 ca.crt other-ca.crt"

  log "starting postgres ${SOURCE_PG_VERSION} (source), postgres ${TARGET_PG_VERSION} (target) and an S3 server (SeaweedFS)"
  docker network create "$NET" >/dev/null
  # No autovacuum: statistics found after a restore must come from the dump, not from an ANALYZE
  docker run -d --name "$ID-src" --network "$NET" -e POSTGRES_PASSWORD="$PASS" "postgres:${SOURCE_PG_VERSION}-alpine" -c autovacuum=off >/dev/null
  docker run -d --name "$ID-dst" --network "$NET" -e POSTGRES_PASSWORD="$PASS" "postgres:${TARGET_PG_VERSION}-alpine" -c autovacuum=off >/dev/null
  docker run -d --name "$ID-s3" --network "$NET" \
    -e AWS_ACCESS_KEY_ID=test-key -e AWS_SECRET_ACCESS_KEY=test-secret "$S3_IMAGE" server -s3 -dir=/data >/dev/null
  # TLS-only server, also reachable under an alias that is not in its certificate
  docker run -d --name "$ID-tls" --network "$NET" --network-alias "$ID-tls-alias" \
    -v "$ID-certs:/certs:ro" -e POSTGRES_PASSWORD="$PASS" "postgres:${TARGET_PG_VERSION}-alpine" \
    -c ssl=on -c ssl_cert_file=/certs/server.crt -c ssl_key_file=/certs/server.key >/dev/null
}
start_servers &
servers_pid=$!

if [[ -z "${SKIP_BUILD:-}" ]]; then
  log "building image $IMAGE"
  docker build -t "$IMAGE" .
fi

AGE_KEY="$(docker run --rm --entrypoint age-keygen "$IMAGE" 2>/dev/null)"
AGE_PUB="$(grep -o 'age1[0-9a-z]*' <<<"$AGE_KEY")"
CLIENT_MAJOR="$(docker run --rm --entrypoint pg_restore "$IMAGE" --version | grep -oE '[0-9]+' | head -n 1)"

wait "$servers_pid" || fail "could not start the servers"
wait_pg "$ID-src"
wait_pg "$ID-dst"
wait_pg "$ID-tls"
# Reject non-TLS connections over the network
docker exec "$ID-tls" sh -c 'sed -i "s/^host /hostssl /" "$PGDATA/pg_hba.conf"'
psql_in "$ID-tls" postgres "SELECT pg_reload_conf()" >/dev/null

psql_in "$ID-src" postgres "CREATE DATABASE app"
psql_in "$ID-dst" postgres "CREATE DATABASE app_staging"
psql_in "$ID-src" app "
  CREATE TABLE public.users (id serial PRIMARY KEY, name text NOT NULL);
  INSERT INTO public.users (name) SELECT 'user-' || g FROM generate_series(1, 1000) g;
  CREATE SCHEMA billing;
  CREATE TABLE billing.invoices (id serial PRIMARY KEY, user_id int REFERENCES public.users(id), amount numeric);
  INSERT INTO billing.invoices (user_id, amount) SELECT g, g * 1.5 FROM generate_series(1, 500) g;"
# Pre-existing data in the target that must be replaced by the restore
psql_in "$ID-dst" app_staging "CREATE TABLE public.users (id int, name text); INSERT INTO public.users VALUES (-1, 'stale');"

AWS_ENV=(
  -e AWS_ACCESS_KEY_ID=test-key
  -e AWS_SECRET_ACCESS_KEY=test-secret
)
COMMON_ENV=(
  -e S3_ENDPOINT="http://$ID-s3:8333"
  # remote "e2e:" for direct rclone calls in this test
  -e RCLONE_CONFIG=/dev/null
  -e RCLONE_CONFIG_E2E_TYPE=s3
  -e RCLONE_CONFIG_E2E_PROVIDER=Other
  -e RCLONE_CONFIG_E2E_ENV_AUTH=true
  -e RCLONE_CONFIG_E2E_ENDPOINT="http://$ID-s3:8333"
  -e S3_BUCKET_PATH=s3://backups/postgresql
  -e PGSSLMODE=disable
  -e BACKUP_DATABASE=app
  -e BACKUP_HOST="$ID-src"
  -e BACKUP_USER=postgres
  -e BACKUP_PASSWORD="$PASS"
  -e RESTORE_DATABASE=app_staging
  -e RESTORE_HOST="$ID-dst"
  -e RESTORE_USER=postgres
  -e RESTORE_PASSWORD="$PASS"
)
# run_no_aws_keys: without AWS_ENV, for the credential chain tests at the end
run_no_aws_keys() { docker run --rm --network "$NET" --read-only --tmpfs /tmp "${COMMON_ENV[@]}" "$@"; }
run() { run_no_aws_keys "${AWS_ENV[@]}" "$@"; }

bucket_created=""
for _ in $(seq 60); do
  run --entrypoint rclone "$IMAGE" mkdir e2e:backups >/dev/null 2>&1 && bucket_created=1 && break
  sleep 1
done
[[ -n "$bucket_created" ]] || fail "could not create S3 bucket"

log "seeding an expired backup for retention test"
run --entrypoint sh "$IMAGE" -c 'echo old | rclone rcat e2e:backups/postgresql/app/app-20200101T000000Z.dump'

log "backup (encrypted, retention 7 days)"
run -e AGE_RECIPIENTS="$AGE_PUB" -e BACKUP_KEEP_DAYS=7 "$IMAGE" backup

log "list"
listing="$(run "$IMAGE" list)"
echo "$listing"
grep -q 'app-20200101T000000Z.dump' <<<"$listing" && fail "expired backup was not pruned"
grep -qE '^app-[0-9]{8}T[0-9]{6}Z\.dump\.age$' <<<"$listing" || fail "encrypted backup not found"

log "restore without RESTORE_CONFIRM must be refused"
if run -e AGE_IDENTITY="$AGE_KEY" "$IMAGE" restore; then
  fail "restore ran without confirmation"
fi

log "restore without decryption key must fail"
if run -e RESTORE_CONFIRM=app_staging "$IMAGE" restore; then
  fail "restore of encrypted backup succeeded without a key"
fi

log "restore latest backup into app_staging (twice, to check it is repeatable)"
run -e RESTORE_CONFIRM=app_staging -e AGE_IDENTITY="$AGE_KEY" "$IMAGE" restore
run -e RESTORE_CONFIRM=app_staging -e AGE_IDENTITY="$AGE_KEY" "$IMAGE" restore

users="$(psql_in "$ID-dst" app_staging 'SELECT count(*) FROM public.users')"
invoices="$(psql_in "$ID-dst" app_staging 'SELECT count(*) FROM billing.invoices')"
stale="$(psql_in "$ID-dst" app_staging 'SELECT count(*) FROM public.users WHERE id = -1')"
[[ "$users" == 1000 ]] || fail "expected 1000 users, got $users"
[[ "$invoices" == 500 ]] || fail "expected 500 invoices, got $invoices"
[[ "$stale" == 0 ]] || fail "stale data was not replaced"

latest_backup() { run "$IMAGE" list | tail -n 1; }
# Table of contents of an unencrypted backup of app
# shellcheck disable=SC2016 # expanded by the shell in the container
archive_listing() {
  run --entrypoint sh "$IMAGE" -c 'rclone copyto "e2e:backups/postgresql/app/$1" /tmp/a.dump && pg_restore --list /tmp/a.dump' _ "$1"
}

log "unencrypted backup + restore of a specific file, PG_DUMP_EXTRA_OPTS overrides the default compression"
run -e PG_DUMP_EXTRA_OPTS="--compress=9" "$IMAGE" backup
file="$(latest_backup)"
grep -q 'Compression: gzip' <<<"$(archive_listing "$file")" || fail "--compress=9 did not override the default compression"
run -e RESTORE_CONFIRM=app_staging "$IMAGE" restore "$file"

log "S3_UPLOAD_EXTRA_OPTS with rclone flags (multipart upload, checksum verified by rclone)"
before="$(run "$IMAGE" list | wc -l)"
run -e S3_UPLOAD_EXTRA_OPTS="--s3-upload-cutoff=0 --s3-chunk-size=5Mi" "$IMAGE" backup
after="$(run "$IMAGE" list | wc -l)"
((after == before + 1)) || fail "backup with S3_UPLOAD_EXTRA_OPTS did not upload ($before -> $after backups)"

# In the "up" run the source server is the older one, so this is a restore into an older server
log "restore into the source server (postgres ${SOURCE_PG_VERSION})"
psql_in "$ID-src" postgres "CREATE DATABASE app_old"
run -e RESTORE_CONFIRM=app_old -e RESTORE_DATABASE=app_old -e RESTORE_HOST="$ID-src" "$IMAGE" restore "$file"
users="$(psql_in "$ID-src" app_old 'SELECT count(*) FROM public.users')"
[[ "$users" == 1000 ]] || fail "expected 1000 users in app_old, got $users"

# Restores the latest backup into database $2 on server $1 and checks the planner statistics:
# loaded from the dump on a server of the client tools' version, skipped on an older one.
restore_with_statistics() {
  local container="$1" db="$2" out major rel_stats col_stats
  out="$(run -e RESTORE_CONFIRM="$db" -e RESTORE_DATABASE="$db" -e RESTORE_HOST="$container" "$IMAGE" restore 2>&1)" \
    || fail "restore of a dump with statistics into $container failed: $out"
  major="$(($(psql_in "$container" postgres 'SHOW server_version_num') / 10000))"
  rel_stats="$(psql_in "$container" "$db" "SELECT reltuples::int FROM pg_class WHERE oid = 'public.users'::regclass")"
  col_stats="$(psql_in "$container" "$db" "SELECT count(*) FROM pg_stats WHERE schemaname = 'public' AND tablename = 'users'")"
  if ((major >= CLIENT_MAJOR)); then
    [[ "$rel_stats" == 1000 && "$col_stats" -gt 0 ]] \
      || fail "statistics not restored into PostgreSQL $major (reltuples $rel_stats, pg_stats rows $col_stats)"
  else
    grep -q 'statistics in the dump are not restored' <<<"$out" || fail "skipped statistics not reported: $out"
    [[ "$col_stats" == 0 ]] || fail "statistics restored into PostgreSQL $major"
  fi
}

log "default backup: zstd, with statistics (including extended statistics), restored into both servers"
psql_in "$ID-src" app "CREATE STATISTICS public.users_stats (ndistinct, dependencies) ON id, name FROM public.users; ANALYZE"
run "$IMAGE" backup
toc="$(archive_listing "$(latest_backup)")"
grep -q 'Compression: zstd' <<<"$toc" || fail "default backup is not compressed with zstd"
grep -q ' STATISTICS DATA ' <<<"$toc" || fail "default backup has no statistics"
restore_with_statistics "$ID-dst" app_staging
restore_with_statistics "$ID-src" app_old

log "no statistics with --exclude-table-data (they contain column values), unless asked for"
out="$(run -e PG_DUMP_EXTRA_OPTS="--exclude-table-data=billing.invoices" "$IMAGE" backup 2>&1)" || fail "backup failed: $out"
grep -q 'statistics are not dumped' <<<"$out" || fail "skipped statistics not reported: $out"
if grep -q ' STATISTICS DATA ' <<<"$(archive_listing "$(latest_backup)")"; then
  fail "backup with --exclude-table-data has statistics"
fi
run -e PG_DUMP_EXTRA_OPTS="--exclude-table-data=billing.invoices --statistics" "$IMAGE" backup
grep -q ' STATISTICS DATA ' <<<"$(archive_listing "$(latest_backup)")" || fail "--statistics was not honored"

log "options that can't be combined with --statistics don't get it"
for opts in --schema-only --data-only --no-statistics; do
  run -e PG_DUMP_EXTRA_OPTS="$opts" "$IMAGE" backup >/dev/null 2>&1 || fail "backup with $opts failed"
done

log "failed restore must exit non-zero"
if run -e RESTORE_CONFIRM=app_staging -e RESTORE_USER=nobody "$IMAGE" restore "$file"; then
  fail "restore with bad credentials reported success"
fi

log "restore failing midway must roll back completely"
# A public-only dump cannot --clean public.users while billing.invoices references it
psql_in "$ID-dst" app_staging "INSERT INTO public.users (id, name) VALUES (5000, 'marker')"
run -e PG_DUMP_EXTRA_OPTS="--schema=public" "$IMAGE" backup
if run -e RESTORE_CONFIRM=app_staging "$IMAGE" restore; then
  fail "conflicting restore reported success"
fi
marker="$(psql_in "$ID-dst" app_staging 'SELECT count(*) FROM public.users WHERE id = 5000')"
[[ "$marker" == 1 ]] || fail "failed restore was not rolled back"

log "default PGSSLMODE (require) must refuse a server without TLS"
if run -e PGSSLMODE= "$IMAGE" backup; then
  fail "backup connected to a server without TLS using the default PGSSLMODE"
fi

psql_in "$ID-tls" postgres "CREATE DATABASE tls_app" >/dev/null
psql_in "$ID-tls" postgres "CREATE DATABASE tls_restore" >/dev/null
psql_in "$ID-tls" tls_app "CREATE TABLE t (id int); INSERT INTO t SELECT generate_series(1, 77)" >/dev/null
TLS_ENV=(
  -v "$ID-certs:/certs:ro"
  -e PGSSLMODE=verify-full
  -e PGSSLROOTCERT=/certs/ca.crt
  -e BACKUP_DATABASE=tls_app
  -e BACKUP_HOST="$ID-tls"
  -e RESTORE_DATABASE=tls_restore
  -e RESTORE_CONFIRM=tls_restore
  -e RESTORE_HOST="$ID-tls"
)

log "backup + restore over TLS with certificate verification (verify-full)"
run "${TLS_ENV[@]}" "$IMAGE" backup
run "${TLS_ENV[@]}" "$IMAGE" restore
rows="$(psql_in "$ID-tls" tls_restore 'SELECT count(*) FROM t')"
[[ "$rows" == 77 ]] || fail "expected 77 rows restored over TLS, got $rows"

log "verify-full must reject a certificate signed by an unknown CA"
if run "${TLS_ENV[@]}" -e PGSSLROOTCERT=/certs/other-ca.crt "$IMAGE" backup; then
  fail "verify-full accepted a certificate from an unknown CA"
fi

log "verify-full must reject a host name that is not in the certificate"
if run "${TLS_ENV[@]}" -e BACKUP_HOST="$ID-tls-alias" "$IMAGE" backup; then
  fail "verify-full accepted a host name mismatch"
fi

log "AWS credentials from a shared credentials file, no AWS_* keys in the environment"
docker volume create "$ID-aws" >/dev/null
docker run --rm -v "$ID-aws:/aws" alpine:3.24 sh -c \
  'printf "[default]\naws_access_key_id = test-key\naws_secret_access_key = test-secret\n" >/aws/credentials && chmod 644 /aws/credentials'
AWS_FILE_ENV=(-v "$ID-aws:/aws:ro" -e AWS_SHARED_CREDENTIALS_FILE=/aws/credentials)
before="$(run_no_aws_keys "${AWS_FILE_ENV[@]}" "$IMAGE" list | wc -l)"
run_no_aws_keys "${AWS_FILE_ENV[@]}" "$IMAGE" backup
after="$(run_no_aws_keys "${AWS_FILE_ENV[@]}" "$IMAGE" list | wc -l)"
((after == before + 1)) || fail "backup with file-based credentials did not upload ($before -> $after backups)"

log "restore with a bucket that can't be listed must fail, not report missing backups"
if out="$(run -e AWS_SECRET_ACCESS_KEY=wrong -e RESTORE_CONFIRM=app_staging "$IMAGE" restore 2>&1)"; then
  fail "restore succeeded with wrong AWS credentials"
fi
grep -q 'cannot list' <<<"$out" || fail "listing error not reported: $out"

log "backup without any AWS credentials must fail"
if run_no_aws_keys "$IMAGE" backup; then
  fail "backup succeeded without AWS credentials"
fi

log "backup killed by SIGTERM (job deadline, pod eviction) must be reported as failed"
# pg_dump waits for the table lock, so the backup is still running when it is stopped
docker exec -d -e PGPASSWORD="$PASS" "$ID-src" psql -U postgres -d app -c "BEGIN; LOCK TABLE public.users; SELECT pg_sleep(60)"
# Stopped once pg_dump is waiting for the lock, i.e. in the middle of the dump
(
  for _ in $(seq 120); do
    [[ "$(psql_in "$ID-src" postgres "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'pg_dump' AND wait_event_type = 'Lock'")" != 0 ]] && break
    sleep 0.25
  done
  docker stop "$ID-killed" >/dev/null
) &
out="$(run --name "$ID-killed" "$IMAGE" backup 2>&1)" || true
wait
grep -q 'dumping' <<<"$out" || fail "the backup did not start: $out"
grep -q 'backup .* failed with exit code 143' <<<"$out" || fail "killed backup was not reported as failed: $out"

log "ALL TESTS PASSED"
