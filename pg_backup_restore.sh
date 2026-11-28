#!/usr/bin/env bash
#
# Logical backup/restore of a PostgreSQL database to/from S3-compatible storage.
#
# Usage:
#   pg_backup_restore.sh backup
#   pg_backup_restore.sh restore [backup-file-name]   # latest backup if omitted
#   pg_backup_restore.sh list
#
# All configuration is done through environment variables, see README.md.
# *_EXTRA_OPTS values are split on whitespace, so a single option value can't contain spaces.

set -Eeuo pipefail
umask 077

readonly SCRIPT_NAME="${0##*/}"

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

# Storage
S3_BUCKET_PATH="${S3_BUCKET_PATH:-}"
S3_BUCKET_PATH="${S3_BUCKET_PATH%/}"
S3_ENDPOINT="${S3_ENDPOINT:-}"
S3_PROVIDER="${S3_PROVIDER:-}"
S3_UPLOAD_EXTRA_OPTS="${S3_UPLOAD_EXTRA_OPTS:-}"
S3_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"

# Backup source
BACKUP_DATABASE="${BACKUP_DATABASE:-}"
BACKUP_HOST="${BACKUP_HOST:-}"
BACKUP_PORT="${BACKUP_PORT:-5432}"
BACKUP_USER="${BACKUP_USER:-}"
BACKUP_PASSWORD="${BACKUP_PASSWORD:-}"
PG_DUMP_EXTRA_OPTS="${PG_DUMP_EXTRA_OPTS:-}"
BACKUP_KEEP_DAYS="${BACKUP_KEEP_DAYS:-0}"

# Restore target
RESTORE_DATABASE="${RESTORE_DATABASE:-}"
RESTORE_SOURCE_DATABASE="${RESTORE_SOURCE_DATABASE:-${BACKUP_DATABASE:-$RESTORE_DATABASE}}"
RESTORE_HOST="${RESTORE_HOST:-}"
RESTORE_PORT="${RESTORE_PORT:-5432}"
RESTORE_USER="${RESTORE_USER:-}"
RESTORE_PASSWORD="${RESTORE_PASSWORD:-}"
RESTORE_CONFIRM="${RESTORE_CONFIRM:-}"
RESTORE_ROLE="${RESTORE_ROLE:-}"
RESTORE_CLEAN="${RESTORE_CLEAN:-true}"
RESTORE_NO_OWNER="${RESTORE_NO_OWNER:-true}"
RESTORE_NO_PRIVILEGES="${RESTORE_NO_PRIVILEGES:-true}"
RESTORE_SINGLE_TRANSACTION="${RESTORE_SINGLE_TRANSACTION:-true}"
PG_RESTORE_EXTRA_OPTS="${PG_RESTORE_EXTRA_OPTS:-}"

# Encryption (https://age-encryption.org)
AGE_RECIPIENTS="${AGE_RECIPIENTS:-}"
AGE_IDENTITY="${AGE_IDENTITY:-}"
AGE_IDENTITY_FILE="${AGE_IDENTITY_FILE:-}"

# Notifications
SLACK_WEBHOOK_URL="${SLACK_WEBHOOK_URL:-}"
NOTIFY_ON="${NOTIFY_ON:-failure}" # failure | always | never
HEARTBEAT_URL="${HEARTBEAT_URL:-}"
HEARTBEAT_FAIL_URL="${HEARTBEAT_FAIL_URL:-}"

WORK_DIR="${WORK_DIR:-/tmp/pg-backup-restore}"

# Never fall back to an unencrypted connection unless explicitly asked to.
export PGSSLMODE="${PGSSLMODE:-require}"
export PGCONNECT_TIMEOUT="${PGCONNECT_TIMEOUT:-30}"

# S3 is accessed with rclone. s3://bucket/path stands for an rclone S3 remote that takes
# credentials from the AWS credential chain (AWS_ACCESS_KEY_ID/AWS_SECRET_ACCESS_KEY, shared
# credentials file, IRSA / EKS Pod Identity, instance profile) and S3_ENDPOINT / AWS_REGION.
# No rclone config file is needed; without one rclone prints a notice on every call.
export RCLONE_CONFIG="${RCLONE_CONFIG:-/dev/null}"
export RCLONE_CONFIG_S3URL_TYPE=s3
export RCLONE_CONFIG_S3URL_ENV_AUTH=true
# Backup credentials usually may not create buckets
export RCLONE_CONFIG_S3URL_NO_CHECK_BUCKET=true
if [[ -n "$S3_ENDPOINT" ]]; then
  export RCLONE_CONFIG_S3URL_PROVIDER="${S3_PROVIDER:-Other}"
  export RCLONE_CONFIG_S3URL_ENDPOINT="$S3_ENDPOINT"
  # Outside AWS there is no instance profile. Without credentials the AWS SDK would retry
  # the EC2 metadata endpoint for minutes before failing.
  export AWS_EC2_METADATA_DISABLED="${AWS_EC2_METADATA_DISABLED:-true}"
else
  export RCLONE_CONFIG_S3URL_PROVIDER="${S3_PROVIDER:-AWS}"
fi
if [[ -n "$S3_REGION" ]]; then export RCLONE_CONFIG_S3URL_REGION="$S3_REGION"; fi

COMMAND="${1:-}"
TMP_DIR=""
SUMMARY=""
# Set when the command ran to its end, see on_exit
FINISHED=""

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

log() { printf '%s [%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "${*:2}" >&2; }
info() { log INFO "$@"; }
warn() { log WARN "$@"; }
die() { log ERROR "$@"; exit 1; }

require_env() {
  local name missing=()
  for name in "$@"; do
    [[ -n "${!name:-}" ]] || missing+=("$name")
  done
  ((${#missing[@]} == 0)) || die "missing required environment variable(s): ${missing[*]}"
}

is_true() { [[ "${1,,}" =~ ^(1|true|yes|on)$ ]]; }

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  printf '%s' "$s"
}

notify_slack() {
  [[ -n "$SLACK_WEBHOOK_URL" ]] || return 0
  curl -fsS -m 15 --retry 3 -H 'Content-Type: application/json' \
    -d "{\"text\": \"$(json_escape "$1")\"}" "$SLACK_WEBHOOK_URL" >/dev/null \
    || warn "failed to send Slack notification"
}

ping_url() {
  [[ -n "$1" ]] || return 0
  curl -fsS -m 15 --retry 3 "$1" >/dev/null || warn "failed to ping heartbeat URL"
}

on_exit() {
  local rc=$?
  # When the shell is killed by a signal (job deadline, pod eviction), $? is the status of the
  # last finished command, usually 0: without this an interrupted run is reported as a success.
  if ((rc == 0)) && [[ -z "$FINISHED" ]]; then rc=143; fi
  [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]] && rm -rf -- "$TMP_DIR"
  case "$COMMAND" in backup | restore) ;; *) return "$rc" ;; esac

  local context="${COMMAND}${SUMMARY:+ ${SUMMARY}}"
  if ((rc == 0)); then
    [[ "$NOTIFY_ON" == "always" ]] && notify_slack ":white_check_mark: ${context} succeeded"
    [[ "$COMMAND" == "backup" ]] && ping_url "$HEARTBEAT_URL"
  else
    log ERROR "${context} failed with exit code ${rc}"
    [[ "$NOTIFY_ON" != "never" ]] && notify_slack ":x: ${context} FAILED (exit code ${rc}), check the job logs"
    [[ "$COMMAND" == "backup" ]] && ping_url "$HEARTBEAT_FAIL_URL"
  fi
  return "$rc"
}
trap on_exit EXIT

make_tmp_dir() {
  mkdir -p -- "$WORK_DIR"
  TMP_DIR="$(mktemp -d "${WORK_DIR}/run.XXXXXX")"
}

# rclone with s3://bucket/path arguments translated to the "s3url" remote, so that
# logs and messages can use the paths as the user wrote them
rcl() {
  local arg args=()
  for arg in "$@"; do
    [[ "$arg" == s3://* ]] && arg="s3url:${arg#s3://}"
    args+=("$arg")
  done
  rclone "${args[@]}"
}

# Prints backup file names under s3 "directory" $1, oldest first (by upload time, not by name).
# A directory that does not exist yet has no backups; any other listing error is fatal,
# so that a restore never reports "no backups" because the bucket was not readable.
list_backups() {
  local listing status=0
  listing="$(rcl lsf --files-only --use-server-modtime --format tp --separator $'\t' "${1}/")" || status=$?
  # rclone exit code 3: directory not found
  ((status == 0 || status == 3)) || die "cannot list ${1}/ (rclone exit code ${status})"
  sort -t $'\t' -k1,1 <<<"$listing" | cut -f2- | grep -E '\.dump(\.age)?$' || true
}

validate_dump() {
  info "validating dump archive"
  pg_restore --list "$1" >/dev/null || die "dump archive is not readable by pg_restore"
}

restore_psql() {
  PGPASSWORD="$RESTORE_PASSWORD" psql \
    --host="$RESTORE_HOST" \
    --port="$RESTORE_PORT" \
    --username="$RESTORE_USER" \
    --dbname="$RESTORE_DATABASE" \
    --no-password \
    --no-psqlrc \
    --quiet \
    --set=ON_ERROR_STOP=1 \
    "$@"
}

# Whether a backup with pg_dump options "$@" gets --statistics (planner statistics, so a restored
# database has good plans before its first ANALYZE). Not when the options choose themselves, can't
# be combined with it, or leave out the data of some tables: statistics contain column values
# (most common values, histogram bounds), which would still be in the backup.
dump_statistics_by_default() {
  local opt
  for opt in "$@"; do
    case "$opt" in --statistics* | --no-statistics | -s | --schema-only | -a | --data-only) return 1 ;; esac
  done
  for opt in "$@"; do
    if [[ "$opt" == --exclude-table-data* ]]; then
      info "statistics are not dumped: with --exclude-table-data they would contain values of the excluded data (add --statistics to dump them anyway)"
      return 1
    fi
  done
}

major_version() { grep -oE '[0-9]+' <<<"$1" | head -n 1; }

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------

do_backup() {
  require_env S3_BUCKET_PATH BACKUP_DATABASE BACKUP_HOST BACKUP_USER
  [[ "$BACKUP_KEEP_DAYS" =~ ^[0-9]+$ ]] || die "BACKUP_KEEP_DAYS must be a non-negative integer"

  local timestamp file_name s3_dir local_file upload_file s3_target
  timestamp="$(date -u +%Y%m%dT%H%M%SZ)"
  file_name="${BACKUP_DATABASE}-${timestamp}.dump"
  s3_dir="${S3_BUCKET_PATH}/${BACKUP_DATABASE}"
  SUMMARY="of ${BACKUP_DATABASE}@${BACKUP_HOST}"

  make_tmp_dir
  local_file="${TMP_DIR}/${file_name}"

  local -a dump_opts=() default_opts=()
  read -r -a dump_opts <<<"$PG_DUMP_EXTRA_OPTS"
  # zstd: about as small as gzip, several times faster to compress and decompress.
  # Archives of pg_dump 19 need pg_restore 17 or newer whatever the compression, zstd needs 16.
  default_opts=(--compress=zstd)
  if dump_statistics_by_default "${dump_opts[@]}"; then default_opts+=(--statistics); fi

  info "dumping ${BACKUP_DATABASE} from ${BACKUP_HOST}:${BACKUP_PORT} (sslmode=${PGSSLMODE}, options: ${default_opts[*]}${dump_opts[*]:+ ${dump_opts[*]}})"
  # The defaults come first, so that PG_DUMP_EXTRA_OPTS overrides them (the last --compress wins)
  PGPASSWORD="$BACKUP_PASSWORD" pg_dump \
    --host="$BACKUP_HOST" \
    --port="$BACKUP_PORT" \
    --username="$BACKUP_USER" \
    --dbname="$BACKUP_DATABASE" \
    --format=custom \
    --no-password \
    --file="$local_file" \
    "${default_opts[@]}" \
    "${dump_opts[@]}"

  validate_dump "$local_file"

  upload_file="$local_file"
  if [[ -n "$AGE_RECIPIENTS" ]]; then
    local -a recipients=() age_args=()
    local r
    read -r -a recipients <<<"${AGE_RECIPIENTS//,/ }"
    for r in "${recipients[@]}"; do age_args+=(--recipient "$r"); done
    info "encrypting dump for ${#recipients[@]} age recipient(s)"
    age "${age_args[@]}" --output "${local_file}.age" "$local_file"
    rm -f -- "$local_file"
    upload_file="${local_file}.age"
  fi

  s3_target="${s3_dir}/${upload_file##*/}"
  local -a upload_opts=()
  read -r -a upload_opts <<<"$S3_UPLOAD_EXTRA_OPTS"
  info "uploading $(du -h "$upload_file" | cut -f1) to ${s3_target}"
  # rclone compares size and checksum of the uploaded object with the local file
  rcl copyto "${upload_opts[@]}" "$upload_file" "$s3_target"

  SUMMARY="${SUMMARY} -> ${s3_target}"
  # 10#: a value like 08 is decimal, not invalid octal
  if ((10#$BACKUP_KEEP_DAYS > 0)); then prune_backups "$s3_dir"; fi

  info "backup finished: ${s3_target}"
}

# Deletes backups older than BACKUP_KEEP_DAYS. Only files following the
# <db>-<YYYYmmddTHHMMSSZ>.dump[.age] naming are considered; the newest backup is always kept.
# The new backup is already uploaded when this runs, so a failure here is reported but does
# not fail the backup: a failed job would be retried and dump the database once more.
prune_backups() {
  local s3_dir="$1" cutoff listing name ts newest not_deleted=0
  cutoff="$(date -u -d "-$((10#$BACKUP_KEEP_DAYS)) days" +%Y%m%dT%H%M%SZ)"
  # Not read in a process substitution, where a listing error would go unnoticed
  if ! listing="$(list_backups "$s3_dir")"; then
    report_prune_failure "expired backups were not removed"
    return 0
  fi
  newest="$(tail -n 1 <<<"$listing")"
  info "removing backups older than ${BACKUP_KEEP_DAYS} day(s) (before ${cutoff})"

  local pattern="^${BACKUP_DATABASE//./\\.}-([0-9]{8}T[0-9]{6}Z)\\.dump(\\.age)?$"
  while IFS= read -r name; do
    [[ "$name" =~ $pattern ]] || continue
    ts="${BASH_REMATCH[1]}"
    if [[ "$ts" < "$cutoff" && "$name" != "$newest" ]]; then
      info "deleting expired backup ${name}"
      rcl deletefile "${s3_dir}/${name}" || not_deleted=$((not_deleted + 1))
    fi
  done <<<"$listing"
  if ((not_deleted > 0)); then report_prune_failure "${not_deleted} expired backup(s) could not be deleted"; fi
}

report_prune_failure() {
  warn "$1"
  [[ "$NOTIFY_ON" == "never" ]] || notify_slack ":warning: backup ${SUMMARY} succeeded, but $1; check the job logs"
}

do_restore() {
  require_env S3_BUCKET_PATH RESTORE_DATABASE RESTORE_SOURCE_DATABASE RESTORE_HOST RESTORE_USER
  [[ "$RESTORE_CONFIRM" == "$RESTORE_DATABASE" ]] \
    || die "restore overwrites ${RESTORE_DATABASE}@${RESTORE_HOST}; set RESTORE_CONFIRM=${RESTORE_DATABASE} to proceed"

  local s3_dir="${S3_BUCKET_PATH}/${RESTORE_SOURCE_DATABASE}" file_name="${1:-}" local_file listing
  local server_version client_major server_major
  SUMMARY="of ${RESTORE_DATABASE}@${RESTORE_HOST}"

  # Also checks the connection before a large backup is downloaded
  server_version="$(restore_psql --tuples-only --no-align --command='SHOW server_version_num')" \
    || die "cannot connect to ${RESTORE_DATABASE} on ${RESTORE_HOST}:${RESTORE_PORT}"
  server_major=$((10#$server_version / 10000))
  client_major="$(major_version "$(pg_restore --version)")"

  if [[ -z "$file_name" ]]; then
    listing="$(list_backups "$s3_dir")"
    file_name="$(tail -n 1 <<<"$listing")"
    [[ -n "$file_name" ]] || die "no backups found in ${s3_dir}/"
    info "no backup file given, using latest: ${file_name}"
  fi
  SUMMARY="${SUMMARY} from ${file_name}"

  make_tmp_dir
  local_file="${TMP_DIR}/${file_name}"

  info "downloading ${s3_dir}/${file_name}"
  rcl copyto "${s3_dir}/${file_name}" "$local_file"

  if [[ "$local_file" == *.age ]]; then
    local identity_file="$AGE_IDENTITY_FILE"
    if [[ -z "$identity_file" ]]; then
      [[ -n "$AGE_IDENTITY" ]] || die "backup is encrypted, set AGE_IDENTITY or AGE_IDENTITY_FILE"
      identity_file="${TMP_DIR}/identity.txt"
      printf '%s\n' "$AGE_IDENTITY" >"$identity_file"
    fi
    info "decrypting backup"
    age --decrypt --identity "$identity_file" --output "${local_file%.age}" "$local_file"
    rm -f -- "$local_file"
    local_file="${local_file%.age}"
  fi

  validate_dump "$local_file"

  local -a restore_opts=() psql_opts=()
  is_true "$RESTORE_CLEAN" && restore_opts+=(--clean --if-exists)
  is_true "$RESTORE_NO_OWNER" && restore_opts+=(--no-owner)
  is_true "$RESTORE_NO_PRIVILEGES" && restore_opts+=(--no-privileges)
  is_true "$RESTORE_SINGLE_TRANSACTION" && psql_opts+=(--single-transaction)
  [[ -n "$RESTORE_ROLE" ]] && restore_opts+=(--role="$RESTORE_ROLE")
  local -a extra_opts=()
  read -r -a extra_opts <<<"$PG_RESTORE_EXTRA_OPTS"

  # Statistics in a dump (pg_dump --statistics) are loaded with functions whose input
  # follows the client tools' version: pg_dump 19 writes extended statistics that only a 19
  # server accepts, even for a dump of an older server. An older target gets the dump without
  # statistics (the planner collects its own with ANALYZE/autovacuum), unless
  # PG_RESTORE_EXTRA_OPTS asks for them explicitly.
  if ((server_major < client_major)) && [[ " ${extra_opts[*]} " != *" --statistics"* ]]; then
    restore_opts+=(--no-statistics)
    # grep -c reads the whole listing: grep -q would stop early and fail pg_restore (pipefail)
    if pg_restore --list "$local_file" | grep -c ' STATISTICS DATA ' >/dev/null; then
      info "target server is PostgreSQL ${server_major}, older than the client tools (${client_major}): statistics in the dump are not restored, run ANALYZE after the restore"
    fi
  fi

  # pg_restore renders SQL and psql applies it, instead of pg_restore connecting
  # directly: a newer pg_restore emits settings older servers reject
  # (e.g. "SET transaction_timeout" from v17), which are dropped from the preamble here.
  # The preamble is a few dozen lines; only the first 100 are filtered so a table row
  # that happens to look like this setting is never touched.
  info "restoring into ${RESTORE_DATABASE} on ${RESTORE_HOST}:${RESTORE_PORT} (PostgreSQL ${server_major}, sslmode=${PGSSLMODE})"
  pg_restore --file=- "${restore_opts[@]}" "${extra_opts[@]}" "$local_file" \
    | awk 'NR <= 100 && /^SET transaction_timeout = /{ next } { print }' \
    | restore_psql "${psql_opts[@]}" >/dev/null

  info "restore finished: ${RESTORE_DATABASE} from ${file_name}"
}

do_list() {
  require_env S3_BUCKET_PATH
  local name="${1:-${BACKUP_DATABASE:-$RESTORE_SOURCE_DATABASE}}"
  [[ -n "$name" ]] || die "pass a database name or set BACKUP_DATABASE"
  list_backups "${S3_BUCKET_PATH}/${name}"
}

usage() {
  cat >&2 <<EOF
Usage:
  ${SCRIPT_NAME} backup                 dump BACKUP_DATABASE and upload it to S3
  ${SCRIPT_NAME} restore [file-name]    restore RESTORE_DATABASE (latest backup if no file given)
  ${SCRIPT_NAME} list [database-name]   list available backups, oldest first
EOF
}

case "$COMMAND" in
  backup) do_backup ;;
  restore) do_restore "${2:-}" ;;
  list) do_list "${2:-}" ;;
  -h | --help | help) usage ;;
  *) usage; exit 64 ;;
esac
FINISHED=1
