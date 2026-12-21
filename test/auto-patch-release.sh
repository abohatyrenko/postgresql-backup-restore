#!/usr/bin/env bash
#
# Checks when scripts/auto-patch-release.sh releases and when it asks for a person.
# Runs it in a temporary clone with a local origin; gh and docker are stubs.

set -Eeuo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir "$tmp/bin"
cat >"$tmp/bin/docker" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *:rebuilt* ]]; then echo "pg_dump (PostgreSQL) $REBUILT_PG"; else echo "pg_dump (PostgreSQL) 19.0"; fi
EOF
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$GH_LOG"
case "$1 $2" in
  "workflow run") echo https://github.com/o/r/actions/runs/1 ;;
  "run watch") exit "$CI_EXIT" ;;
  "issue list") echo "$OPEN_ISSUE" ;;
esac
EOF
chmod +x "$tmp/bin/docker" "$tmp/bin/gh"

cve="CVE-2026-1 busybox 1.0-r1 -> 1.0-r2"

# Usage: check <name> <published CVEs> <rebuilt CVEs> <rebuilt pg_dump> <ci exit> <change on main> <open issue> <expected tag> <expected exit> <expected gh call>
check() {
  local dir="$tmp/$1" tag status=0
  mkdir -p "$dir/work"
  cp -R "$root/helm" "$root/scripts" "$root/Dockerfile" "$root/pg_backup_restore.sh" "$dir/work"
  git init -q --bare "$dir/origin"
  cd "$dir/work"
  scripts/release.sh 1.2.3 >/dev/null
  git init -q
  git config user.name test
  git config user.email test@example.com
  git config commit.gpgsign false
  git config tag.gpgsign false
  git remote add origin "$dir/origin"
  git add -A
  git commit -qm released
  git push -q origin HEAD:refs/heads/main HEAD:refs/tags/v1.2.3
  if [[ -n "$6" ]]; then
    echo "# change" >>"$6"
    git commit -qam change
    git push -q origin HEAD:refs/heads/main
  fi

  : >"$dir/gh.log"
  printf '%s' "${2:+$2$'\n'}" >"$dir/published"
  printf '%s' "${3:+$3$'\n'}" >"$dir/rebuilt"
  PATH="$tmp/bin:$PATH" GH_LOG="$dir/gh.log" IMAGE=published PUBLISHED_REPORT="$dir/published" \
    REBUILT_REPORT="$dir/rebuilt" REBUILT_PG="$4" CI_EXIT="$5" OPEN_ISSUE="$7" RUN_URL=url \
    GITHUB_STEP_SUMMARY="$dir/summary" scripts/auto-patch-release.sh >"$dir/out" 2>&1 || status=$?

  tag="$(git --git-dir="$dir/origin" tag --list v1.2.4)"
  if [[ "$tag" != "$8" || "$status" != "$9" ]] || ! grep -q -- "${10}" "$dir/gh.log" ||
    { [[ -n "$8" ]] && [[ "$(git --git-dir="$dir/origin" rev-parse main)" != "$(git --git-dir="$dir/origin" rev-parse v1.2.4)" ]]; } ||
    { [[ -n "$8" && -n "$2" ]] && ! grep -q "^- \*\*Security:\*\* .*fixes CVE-2026-1$" <<<"$(scripts/release-notes.sh 1.2.4)"; }; then
    echo "FAIL: $1 (exit ${status})" >&2
    cat "$dir/out" "$dir/gh.log" >&2
    exit 1
  fi
  echo "ok: $1"
}

released="workflow run ci.yml --ref v1.2.4"
check security-fix "$cve" "" 19.0 0 "" "" v1.2.4 0 "$released"
check new-pg-dump "" "" 19.1 0 "" "" v1.2.4 0 "$released"
check unrelated-changes "$cve" "" 19.0 0 scripts/release.sh "" v1.2.4 0 "$released"
check fixed-closes-issue "$cve" "" 19.0 0 "" 7 v1.2.4 0 "issue close 7"
check ci-failed "$cve" "" 19.0 1 "" "" v1.2.4 1 "issue create"
check rebuild-vulnerable "$cve" "$cve" 19.0 0 "" "" "" 1 "issue create"
check issue-updated "$cve" "$cve" 19.0 0 "" 7 "" 1 "issue edit 7"
check unreleased-changes "$cve" "" 19.0 0 Dockerfile "" "" 1 "issue create"
check nothing-new "" "" 19.0 0 "" "" "" 0 "issue list"
