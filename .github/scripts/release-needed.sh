#!/usr/bin/env bash
# release-needed.sh: whether HEAD has something to release (release.yml on a push to main). Prints "yes" when
# server/, container/, client/ or extension/ differ from the newest release tag merged into HEAD, or when there is
# no release yet; else "no". Compared with the last release rather than the pushed commits, so a change whose own run
# did not publish (main moved on meanwhile, or the run failed) is released by the next push to main.
set -euo pipefail
shopt -s inherit_errexit
export LC_ALL=C
here="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$here/release-common.sh"

(($# == 0)) || die "usage: release-needed.sh"
git rev-parse --verify --quiet HEAD >/dev/null || die "not in a git repository with a commit"
prev=''
mapfile -t tags < <(git tag --list "${TAG_PREFIX}*" --merged HEAD --sort=-v:refname)
for t in "${tags[@]}"; do
  if [[ "$t" =~ ^${TAG_PREFIX}[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    prev="$t"
    break
  fi
done
if [[ -z "$prev" ]]; then
  echo "yes"
  echo "no release yet" >&2
elif git diff --quiet "$prev" HEAD -- server container client extension; then
  echo "no"
  echo "server/, container/, client/ and extension/ are as in $prev" >&2
else
  echo "yes"
  echo "changed since $prev" >&2
fi
