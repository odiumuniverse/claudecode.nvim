#!/usr/bin/env bash
# Merge upstream/main into the current branch and delete the upstream files listed in fork/cleanup.txt.
#
#   fork/sync.sh             fetch upstream, merge it, delete the listed files, commit the merge
#   fork/sync.sh --continue  commit the merge once its conflicts are resolved and added
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

list="fork/cleanup.txt"

die() {
  echo "sync: $*" >&2
  exit 1
}

merge_in_progress() {
  git rev-parse -q --verify MERGE_HEAD >/dev/null
}

# Deleting a listed file also settles its conflict: upstream changed a file we do not keep.
cleanup() {
  local paths=() line
  while IFS= read -r line; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    paths+=("$line")
  done <"$list"
  # -f: the merge has staged upstream's new and changed files, and git rm keeps staged changes without it.
  git rm -r -q -f --ignore-unmatch -- "${paths[@]}"
}

finish() {
  cleanup
  local unmerged path
  unmerged=$(git diff --name-only --diff-filter=U)
  if [[ -n "$unmerged" ]]; then
    while IFS= read -r path; do
      echo "  $path" >&2
    done <<<"$unmerged"
    die "resolve these, git add them, then run 'fork/sync.sh --continue'"
  fi
  git commit -q --no-edit --cleanup=strip
  echo "sync: merged upstream/main $(git rev-parse --short HEAD^2) as $(git rev-parse --short HEAD)"
}

case "${1:-}" in
--continue)
  merge_in_progress || die "no merge in progress"
  finish
  ;;
"")
  merge_in_progress && die "a merge is in progress: finish it with 'fork/sync.sh --continue'"
  if ! git diff --quiet || ! git diff --cached --quiet; then
    die "commit or stash your changes first"
  fi
  git fetch -q upstream
  if git merge-base --is-ancestor upstream/main HEAD; then
    echo "sync: already up to date with upstream/main"
    exit 0
  fi
  # Our ci.yml copies jobs of upstream's test.yml, which the cleanup deletes, so its changes never conflict.
  base=$(git merge-base HEAD upstream/main)
  if ! git diff --quiet "$base" upstream/main -- .github/workflows/test.yml; then
    echo "sync: upstream changed its test.yml; port what ci.yml needs from: git diff $base upstream/main -- .github/workflows/test.yml"
  fi
  git merge -q --no-ff --no-commit -m "Merge upstream/main $(git rev-parse --short upstream/main)" upstream/main || true
  merge_in_progress || die "git merge did not start"
  finish
  ;;
*)
  die "unknown argument: $1"
  ;;
esac
