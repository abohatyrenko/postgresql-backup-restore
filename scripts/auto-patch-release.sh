#!/usr/bin/env bash
#
# Run by the security-scan workflow after it rebuilt the image as postgresql-backup-restore:rebuilt.
# Releases a patch version when the rebuild fixes vulnerabilities of the published image or has a
# newer pg_dump: commits it to main, tags it and runs ci on the tag, which tests, scans and publishes.
# Opens an issue instead when a person is needed: a rebuild doesn't help yet, main has unreleased
# changes, or ci failed on the tag.
#
# Environment: IMAGE (the published image), PUBLISHED_SCAN and REBUILT_SCAN (success or failure),
# RUN_URL, GH_TOKEN.

set -Eeuo pipefail

cd "$(dirname "$0")/.."

readonly CHART=helm/Chart.yaml
readonly REBUILT=postgresql-backup-restore:rebuilt

# Usage: open_issue <title> <body>; does nothing when an issue with the title is open
open_issue() {
  if [[ -z "$(gh issue list --state open --search "in:title \"$1\"" --json number --jq '.[].number')" ]]; then
    gh issue create --title "$1" --body "$2"
  fi
}

pg_dump_version() { docker run --rm --entrypoint pg_dump "$1" --version | awk '{print $NF}'; }
published_pg="$(pg_dump_version "$IMAGE")"
rebuilt_pg="$(pg_dump_version "$REBUILT")"
echo "pg_dump: published ${published_pg}, rebuilt ${rebuilt_pg}"

entries=""
# shortcut: a scan that failed for another reason (Trivy database down) also counts, at worst it's a needless patch release
if [[ "$PUBLISHED_SCAN" == failure ]]; then
  entries+=$'    - kind: security\n      description: Rebuilt with the latest Alpine package security fixes\n'
fi
if [[ "$published_pg" != "$rebuilt_pg" ]]; then
  entries+="    - kind: changed"$'\n'"      description: PostgreSQL ${rebuilt_pg} client tools"$'\n'
fi
if [[ -z "$entries" ]]; then
  echo "nothing to release"
  exit 0
fi

# ci wouldn't publish an image that fails the scan
if [[ "$REBUILT_SCAN" != success ]]; then
  open_issue "Rebuilt image has vulnerabilities, no patch release" \
    "Alpine or the official postgres image hasn't shipped the fixes yet. The weekly scan retries; see ${RUN_URL}"
  exit 0
fi

# Only a rebuild of the released code is released without a person
version="$(sed -n 's/^version: *//p' "$CHART")"
if [[ "$version" == *-* ]] ||
  ! git ls-remote --exit-code --tags origin "refs/tags/v${version}" >/dev/null ||
  ! git fetch --quiet --depth=1 origin "refs/tags/v${version}:refs/tags/v${version}" ||
  ! git diff --quiet "v${version}" HEAD -- Dockerfile pg_backup_restore.sh helm; then
  open_issue "Security rebuild needs a manual release" \
    "A rebuild fixes the published image, but main has unreleased changes. Release them, see scripts/release.sh; scan: ${RUN_URL}"
  exit 0
fi

IFS=. read -r major minor patch <<<"$version"
next="${major}.${minor}.$((patch + 1))"
scripts/release.sh "$next" >/dev/null

# The released version's entries are replaced
ENTRIES="${entries%$'\n'}" awk '
  /^  artifacthub\.io\/changes: \|/ { print; print ENVIRON["ENTRIES"]; inside = 1; next }
  inside && /^    / { next }
  { inside = 0; print }
' "$CHART" >"${CHART}.new"
mv "${CHART}.new" "$CHART"
scripts/check-version.sh "v${next}"

git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
git commit -qam "Release ${next}: rebuilt image"
git tag "v${next}"
git push --atomic origin HEAD:refs/heads/main "refs/tags/v${next}"

# GitHub starts no workflow for a push with the workflow token, but lets it dispatch one
ci_url="$(gh workflow run ci.yml --ref "v${next}")"
echo "ci: ${ci_url}"
if ! gh run watch "${ci_url##*/}" --exit-status --interval 15 >/dev/null; then
  open_issue "Release v${next} failed" "v${next} is tagged, but ci didn't finish successfully: ${ci_url}. Re-run its failed jobs to publish."
  exit 1
fi
