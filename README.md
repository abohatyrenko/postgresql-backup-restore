# PostgreSQL backup/restore to S3

[![Artifact Hub](https://img.shields.io/endpoint?url=https://artifacthub.io/badge/repository/postgresql-backup-restore)](https://artifacthub.io/packages/search?repo=postgresql-backup-restore)
[![security-scan](https://github.com/abohatyrenko/postgresql-backup-restore/actions/workflows/security-scan.yml/badge.svg)](https://github.com/abohatyrenko/postgresql-backup-restore/actions/workflows/security-scan.yml)

Logical backups (`pg_dump`, custom format) of a PostgreSQL database to any S3-compatible storage
(AWS S3, DigitalOcean Spaces, MinIO, ...) and restore from them. Ships as a Docker image and a Helm chart
that runs backups as a Kubernetes CronJob.

> [!IMPORTANT]
> **New defaults in 3.1.0:** backups are compressed with **zstd** (was gzip) and include the **planner statistics**.
> Restoring them needs `pg_restore` 17 or newer, which archives of the PostgreSQL 19 client tools need anyway;
> this image's own restore handles everything, including restores into older servers.
> Opt out with `PG_DUMP_EXTRA_OPTS="--compress=gzip --no-statistics"`. See [Compression](#compression) and
> [Planner statistics](#planner-statistics).

Features:

- PostgreSQL 19 client tools: backs up servers from 9.2 to 19, restores into older servers too (as long as the dump uses no newer features)
- zstd compression and planner statistics in every backup, so a restored database is fast right away
- every dump is validated with `pg_restore --list`, rclone verifies size and checksum of the upload
- optional client-side encryption with [age](https://age-encryption.org)
- retention (`BACKUP_KEEP_DAYS`)
- atomic restore (single transaction): a failed restore leaves the target database untouched
- restore guard: a restore only runs when `RESTORE_CONFIRM` equals the target database name
- Slack notifications and heartbeat pings (healthchecks.io, Better Stack, Cronitor, ...)
- TLS required by default (`PGSSLMODE=require`)
- AWS credentials from env vars or the default credential chain (IRSA, instance profile, ...)
- non-root, read-only root filesystem friendly image for `linux/amd64` and `linux/arm64`

## Usage

```sh
docker run --rm \
  -e AWS_ACCESS_KEY_ID=... -e AWS_SECRET_ACCESS_KEY=... \
  -e S3_BUCKET_PATH=s3://my-bucket/postgresql \
  -e BACKUP_DATABASE=app \
  -e BACKUP_HOST=db.example.com \
  -e BACKUP_USER=backup \
  -e BACKUP_PASSWORD=... \
  abohatyrenko/postgresql-backup-restore backup
```

Commands:

| Command | Description |
|---|---|
| `backup` | Dump `BACKUP_DATABASE` and upload it to `S3_BUCKET_PATH/<db>/<db>-<YYYYmmddTHHMMSSZ>.dump[.age]` |
| `restore [file]` | Restore the latest backup (or the given file name) of `RESTORE_SOURCE_DATABASE` into `RESTORE_DATABASE` |
| `list [db]` | List backups, oldest first |

The script also runs outside Docker; it needs `bash`, `pg_dump`/`pg_restore`/`psql`, [rclone](https://rclone.org), `curl` and, for encryption, `age`.

### Configuration

**Storage**

| Variable | Default | Description |
|---|---|---|
| `S3_BUCKET_PATH` | (required) | e.g. `s3://my-bucket/postgresql` |
| `S3_ENDPOINT` | AWS | Endpoint of S3-compatible storage, e.g. `https://fra1.digitaloceanspaces.com` |
| `S3_PROVIDER` | `AWS`, or `Other` with `S3_ENDPOINT` | rclone [S3 provider](https://rclone.org/s3/#s3-provider), e.g. `DigitalOcean`, `Minio`, `Cloudflare` |
| `AWS_REGION` | | Region of the bucket. Required on AWS unless the bucket is in `us-east-1` |
| `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` | | Optional, any [AWS SDK credential source](https://docs.aws.amazon.com/sdkref/latest/guide/standardized-credentials.html) works: shared credentials file, IRSA, EKS Pod Identity, instance profile. With `S3_ENDPOINT` the EC2 instance profile is off (`AWS_EC2_METADATA_DISABLED=true`) unless set otherwise |
| `S3_UPLOAD_EXTRA_OPTS` | | Extra [rclone flags](https://rclone.org/s3/) for the upload, e.g. `--s3-server-side-encryption AES256 --s3-storage-class STANDARD_IA` |
| `RCLONE_<FLAG>` | | Any [rclone flag](https://rclone.org/flags/) for all S3 calls, e.g. `RCLONE_BWLIMIT=10M`, `RCLONE_RETRIES=5` |

**Backup**

| Variable | Default | Description |
|---|---|---|
| `BACKUP_DATABASE` | (required) | |
| `BACKUP_HOST` | (required) | |
| `BACKUP_PORT` | `5432` | DigitalOcean managed databases use `25060` |
| `BACKUP_USER` | (required) | |
| `BACKUP_PASSWORD` | | |
| `PG_DUMP_EXTRA_OPTS` | | Extra `pg_dump` options, e.g. `--schema=public` or `--exclude-table-data=audit_log`. They come after the defaults `--compress=zstd --statistics` and override them |
| `BACKUP_KEEP_DAYS` | `0` (keep all) | Delete backups older than N days after a successful backup. The newest backup is never deleted. A failed cleanup is reported (log, Slack) without failing the backup |
| `AGE_RECIPIENTS` | | age public key(s), comma or space separated. When set, backups are encrypted |

**Restore**

| Variable | Default | Description |
|---|---|---|
| `RESTORE_DATABASE` | (required) | Target database, must exist |
| `RESTORE_CONFIRM` | (required) | Must equal `RESTORE_DATABASE` |
| `RESTORE_SOURCE_DATABASE` | `BACKUP_DATABASE`, else `RESTORE_DATABASE` | Which database's backups to restore, e.g. restore `app` backups into `app_staging` |
| `RESTORE_HOST` | (required) | |
| `RESTORE_PORT` | `5432` | |
| `RESTORE_USER` | (required) | |
| `RESTORE_PASSWORD` | | |
| `RESTORE_ROLE` | | Run the restore as this role (`SET ROLE`), so restored objects are owned by it |
| `RESTORE_CLEAN` | `true` | Drop existing objects before restoring them |
| `RESTORE_NO_OWNER` / `RESTORE_NO_PRIVILEGES` | `true` | Skip ownership / GRANTs from the dump (useful when roles differ between environments) |
| `RESTORE_SINGLE_TRANSACTION` | `true` | All or nothing |
| `PG_RESTORE_EXTRA_OPTS` | | Extra `pg_restore` options, e.g. `--no-statistics` |
| `AGE_IDENTITY` / `AGE_IDENTITY_FILE` | | age secret key (content or file path) to decrypt `.age` backups |

**Connection, notifications**

| Variable | Default | Description |
|---|---|---|
| `PGSSLMODE` | `require` | Use `verify-full` with `PGSSLROOTCERT` to also verify the server certificate (DigitalOcean provides a CA certificate) |
| `PGSSLROOTCERT`, `PGCONNECT_TIMEOUT`, ... | | Any [libpq environment variable](https://www.postgresql.org/docs/current/libpq-envars.html) |
| `SLACK_WEBHOOK_URL` | | Slack incoming webhook |
| `NOTIFY_ON` | `failure` | `failure`, `always` or `never` |
| `HEARTBEAT_URL` | | Pinged after every successful backup. Use a dead man's switch to get alerted when backups stop running at all |
| `HEARTBEAT_FAIL_URL` | | Pinged when a backup fails, e.g. `https://hc-ping.com/<uuid>/fail` |
| `WORK_DIR` | `/tmp/pg-backup-restore` | Scratch space; needs room for the full dump |

### Encryption

```sh
docker run --rm --entrypoint age-keygen abohatyrenko/postgresql-backup-restore
# Public key: age1...        -> AGE_RECIPIENTS for backups
# AGE-SECRET-KEY-1...        -> AGE_IDENTITY for restores, store it somewhere safe outside the cluster
```

Only the public key is needed to make backups, so a compromised backup job cannot read old backups.

### Restoring

```sh
docker run --rm \
  -e S3_BUCKET_PATH=s3://my-bucket/postgresql \
  -e RESTORE_SOURCE_DATABASE=app \
  -e RESTORE_DATABASE=app_staging -e RESTORE_CONFIRM=app_staging \
  -e RESTORE_HOST=staging-db.example.com \
  -e RESTORE_USER=app_staging -e RESTORE_PASSWORD=... \
  abohatyrenko/postgresql-backup-restore restore                 # latest
  # ...                                   restore app-20261030T110000Z.dump
```

Test your restores regularly, e.g. with a scheduled restore into a scratch database.

### Compression

Backups are compressed with zstd (`--compress=zstd`, level 3): about the size of gzip, several times faster to
compress and to decompress. For another method or level, e.g. `PG_DUMP_EXTRA_OPTS=--compress=zstd:9` or
`--compress=gzip`. Note that `--compress=9` (or `-Z 9`) means gzip level 9. Older gzip backups restore as before.

The archive format of the PostgreSQL 19 client tools can only be read by `pg_restore` 17 or newer, whatever the
compression (zstd needs 16), so restoring by hand needs a recent `pg_restore`, e.g. from this image.

### Planner statistics

Backups contain the optimizer statistics (`pg_dump --statistics`, including extended statistics from
`CREATE STATISTICS` on PostgreSQL 19 servers), so a restored database has good query plans right away instead of
slow ones until autovacuum gets to `ANALYZE` it. They add little to the backup.

- A restore into a server older than the client tools (now 19) skips them, as such a server can't load them, and
  logs it; run `ANALYZE` there after the restore. Restoring such a backup by hand into an older server needs
  `pg_restore --no-statistics`.
- Statistics contain column values (most common values, histogram bounds). So they are not dumped when
  `PG_DUMP_EXTRA_OPTS` uses `--exclude-table-data` (add `--statistics` to dump them anyway), and they are encrypted
  with the rest of the backup when `AGE_RECIPIENTS` is set.
- Not added with `--schema-only` or `--data-only`, which can't be combined with them. `--no-statistics` turns them off.

### Upgrading to PostgreSQL 19

- PostgreSQL 19 always runs with `standard_conforming_strings = on`. A backup of a server that had it `off`, made by an
  image with older client tools (before 3.1.0), can't be restored into PostgreSQL 19; make a new backup first.
- On PostgreSQL 19 servers, members of `pg_read_all_data` can also read large objects, so a backup role no longer needs
  more than that.
- MD5 password authentication logs a deprecation warning on PostgreSQL 19; switch the backup and restore roles to SCRAM.

## Recommendations for production

- Enable versioning and Object Lock (or at least a lifecycle rule) on the bucket, and give the backup
  credentials only `s3:PutObject`, `s3:GetObject`, `s3:ListBucket` (+ `s3:DeleteObject` if `BACKUP_KEEP_DAYS` is used).
- Use a database role with read-only access for backups, e.g. a member of `pg_read_all_data`.
- Set `HEARTBEAT_URL` or alert on failed Kubernetes Jobs (e.g. `kube_job_status_failed` from kube-state-metrics).
- Logical dumps give daily (or hourly) restore points. If you need point-in-time recovery,
  use the provider's PITR or WAL archiving tools ([WAL-G](https://github.com/wal-g/wal-g), [pgBackRest](https://pgbackrest.org)) in addition.

## Helm chart

See the [chart README](helm/README.md).

## What is tested

Every CI run executes [`test/e2e.sh`](test/e2e.sh) against real PostgreSQL servers and an S3-compatible
server ([SeaweedFS](https://github.com/seaweedfs/seaweedfs)) in Docker, twice: with a backup of PostgreSQL 15 (the oldest
supported major) restored into 19 (the newest), and a backup of 19 restored into 18:

- encrypted and plain backup/restore, retention, restore of the latest or a specific backup, repeated restores
- restore into an older server, rollback of a restore that fails midway
- zstd by default and overridden by `PG_DUMP_EXTRA_OPTS`; planner statistics restored into a PostgreSQL 19 server and
  skipped for an older one, left out with `--exclude-table-data` and options they can't be combined with
- restore guard, missing decryption key and bad credentials fail the job; a backup killed by `SIGTERM` (job deadline, eviction) is reported as failed
- TLS: `verify-full` with a CA certificate; an unknown CA, a host name mismatch and a server without TLS are rejected
- AWS credentials from a shared credentials file instead of environment variables; no credentials or a bucket that can't be listed fail the job
- rclone flags in `S3_UPLOAD_EXTRA_OPTS` (multipart upload)

The Helm chart is linted, its values are validated against `values.schema.json`, the rendered manifests are
validated with kubeconform, and it was tested manually in a kind cluster.

The image is scanned with [Trivy](https://trivy.dev) before it is published: CI fails on critical or high
vulnerabilities that have a fix. The published `latest` image is rescanned every week.

Not tested yet (should work, feedback welcome): DigitalOcean Spaces and other hosted S3-compatible storage,
managed PostgreSQL services, IRSA / EKS Pod Identity (credentials come from the standard AWS SDK credential chain).

## Development

```sh
docker build -t postgresql-backup-restore .
test/e2e.sh   # see "What is tested" above
```

Older PostgreSQL client versions: `docker build --build-arg PG_VERSION=18 .` (any major that has an official
`postgres:<major>-alpine<ALPINE_VERSION>` image; only its client tools are copied into the image).

### Release

The chart and the image share one version: `X.Y.Z` means chart `X.Y.Z` with image `X.Y.Z`.

1. Run `scripts/release.sh X.Y.Z` (sets the version in `helm/Chart.yaml`) and describe the release in
   `artifacthub.io/changes` there.
2. Merge the PR.
3. Push the tag `vX.Y.Z` on the merge commit. CI checks that the tag matches the chart version, scans the image,
   publishes it to Docker Hub, publishes the chart to `oci://ghcr.io/abohatyrenko/charts` and creates the
   GitHub release with the changes from `artifacthub.io/changes` (see `scripts/release-notes.sh`). A release that
   exists already is left as it is. To reword the notes afterwards: `gh release edit vX.Y.Z --notes-file notes.md`.

Release candidates (`vX.Y.Z-rc.N`) are published without the `latest` and `X.Y` tags; pre-release chart
versions are only installed with `--devel` or an explicit `--version`.

## License

[MIT](LICENSE)
