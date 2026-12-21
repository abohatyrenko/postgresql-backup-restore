#!/usr/bin/env bash
#
# Run by the security-scan workflow after it rebuilt the image as postgresql-backup-restore:rebuilt.
# Opens a patch release PR when the rebuild fixes vulnerabilities of the published image or has a
# newer pg_dump. Opens an issue when the published image is vulnerable and a rebuild doesn't help yet.
#
# Environment: IMAGE (the published image), PUBLISHED_SCAN and REBUILT_SCAN (success or failure),
# BRANCH, RUN_URL, GH_TOKEN.

set -Eeuo pipefail

cd "$(dirname "$0")/.."

readonly CHART=helm/Chart.yaml
readonly REBUILT=postgresql-backup-restore:rebuilt

if [[ -n "$(gh pr list --head "$BRANCH" --state open --json number --jq '.[].number')" ]]; then
  echo "a patch release PR from ${BRANCH} is open already"
  exit 0
fi

pg_dump_version() { docker run --rm --entrypoint pg_dump "$1" --version | awk '{print $NF}'; }
published_pg="$(pg_dump_version "$IMAGE")"
rebuilt_pg="$(pg_dump_version "$REBUILT")"
echo "pg_dump: published ${published_pg}, rebuilt ${rebuilt_pg}"

entries=""
# shortcut: a scan that failed for another reason (registry down) also counts, the PR links the run to check
if [[ "$PUBLISHED_SCAN" == failure ]]; then
  if [[ "$REBUILT_SCAN" != success ]]; then
    title="Published image has vulnerabilities a rebuild doesn't fix yet"
    if [[ -z "$(gh issue list --state open --search "in:title \"${title}\"" --json number --jq '.[].number')" ]]; then
      gh issue create --title "$title" --body "Alpine or the official postgres image hasn't shipped the fixes yet. The weekly scan retries; see ${RUN_URL}"
    fi
    exit 0
  fi
  entries+=$'    - kind: security\n      description: Rebuilt with the latest Alpine package security fixes\n'
fi
if [[ "$published_pg" != "$rebuilt_pg" ]]; then
  entries+="    - kind: changed"$'\n'"      description: PostgreSQL ${rebuilt_pg} client tools"$'\n'
fi
if [[ -z "$entries" ]]; then
  echo "nothing to release"
  exit 0
fi

# A version that has no tag yet is unreleased work on main: the entries join it
version="$(sed -n 's/^version: *//p' "$CHART")"
keep=1
if ! git ls-remote --exit-code --tags origin "refs/tags/v${version}" >/dev/null; then
  next="$version"
elif [[ "$version" == *-* ]]; then
  next="${version%%-*}" # a released candidate: the final release gets the fixes
else
  IFS=. read -r major minor patch <<<"$version"
  next="${major}.${minor}.$((patch + 1))"
  keep=0
fi
scripts/release.sh "$next" >/dev/null

# New entries go first; the released version's entries are dropped
ENTRIES="${entries%$'\n'}" KEEP="$keep" awk '
  /^  artifacthub\.io\/changes: \|/ { print; print ENVIRON["ENTRIES"]; inside = 1; next }
  inside && /^    / { if (ENVIRON["KEEP"] == 1) print; next }
  { inside = 0; print }
' "$CHART" >"${CHART}.new"
mv "${CHART}.new" "$CHART"
scripts/check-version.sh

git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
git switch -c "$BRANCH"
git commit -am "Release ${next}: rebuilt image"
git push --force origin "$BRANCH"

gh pr create --base main --head "$BRANCH" --title "Release ${next}: rebuilt image" --body "$(
  cat <<EOF
Opened by the security-scan workflow: ${RUN_URL}

- Published image scan: ${PUBLISHED_SCAN}, rebuilt image scan: ${REBUILT_SCAN}
- pg_dump: published ${published_pg}, rebuilt ${rebuilt_pg}

CI is started by the same workflow, merge when its checks on this PR are green.
After merging, push the tag \`v${next}\` on the merge commit to publish.
EOF
)"

# GitHub holds back pull_request runs of PRs opened with the workflow token, but lets it dispatch a workflow
gh workflow run ci.yml --ref "$BRANCH"
