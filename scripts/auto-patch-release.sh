#!/usr/bin/env bash
#
# Run by the security-scan workflow after it rebuilt the image as postgresql-backup-restore:rebuilt.
# Releases a patch version when the rebuild fixes vulnerabilities of the published image or has a
# newer pg_dump: commits it to main, tags it and runs ci on the tag, which tests, scans and publishes.
# When a person is needed (a rebuild doesn't help, main has unreleased changes, ci failed on the tag),
# it opens or updates one issue and fails. The next run that needs nobody closes the issue.
#
# Environment: IMAGE (the published image), PUBLISHED_REPORT and REBUILT_REPORT (files written by
# .github/actions/trivy-scan), RUN_URL, GH_TOKEN, GITHUB_STEP_SUMMARY (optional).

set -Eeuo pipefail

cd "$(dirname "$0")/.."

readonly CHART=helm/Chart.yaml
readonly REBUILT=postgresql-backup-restore:rebuilt
readonly ISSUE_TITLE="Security scan needs attention"

summary() { printf '%s\n' "$1" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"; }

open_issues() { gh issue list --state open --search "in:title \"${ISSUE_TITLE}\"" --json number --jq '.[].number'; }

# Usage: needs_person <what to do>
needs_person() {
  local number body
  summary "**Needs you:** $1"
  body="$1"$'\n\n'"${report}"$'\n\n'"Scan: ${RUN_URL}"
  number="$(open_issues | head -n 1)"
  if [[ -n "$number" ]]; then
    gh issue edit "$number" --body "$body"
  else
    gh issue create --title "$ISSUE_TITLE" --body "$body"
  fi
  exit 1
}

close_issues() {
  local number
  for number in $(open_issues); do
    gh issue close "$number" --comment "$1"
  done
}

# Usage: list <file>; the vulnerabilities as a Markdown list
list() { if [[ -s "$1" ]]; then sed 's/^/- /' "$1"; else echo "- none"; fi; }

pg_dump_version() { docker run --rm --entrypoint pg_dump "$1" --version | awk '{print $NF}'; }
published_pg="$(pg_dump_version "$IMAGE")"
rebuilt_pg="$(pg_dump_version "$REBUILT")"

report="### Vulnerabilities in the published image (CRITICAL and HIGH with a fix)
$(list "$PUBLISHED_REPORT")

### Still there after a rebuild
$(list "$REBUILT_REPORT")

pg_dump: published ${published_pg}, rebuilt ${rebuilt_pg}"
summary "$report"
summary ""

# ci doesn't publish an image that fails the scan
if [[ -s "$REBUILT_REPORT" ]]; then
  needs_person "A rebuild doesn't fix everything, so nothing was released. The fixes exist upstream, but Alpine or the official postgres image doesn't ship them yet. Usually waiting is enough: the scan retries every week and releases by itself. If it can't wait, check whether a newer ALPINE_VERSION in the Dockerfile has the fixed package and release by hand (scripts/release.sh)."
fi

entries=""
if [[ -s "$PUBLISHED_REPORT" ]]; then
  fixed="$(cut -d' ' -f1 "$PUBLISHED_REPORT" | sort -u | paste -sd, - | sed 's/,/, /g')"
  entries+=$'    - kind: security\n'"      description: \"Rebuilt with the latest Alpine packages, fixes ${fixed}\""$'\n'
fi
if [[ "$published_pg" != "$rebuilt_pg" ]]; then
  entries+=$'    - kind: changed\n'"      description: PostgreSQL ${rebuilt_pg} client tools"$'\n'
fi
if [[ -z "$entries" ]]; then
  summary "**Nothing to do:** the published image is up to date."
  close_issues "The published image has no known fixable vulnerabilities: ${RUN_URL}"
  exit 0
fi

# Only a rebuild of the released code is released without a person
version="$(sed -n 's/^version: *//p' "$CHART")"
if [[ "$version" == *-* ]] ||
  ! git ls-remote --exit-code --tags origin "refs/tags/v${version}" >/dev/null ||
  ! git fetch --quiet --depth=1 origin "refs/tags/v${version}:refs/tags/v${version}" ||
  ! git diff --quiet "v${version}" HEAD -- Dockerfile pg_backup_restore.sh helm; then
  needs_person "A rebuild fixes the published image, but main has unreleased changes, so it wasn't released by itself. Release main by hand, see scripts/release.sh."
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
  needs_person "v${next} is tagged, but ci didn't finish successfully: ${ci_url}. Re-run its failed jobs to publish."
fi
summary "**Released v${next}:** ${ci_url}"
close_issues "Fixed in v${next}: ${ci_url}"
