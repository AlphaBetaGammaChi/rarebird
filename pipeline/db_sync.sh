#!/usr/bin/env bash
# Keep notables.sqlite in a GitHub release instead of git.
#
# The db outgrew GitHub's 100 MB per-file limit for git pushes; release
# files may be up to 2 GB and don't bloat the repo history.
#
#   db_sync.sh restore   fetch the newest saved db (first run: use the
#                        copy that is still committed in the repo)
#   db_sync.sh save      upload the current db, keep the newest 3 copies
#
# Needs GH_TOKEN, GH_REPO (owner/repo) and, for save, GITHUB_RUN_ID.
set -euo pipefail
cd "$(dirname "$0")"

DB=notables.sqlite
TAG=data
KEEP=3

# Prints "id<TAB>name" per saved copy, newest first. Returns 1 only if the
# release doesn't exist; any other API error aborts, so that a network blip
# can never make us fall back to (and then re-save) an outdated db.
list_copies() {
  local err id
  err=$(mktemp)
  if ! id=$(gh api "repos/$GH_REPO/releases/tags/$TAG" -q .id 2>"$err"); then
    if grep -q "HTTP 404" "$err"; then return 1; fi
    cat "$err" >&2
    exit 3
  fi
  gh api "repos/$GH_REPO/releases/$id/assets?per_page=100" \
    -q 'map(select(.state == "uploaded" and (.name | startswith("notables-")))) | sort_by(.created_at) | reverse | .[] | [.id, .name] | @tsv' || exit 3
}

check_db() {
  python3 - "$1" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
ok = db.execute("PRAGMA quick_check").fetchone()[0]
n = db.execute("SELECT COUNT(*) FROM notables").fetchone()[0]
if ok != "ok" or not n:
    raise SystemExit(f"db check failed: {ok}, {n} notables")
print(f"db ok: {n} notables")
PY
}

case "${1:-}" in
  restore)
    rc=0
    copies=$(list_copies) || rc=$?
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 1 ]; then exit "$rc"; fi
    if [ -z "$copies" ]; then
      echo "no saved copy yet — starting from the committed $DB"
    else
      id=$(head -n1 <<<"$copies" | cut -f1)
      echo "restoring $(head -n1 <<<"$copies" | cut -f2)"
      gh api "repos/$GH_REPO/releases/assets/$id" \
        -H "Accept: application/octet-stream" | gunzip > "$DB.tmp"
      mv "$DB.tmp" "$DB"
    fi
    check_db "$DB"
    ;;
  save)
    check_db "$DB"
    out="${RUNNER_TEMP:-/tmp}/notables-$(date -u +%Y%m%d)-$GITHUB_RUN_ID-${GITHUB_RUN_ATTEMPT:-1}.sqlite.gz"
    gzip -c "$DB" > "$out"
    rc=0
    list_copies >/dev/null || rc=$?
    if [ "$rc" -eq 1 ]; then
      gh release create "$TAG" --repo "$GH_REPO" --prerelease \
        --title "Pipeline database" \
        --notes "Working database of the daily forecast. Managed by pipeline/db_sync.sh; do not delete."
    fi
    gh release upload "$TAG" "$out" --repo "$GH_REPO" --clobber
    # prune only after the new copy is safely up
    list_copies | tail -n +$((KEEP + 1)) | while IFS=$'\t' read -r id name; do
      echo "pruning $name"
      gh api -X DELETE "repos/$GH_REPO/releases/assets/$id"
    done
    ;;
  *) echo "usage: $0 restore|save" >&2; exit 2 ;;
esac
