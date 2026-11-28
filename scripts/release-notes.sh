#!/usr/bin/env bash
#
# Prints the GitHub release notes for a version: how to install it and the changes
# listed in artifacthub.io/changes of helm/Chart.yaml. CI creates the release with them.
#
# Usage: scripts/release-notes.sh X.Y.Z

set -Eeuo pipefail

cd "$(dirname "$0")/.."

readonly CHART=helm/Chart.yaml

version="${1:-}"
[[ -n "$version" ]] || { echo "usage: scripts/release-notes.sh X.Y.Z" >&2; exit 64; }

cat <<EOF
\`\`\`sh
docker pull abohatyrenko/postgresql-backup-restore:${version}
helm upgrade --install pg-backup oci://ghcr.io/abohatyrenko/charts/postgresql-backup-restore --version ${version} -f values.yaml
\`\`\`

## Changes
EOF

# The entries of the artifacthub.io/changes block. awk capitalizes: macOS still ships bash 3.2.
changes="$(awk '
  /^  artifacthub\.io\/changes: \|/ { inside = 1; next }
  inside && !/^    / { inside = 0 }
  inside && /^    - kind: / { kind = toupper(substr($3, 1, 1)) substr($3, 2) }
  inside && /^      description: / {
    sub(/^      description: /, "")
    if ($0 ~ /^".*"$/) { $0 = substr($0, 2, length($0) - 2); gsub(/\\"/, "\"") }
    printf "- **%s:** %s\n", kind, $0
  }
' "$CHART")"
[[ -n "$changes" ]] || { echo "no artifacthub.io/changes in ${CHART}" >&2; exit 1; }
printf '%s\n' "$changes"
