#!/usr/bin/env bash
# release-version.sh <package.json> <run-number>: print the release version, <major>.<minor> of the extension's
# package.json version and the workflow's run number as the patch (release.yml; docs/spec.md «Release»).
# Fails, before anything is built, on a package version or run number that does not make a valid release version.
set -euo pipefail
shopt -s inherit_errexit
export LC_ALL=C

source "$(dirname -- "${BASH_SOURCE[0]}")/release-common.sh"

[ $# -eq 2 ] || die "usage: release-version.sh <package.json> <run-number>"
pkg="$1"
run="$2"
[[ "$run" =~ ^[1-9][0-9]{0,8}$ ]] || die "bad run number: $run"
base="$(jq -r '.version | if type == "string" then . else "" end' -- "$pkg")" || die "cannot read the version in $pkg"
# Major and minor are captured here: any later [[ =~ ]] replaces BASH_REMATCH
[[ "$base" =~ $VERSION_RE ]] || die "bad version in $pkg: $base"
major="${BASH_REMATCH[1]}"
minor="${BASH_REMATCH[2]}"
version="$major.$minor.$run"
[[ "$version" =~ $VERSION_RE ]] || die "bad release version: $version"
printf '%s\n' "$version"
