#!/usr/bin/env bash
# Checks before a commit (and in CI): shell scripts, GitHub Actions workflows, Dockerfiles, committed secrets,
# bats unit tests and English-only text outside Markdown. Every static check CI runs is here, so a commit
# that passes the hook passes CI's lint as well; CI adds only what needs the network or built images.
#
#   ./lint.sh                      check the whole repository
#   ./lint.sh --static             check everything except bats (the CI lint job)
#   ./lint.sh --bats-shard N TOTAL  run one zero-based shard of all bats files in the Linux test image
#   ./lint.sh --install-hook       run it before every commit (git config core.hooksPath .githooks)
#
# Tools: shellcheck, shfmt, actionlint, hadolint, gitleaks, bats-core (brew install shellcheck shfmt actionlint hadolint
# gitleaks bats-core). If a tool is not installed, it runs from a Docker image pinned by digest; shfmt, shellcheck
# and gitleaks run from their images unless the local one is exactly the pinned version (results differ between versions).
# Server tests run in a pinned Linux container (test/helpers/Dockerfile) unless this is Linux with bats and flock:
# the server needs bash 5, flock and GNU tar, which macOS lacks.
# Checks run side by side and print in order. Shellcheck uses every CPU of this machine; Docker-backed server tests
# run as one shard per CPU Docker has (colima: `colima start --cpu N`). FNKC_LINT_JOBS=N caps both.
set -uo pipefail
cd "$(dirname "$0")" || exit 2

mode="${1:-all}"
invalid_args() {
  echo "usage: ./lint.sh [--install-hook | --static | --bats-shard INDEX TOTAL]" >&2
  exit 2
}
case "$mode" in
  --install-hook)
    [ "$#" -eq 1 ] || invalid_args
    git config core.hooksPath .githooks && echo "pre-commit enabled: .githooks/pre-commit -> ./lint.sh"
    exit $?
    ;;
  all) [ "$#" -eq 0 ] || invalid_args ;;
  --static) [ "$#" -eq 1 ] || invalid_args ;;
  --bats-shard)
    [[ "$#" -eq 3 && "$2" =~ ^(0|[1-9][0-9]?)$ && "$3" =~ ^[1-9][0-9]?$ && "$2" -lt "$3" ]] || invalid_args
    ;;
  *) invalid_args ;;
esac
export BATS_TEST_TIMEOUT="${BATS_TEST_TIMEOUT:-90}"

# Images are pinned by digest (the tag is for readers; a moved tag cannot change what runs)
SHELLCHECK_VERSION=0.11.0
SHELLCHECK_IMAGE=koalaman/shellcheck:v$SHELLCHECK_VERSION@sha256:61862eba1fcf09a484ebcc6feea46f1782532571a34ed51fedf90dd25f925a8d
ACTIONLINT_IMAGE=rhysd/actionlint:1.7.12@sha256:b1934ee5f1c509618f2508e6eb47ee0d3520686341fec936f3b79331f9315667
HADOLINT_IMAGE=hadolint/hadolint:v2.14.0@sha256:27086352fd5e1907ea2b934eb1023f217c5ae087992eb59fde121dce9c9ff21e
GITLEAKS_VERSION=8.21.2
GITLEAKS_IMAGE=zricethezav/gitleaks:v$GITLEAKS_VERSION@sha256:0e99e8821643ea5b235718642b93bb32486af9c8162c8b8731f7cbdc951a7f46
SHFMT_VERSION=v3.14.1
SHFMT_IMAGE=mvdan/shfmt:$SHFMT_VERSION@sha256:8c06884a35683d8763fba6c0d9484d11a61a96da65f8d497d6f625825a6043f2
# shfmt style: 2-space indent, indented case arms (also in .editorconfig for editors)
SHFMT_ARGS=(-i 2 -ci)

# local_ok <name>: the local binary exists and any required version matches
local_ok() {
  local version
  command -v "$1" >/dev/null 2>&1 || return 1
  case "$1" in
    shellcheck) shellcheck --version 2>/dev/null | grep -qx "version: $SHELLCHECK_VERSION" ;;
    gitleaks)
      version="$(gitleaks version 2>/dev/null)" && [ "${version#v}" = "$GITLEAKS_VERSION" ]
      ;;
  esac
}

# tool <name> <image> <args>: the local binary, or the same tool in Docker
tool() {
  local name="$1" image="$2"
  shift 2
  if local_ok "$name"; then
    "$name" "$@"
  elif command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    docker run --rm -i -v "$PWD:/repo:ro" -w /repo --entrypoint "$name" "$image" "$@"
  else
    echo "  $name is not installed and Docker is not running: brew install $name" >&2
    return 1
  fi
}

# Checks run side by side (static ones on this machine's CPUs, bats in Docker's); each one's output is kept in a file
# and shown in order once it has ended.
JOBS_DIR="$(mktemp -d)" || exit 2
trap 'rm -rf "$JOBS_DIR"' EXIT
job_titles=()
job_pids=()
failed=""
check() { # check <title> <command...>
  local title="$1" n="${#job_titles[@]}"
  shift
  "$@" >"$JOBS_DIR/check-$n" 2>&1 &
  job_pids+=("$!")
  job_titles+=("$title")
}
report() {
  local i
  for i in "${!job_pids[@]}"; do
    printf '\033[1;34m==>\033[0m %s\n' "${job_titles[$i]}"
    if wait "${job_pids[$i]}"; then cat "$JOBS_DIR/check-$i"; else
      cat "$JOBS_DIR/check-$i"
      failed="$failed ${job_titles[$i]};"
    fi
  done
}

# jobs_count <cpus> <items>: how many to run at once: FNKC_LINT_JOBS if set, otherwise the CPUs, at most the items
jobs_count() {
  local n="${FNKC_LINT_JOBS:-$1}"
  [[ "$n" =~ ^[1-9][0-9]?$ ]] || n=1
  ((n <= $2)) || n="$2"
  ((n >= 1)) || n=1
  echo "$n"
}
HOST_CPUS="$(getconf _NPROCESSORS_ONLN 2>/dev/null)" || HOST_CPUS=1

# shard_of <index> <total> <files...>: every total-th file from index (zero-based) into SHARD; CI uses the same split
shard_of() {
  local index="$1" total="$2" i=0 f
  shift 2
  SHARD=()
  for f in "$@"; do
    if ((i % total == index)); then SHARD+=("$f"); fi
    i=$((i + 1))
  done
}

# Files known to git (tracked and new, minus ignored): exactly what ends up in the repository
files() { git ls-files --cached --others --exclude-standard "$@" | while read -r f; do [ -f "$f" ] && echo "$f"; done; }

docker_ok() { command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; }

# macOS with Colima: when the current Docker context does not answer (e.g. it was left on `default`, whose
# /var/run/docker.sock does not exist) but Colima's does, use Colima's for this run. An explicit DOCKER_CONTEXT or
# DOCKER_HOST is kept as given.
if [ -z "${DOCKER_CONTEXT:-}" ] && [ -z "${DOCKER_HOST:-}" ] && command -v docker >/dev/null 2>&1 &&
  ! docker info >/dev/null 2>&1 && docker --context colima info >/dev/null 2>&1; then
  echo "  Docker: the current context does not answer, using the colima context" >&2
  export DOCKER_CONTEXT=colima
fi

# Shell scripts: *.sh, *.bash, *.bats, files with an sh/bash shebang, and files with a shellcheck shell= directive
SHELL_FILES=()
while read -r f; do
  case "$f" in
    *.sh | *.bash | *.bats) SHELL_FILES+=("$f") ;;
    *) head -n 1 "$f" 2>/dev/null | grep -qE '^#!.*(/|env )(ba)?sh( |$)|^# shellcheck shell=' && SHELL_FILES+=("$f") ;;
  esac
done < <(files)
WORKFLOWS=()
while read -r f; do WORKFLOWS+=("$f"); done < <(files '.github/workflows/*.yml' '.github/workflows/*.yaml')
DOCKERFILES=()
while read -r f; do DOCKERFILES+=("$f"); done < <(files 'Dockerfile' '*/Dockerfile' '*.Dockerfile')
NON_MD=()
while read -r f; do case "$f" in *.md) ;; *) NON_MD+=("$f") ;; esac done < <(files)

BATS_FILES=()
BATS_SERVER=()
BATS_CLIENT=()
while read -r f; do
  BATS_FILES+=("$f")
  case "$f" in
    test/client/*) BATS_CLIENT+=("$f") ;;
    *) BATS_SERVER+=("$f") ;;
  esac
done < <(files 'test/*.bats')

# shfmt: the local binary only if it is the pinned version, otherwise the pinned image
shfmt_check() {
  if [ "$(shfmt --version 2>/dev/null)" = "$SHFMT_VERSION" ]; then
    shfmt -d "${SHFMT_ARGS[@]}" -- "$@"
  elif docker_ok; then
    docker run --rm -v "$PWD:/repo:ro" -w /repo "$SHFMT_IMAGE" -d "${SHFMT_ARGS[@]}" -- "$@"
  else
    echo "  shfmt $SHFMT_VERSION is not installed and Docker is not running" >&2
    return 1
  fi
}

# Include the pins in the tag so changing a build argument selects a fresh local image.
test_image() {
  local sum out
  # shellcheck source=test/helpers/versions.bash
  source test/helpers/versions.bash || return 1
  sum="$(cat test/helpers/Dockerfile test/helpers/install-test-packages.sh test/helpers/versions.bash | git hash-object --stdin)" || return 1
  TEST_IMAGE="fnkc-sh-test:${sum:0:12}"
  if ! docker image inspect "$TEST_IMAGE" >/dev/null 2>&1; then
    out="$(docker build --progress=plain -t "$TEST_IMAGE" -f test/helpers/Dockerfile \
      --build-arg TEST_UBUNTU_IMAGE --build-arg BATS_REF test/helpers 2>&1)" || {
      printf '%s\n' "$out" >&2
      return 1
    }
  fi
}

# bats_run <linux|native> <files...>: output only on failure
bats_run() {
  local where="$1" out
  shift
  if [ "$where" = native ]; then
    out="$(bats "$@" 2>&1)" || {
      printf '%s\n' "$out"
      return 1
    }
  else
    docker_ok || {
      echo "  Docker is not running: the server tests need the Linux test container" >&2
      return 1
    }
    test_image || return 1
    out="$(docker run --rm --network none -e HOME=/tmp -e CI -e BATS_TEST_TIMEOUT \
      -v "$PWD:/repo:ro" "$TEST_IMAGE" "$@" 2>&1)" || {
      printf '%s\n' "$out"
      return 1
    }
  fi
}

# Unit tests (bats-core), test/**/*.bats with fakes on PATH (test/helpers/): server tests on Linux, client tests on
# this machine (they must also pass on macOS and Git Bash), or in the Linux container when bats is not installed.
# In Docker they run as shards in parallel containers, one per CPU Docker has (FNKC_LINT_JOBS overrides).
server_tests() {
  if [ "$(uname -s)" = Linux ] && command -v bats >/dev/null 2>&1 && command -v flock >/dev/null 2>&1; then
    bats_run native "${BATS_SERVER[@]}"
    return
  fi
  docker_ok || {
    echo "  Docker is not running: the server tests need the Linux test container" >&2
    return 1
  }
  test_image || return 1
  local total i rc=0 pids=()
  total="$(jobs_count "$(docker info --format '{{.NCPU}}' 2>/dev/null)" "${#BATS_SERVER[@]}")"
  for ((i = 0; i < total; i++)); do
    shard_of "$i" "$total" "${BATS_SERVER[@]}"
    bats_run linux "${SHARD[@]}" >"$JOBS_DIR/server-$i" 2>&1 &
    pids+=("$!")
  done
  for i in "${!pids[@]}"; do
    wait "${pids[$i]}" || rc=1
    cat "$JOBS_DIR/server-$i"
  done
  return $rc
}
client_tests() {
  if command -v bats >/dev/null 2>&1; then bats_run native "${BATS_CLIENT[@]}"; else bats_run linux "${BATS_CLIENT[@]}"; fi
}

if [ "$mode" = --bats-shard ]; then
  shard_of "$2" "$3" "${BATS_FILES[@]}"
  if [ "${#SHARD[@]}" -ne 0 ]; then
    printf 'Bats shard %s of %s (%s files)\n' "$2" "$3" "${#SHARD[@]}"
    bats_run linux "${SHARD[@]}"
  fi
  exit $?
fi

# Secrets: in the pre-commit hook the staged changes (FNKC_PRE_COMMIT=1), otherwise the whole history. In Docker the
# repository and git's common directory are mounted at their own paths, so worktrees resolve too.
secrets() {
  local args=(git --no-banner --redact --exit-code 1)
  [ -n "${FNKC_PRE_COMMIT:-}" ] && args+=(--pre-commit --staged)
  if local_ok gitleaks; then
    gitleaks "${args[@]}" .
  elif command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    local common
    common="$(cd "$(git rev-parse --git-common-dir)" && pwd)"
    docker run --rm -v "$PWD:$PWD:ro" -v "$common:$common:ro" -w "$PWD" \
      -e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e GIT_CONFIG_VALUE_0='*' \
      "$GITLEAKS_IMAGE" "${args[@]}" "$PWD"
  else
    echo "  gitleaks $GITLEAKS_VERSION is not available locally and Docker is not running" >&2
    return 1
  fi
}

# The pinned local shellcheck runs one process per file on every CPU (each follows its sources on its own,
# so one slow file no longer holds up the rest); each file's report is printed whole. Otherwise the pinned image.
shellcheck_check() {
  if local_ok shellcheck; then
    printf '%s\0' "$@" | xargs -0 -n 1 -P "$(jobs_count "$HOST_CPUS" "$#")" bash -c \
      'out="$(shellcheck -x -S warning -- "$1" 2>&1)" || { printf "%s\n" "$out"; exit 1; }' shellcheck
  else
    tool shellcheck "$SHELLCHECK_IMAGE" -x -S warning "$@"
  fi
}

syntax() {
  local f rc=0
  for f in "${SHELL_FILES[@]}"; do
    case "$f" in *.bats) continue ;; esac
    if head -n 1 "$f" | grep -qE 'bash|shell=bash'; then bash -n "$f" || rc=1; else sh -n "$f" || rc=1; fi
  done
  return $rc
}

# Code, configs and comments are English only; Markdown documents may be in any language.
# Binary files (images etc., as grep -I sees them) are skipped. END sets $? only when the
# scan found something, so a perl error (e.g. invalid UTF-8) still fails the check.
english_only() {
  local text=()
  while IFS= read -r f; do text+=("$f"); done < <(grep -Il '' "$@")
  [ ${#text[@]} -eq 0 ] && return 0
  perl -CSD -ne 'if (/\p{Cyrillic}/) { print "$ARGV:$.: $_"; $bad = 1 } close ARGV if eof; END { $? = 1 if $bad && !$? }' "${text[@]}"
}

[ ${#SHELL_FILES[@]} -eq 0 ] || check "shell syntax (${#SHELL_FILES[@]})" syntax
[ ${#SHELL_FILES[@]} -eq 0 ] || check "shellcheck" shellcheck_check "${SHELL_FILES[@]}"
[ ${#SHELL_FILES[@]} -eq 0 ] || check "shfmt $SHFMT_VERSION" shfmt_check "${SHELL_FILES[@]}"
[ ${#WORKFLOWS[@]} -eq 0 ] || check "actionlint (${#WORKFLOWS[@]})" tool actionlint "$ACTIONLINT_IMAGE" "${WORKFLOWS[@]}"
[ ${#DOCKERFILES[@]} -eq 0 ] || check "hadolint (${#DOCKERFILES[@]})" tool hadolint "$HADOLINT_IMAGE" "${DOCKERFILES[@]}"
[ ${#NON_MD[@]} -eq 0 ] || check "English only outside *.md (${#NON_MD[@]})" english_only "${NON_MD[@]}"
check "secrets (gitleaks)" secrets
if [ "$mode" != --static ]; then
  # Build the test image once, before the test checks start side by side (they report a failure themselves).
  [ ${#BATS_FILES[@]} -eq 0 ] || ! docker_ok || test_image 2>/dev/null || true
  [ ${#BATS_SERVER[@]} -eq 0 ] || check "server tests (bats, ${#BATS_SERVER[@]} files)" server_tests
  [ ${#BATS_CLIENT[@]} -eq 0 ] || check "client tests (bats, ${#BATS_CLIENT[@]} files)" client_tests
fi
report

if [ -n "$failed" ]; then
  printf '\033[1;31mFailed checks:\033[0m%s\n' "$failed" >&2
  echo "Fix the issues above (to skip once: git commit --no-verify)" >&2
  exit 1
fi
printf '\033[1;32mAll checks passed\033[0m\n'
