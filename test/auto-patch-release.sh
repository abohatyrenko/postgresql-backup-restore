#!/usr/bin/env bash
#
# Checks when scripts/auto-patch-release.sh releases and when it opens an issue.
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
sed -i.bak "/no gh calls/d" "$GH_LOG"
echo "$*" >>"$GH_LOG"
case "$1 $2" in
  "workflow run") echo https://github.com/o/r/actions/runs/1 ;;
  "run watch") exit "$CI_EXIT" ;;
esac
EOF
chmod +x "$tmp/bin/docker" "$tmp/bin/gh"

# Usage: check <name> <published scan> <rebuilt scan> <rebuilt pg_dump> <ci exit> <change on main> <expected tag> <expected gh call>
check() {
  local dir="$tmp/$1" tag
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

  echo "no gh calls" >"$dir/gh.log"
  PATH="$tmp/bin:$PATH" GH_LOG="$dir/gh.log" IMAGE=published PUBLISHED_SCAN="$2" REBUILT_SCAN="$3" REBUILT_PG="$4" \
    CI_EXIT="$5" RUN_URL=url scripts/auto-patch-release.sh >"$dir/out" 2>&1 || true

  tag="$(git --git-dir="$dir/origin" tag --list v1.2.4)"
  if [[ "$tag" != "$7" ]] || ! grep -q -- "$8" "$dir/gh.log" ||
    { [[ -n "$7" ]] && [[ "$(git --git-dir="$dir/origin" rev-parse main)" != "$(git --git-dir="$dir/origin" rev-parse v1.2.4)" ]]; }; then
    echo "FAIL: $1" >&2
    cat "$dir/out" "$dir/gh.log" >&2
    exit 1
  fi
  echo "ok: $1"
}

check security-fix failure success 19.0 0 "" v1.2.4 "workflow run ci.yml --ref v1.2.4"
check new-pg-dump success success 19.1 0 "" v1.2.4 "workflow run ci.yml --ref v1.2.4"
check ci-failed failure success 19.0 1 "" v1.2.4 "issue create --title Release v1.2.4 failed"
check rebuild-vulnerable failure failure 19.0 0 "" "" "issue create --title Rebuilt image"
check unreleased-changes failure success 19.0 0 Dockerfile "" "issue create --title Security rebuild"
check unrelated-changes failure success 19.0 0 scripts/release.sh v1.2.4 "workflow run ci.yml --ref v1.2.4"
check nothing-new success success 19.0 0 "" "" "no gh calls"
