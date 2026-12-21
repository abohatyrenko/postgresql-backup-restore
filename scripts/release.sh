#!/usr/bin/env bash
#
# Sets the version of the next release in helm/Chart.yaml: version, appVersion
# and the image in artifacthub.io/images (the chart and the image share one version).
#
# Usage: scripts/release.sh X.Y.Z
#
# Release steps:
# 1. Run this script and describe the release in artifacthub.io/changes of helm/Chart.yaml.
# 2. Merge the PR.
# 3. Push the tag vX.Y.Z on the merge commit. CI checks that the tag matches the chart version, scans the image,
#    publishes it to Docker Hub, the chart to oci://ghcr.io/abohatyrenko/charts and creates the GitHub release
#    from artifacthub.io/changes (scripts/release-notes.sh). An existing release is left as it is; to reword it:
#    gh release edit vX.Y.Z --notes-file notes.md
#
# Rebuilds that only bring security fixes or a newer pg_dump are released by scripts/auto-patch-release.sh.
#
# Release candidates (vX.Y.Z-rc.N) are published without the latest and X.Y tags; pre-release chart versions
# are only installed with --devel or an explicit --version.

set -Eeuo pipefail

cd "$(dirname "$0")/.."

readonly CHART=helm/Chart.yaml

version="${1:-}"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]]; then
  echo "usage: scripts/release.sh X.Y.Z" >&2
  exit 64
fi

# -i.bak: the only form of in-place editing both GNU and BSD sed understand
sed -i.bak -E \
  -e "s/^version: .*/version: ${version}/" \
  -e "s/^appVersion: .*/appVersion: \"${version}\"/" \
  -e "s|^( *image: abohatyrenko/postgresql-backup-restore:).*|\\1${version}|" \
  "$CHART"
rm "${CHART}.bak"

scripts/check-version.sh
echo "Next: describe the release in artifacthub.io/changes of ${CHART}, then merge and tag vX.Y.Z (see the top of this script)"
