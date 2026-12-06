#!/usr/bin/env bats
# shellcheck disable=SC2154 # stderr is set by bats' run --separate-stderr
# server/render-reviewed.py (the one Python program kept, CLAUDE.md «Bash rules») with fake docker, git and fnkc-ctl on
# PATH. A small Python driver loads the script as a module and stands in for root: os.geteuid answers 0, the approval
# and settings live under this test's directory, and (unless a test asks for the real check) the root-ownership check
# of those files is skipped. Every docker and git call goes to the fakes.

bats_require_minimum_version 1.5.0

IMAGE="ghcr.io/fnkc-stats/r-env@sha256:$(printf 'a%.0s' {1..64})"
ID="sha256:$(printf 'b%.0s' {1..64})"
COMMIT="$(printf 'c%.0s' {1..40})"

setup() {
  load '../helpers/common'
  command -v python3 >/dev/null || fail "python3 is required for render-reviewed.py"
  setup_fakes git fnkc-ctl
  ETC="$BATS_TEST_TMPDIR/etc"
  REPO="$BATS_TEST_TMPDIR/mirror.git"
  DATA="$BATS_TEST_TMPDIR/snapshot"
  REPORTS="$BATS_TEST_TMPDIR/reports"
  mkdir -p -- "$ETC/approvals" "$REPO" "$DATA"
  jq -n --arg r "${IMAGE%@*}" '{allowedImages: [$r]}' >"$ETC/agent.json"
  approval
  # git: the approved commit's container.json (show) and its tree (archive)
  local d
  d="$(fake_dir git -C)"
  printf '#!/bin/bash\ncase "$3" in show) printf %%s "$MANIFEST" ;; archive) printf tree-bytes ;; *) exit 9 ;; esac\n' >"$d/run"
  chmod +x -- "$d/run"
  MANIFEST="$(jq -cn --arg i "$IMAGE" '{image: $i}')"
  fake_reply -- docker volume create
  fake_reply -- docker volume rm
  fake_reply -- docker run
  touch -- "$(fake_dir docker run)/capture-stdin"
  fake_reply -- docker create
  fake_reply -- docker start
  fake_reply -- docker rm
  fake_reply -o 0 -- docker inspect
  # docker cp <container>:/work/output <dir>: the render's artifacts, with an unsafe entry when KIND says so
  d="$(fake_dir docker cp)"
  cat >"$d/run" <<'EOF'
#!/bin/bash
set -e
out="${*: -1}"
mkdir -p -- "$out/nested"
printf '<html>' >"$out/nested/report.html"
case "${KIND-}" in
  symlink) ln -s /etc/passwd "$out/nested/link" ;;
  hardlink) ln -- "$out/nested/report.html" "$out/nested/link" ;;
  fifo) mkfifo -- "$out/nested/fifo" ;;
esac
EOF
  chmod +x -- "$d/run"
  export ETC REPO DATA REPORTS MANIFEST
}

# approval [jq assignments]: write approvals/job.json, the default approval changed by the jq filter
approval() {
  jq -n --arg r "$REPO" --arg c "$COMMIT" --arg i "$IMAGE" --arg d "$DATA" \
    "{repository: \$r, commit: \$c, image: \$i, data: \$d, dataVersion: \"v1\", document: \"report.qmd\"} | ${1:-.}" \
    >"$ETC/approvals/job.json"
}

# rr <mode> [args...]: run the driver. Modes: main <argv...> (as root, ownership check skipped), strict <argv...>
# (as root, real ownership check), user <argv...> (not root), resolve <image> (not root, FNKC_CTL), resolve-root
# <image> (as root; prints the resolver argv and environment instead of running it).
rr() {
  python3 -I -B - "$REPO_ROOT/server/render-reviewed.py" "$ETC" "$REPORTS" "$ID" "$@" <<'PY'
import importlib.util, json, os, subprocess, sys
from pathlib import Path
script, etc, reports, image_id, mode, *args = sys.argv[1:]
spec = importlib.util.spec_from_file_location('rr', script)
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
m.AGENT_CONFIG = Path(etc) / 'agent.json'
m.REPORTS = Path(reports)
if mode == 'resolve':
    os.geteuid = lambda: 1000
    try:
        print('OK ' + m.local_image(args[0]))
    except ValueError as e:
        print('REFUSED ' + str(e))
elif mode == 'resolve-root':
    os.geteuid = lambda: 0
    def run(argv, **kw):
        print(json.dumps({'argv': argv, 'env': kw.get('env')}))
        return subprocess.CompletedProcess(argv, 0, image_id + '\n', '')
    m.subprocess.run = run
    print('OK ' + m.local_image(args[0]))
else:
    if mode != 'user':
        os.geteuid = lambda: 0
    if mode == 'main':
        m.check_root_owned = lambda path: None
    m.local_image = lambda image: image_id
    sys.argv = ['render-reviewed.py', *args]
    m.cli()
PY
}

# the_run: the run's id (its report directory's name)
the_run() { find "$REPORTS" -mindepth 1 -maxdepth 1 -printf '%f\n'; }

@test "a reviewed commit renders in a confined container, by the resolved image ID, into a private report" {
  run --separate-stderr rr main job
  assert_status 0
  [[ "$output" == "Private report ready: $REPORTS/fnkcsh.report."*". Review before publication; no notification was sent." ]]
  run_id="$(the_run)"
  [[ "$run_id" =~ ^fnkcsh\.report\.[0-9a-f]{32}$ ]]
  out="$REPORTS/$run_id"
  [[ "$(stat -c %a -- "$out")" == 700 && -f "$out/artifacts/nested/report.html" && -f "$out/job.log" ]]
  [[ "$(jq -r .approvalSha256 "$out/provenance.json")" == "$(sha256sum "$ETC/approvals/job.json" | cut -c1-64)" ]]
  [[ "$(jq -r .commit "$out/provenance.json")" == "$COMMIT" ]]
  assert_called git -C "$REPO" show "$COMMIT:container.json"
  assert_called git -C "$REPO" archive "$COMMIT"
  assert_called docker volume create "$run_id.work"
  assert_called docker run --rm -i --network none --memory 512m --cpus 1 --pids-limit 64 --read-only --log-driver none \
    --cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER --security-opt no-new-privileges \
    --pull never -v "$run_id.work:/work" --entrypoint sh "$ID" -c 'tar -xf - -C /work && chown -R 1000:1000 /work'
  [[ "$(cat "$FAKE_DIR"/stdin.*)" == tree-bytes ]]
  assert_called docker create --name "$run_id" --pull never --user 1000:1000 --network none --read-only --cap-drop ALL \
    --security-opt no-new-privileges --memory 4g --memory-swap 4g --cpus 2 --pids-limit 256 --log-driver none \
    --tmpfs /tmp:rw,nosuid,size=512m -e HOME=/tmp -e TZ=UTC -e OMP_NUM_THREADS=2 -e OPENBLAS_NUM_THREADS=1 \
    -v "$run_id.work:/work" --mount "type=bind,source=$DATA,target=/data,readonly" -w /work --entrypoint quarto "$ID" \
    render report.qmd --output-dir /work/output
  assert_called docker start -a "$run_id"
  assert_called docker rm -f "$run_id"
  assert_called docker volume rm "$run_id.work"
}

@test "a link or special file among the artifacts aborts before the report is ready, and the run is cleaned up" {
  local kind
  for kind in symlink hardlink fifo; do
    rm -rf -- "$REPORTS"
    : >"$FAKE_DIR/calls.log"
    KIND="$kind" run --separate-stderr rr main job
    assert_status 1
    [[ "$stderr" == "Render aborted: unsafe render artifact"* && -z "$output" ]]
    run_id="$(the_run)"
    [[ ! -e "$REPORTS/$run_id/artifacts" && ! -e "$REPORTS/$run_id/provenance.json" ]]
    assert_called docker rm -f "$run_id"
    assert_called docker volume rm "$run_id.work"
  done
}

@test "a failed render or a failed step leaves no report and removes the container and volume" {
  fake_reply -o 1 -- docker inspect
  run --separate-stderr rr main job
  assert_status 1
  [[ "$stderr" == 'Render aborted: render failed; inspect the private job log' ]]
  run_id="$(the_run)"
  assert_called docker rm -f "$run_id"
  assert_called docker volume rm "$run_id.work"
  rm -rf -- "$REPORTS"
  : >"$FAKE_DIR/calls.log"
  fake_reply -s 125 -- docker create
  run --separate-stderr rr main job
  assert_status 1
  [[ "$stderr" == 'Render aborted: Command '*'returned non-zero exit status 125.' ]]
  refute grep -q 'docker rm' "$FAKE_DIR/calls.log"
  assert_called docker volume rm "$(the_run).work"
}

@test "approvals that are not exact, allowed and consistent are refused before any container" {
  local filter why
  while IFS='|' read -r filter why; do
    approval "$filter"
    run --separate-stderr rr main job
    assert_status 1
    [[ "$stderr" == "Render aborted: $why"* ]] || {
      printf 'filter %s: %s\n' "$filter" "$stderr" >&2
      return 1
    }
  done <<'EOF'
.commit = "main"|approval requires an exact commit
.commit = "CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC"|approval requires an exact commit
.image = "ghcr.io/fnkc-stats/r-env:latest"|approval requires an immutable image digest
.image = "ghcr.io/evil/r-env@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"|image repository is not approved
.document = "../report.qmd"|document must be a relative .qmd path
.document = "a/../../report.qmd"|document must be a relative .qmd path
.document = "/etc/report.qmd"|document must be a relative .qmd path
.document = "report.R"|document must be a relative .qmd path
.dataVersion = ""|repository and immutable data snapshot are required
.data = "/nonexistent"|repository and immutable data snapshot are required
del(.commit)|'commit'
[.]|list indices must be integers
EOF
  MANIFEST='{"image":"ghcr.io/fnkc-stats/r-env@sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"}'
  approval
  run --separate-stderr rr main job
  assert_status 1
  [[ "$stderr" == 'Render aborted: approved image differs from the approved code manifest' ]]
  refute_called docker
  [[ ! -e "$REPORTS" ]]
}

@test "only root, with one plain approval id, and only root-owned approvals" {
  local id
  for id in ../job job.json 'a b' ''; do
    run --separate-stderr rr main "$id"
    assert_status 1
    [[ "$stderr" == 'Render aborted: usage (root only): render-reviewed.py <approval-id>' ]]
  done
  run --separate-stderr rr main job extra
  assert_status 1
  run --separate-stderr rr user job
  assert_status 1
  [[ "$stderr" == 'Render aborted: usage (root only)'* ]]
  run --separate-stderr rr strict job
  assert_status 1
  [[ "$stderr" == "Render aborted: $ETC/approvals must be root-owned and not group/world-writable" ]]
  run --separate-stderr rr main nosuch
  assert_status 1
  [[ "$stderr" == 'Render aborted: '*'No such file or directory'* ]]
  refute_called docker
  refute_called git
}

@test "the image is the ID fnkc-ctl resolved; a refusal or anything but an ID stops the render" {
  fake_reply -o "$ID" -- fnkc-ctl admin resolve-image
  FNKC_CTL="$FAKE_BIN/fnkc-ctl" run rr resolve "$IMAGE"
  [[ "$output" == "OK $ID" ]]
  assert_called fnkc-ctl admin resolve-image -- "$IMAGE"
  rm -r -- "$(fake_dir fnkc-ctl admin resolve-image)"
  fake_reply -s 1 -e 'fnkc-ctl-sh: the tag now names another image; refusing it' -- fnkc-ctl admin resolve-image
  FNKC_CTL="$FAKE_BIN/fnkc-ctl" run rr resolve "$IMAGE"
  [[ "$output" == 'REFUSED approved image cannot be used: the tag now names another image; refusing it' ]]
  rm -r -- "$(fake_dir fnkc-ctl admin resolve-image)"
  fake_reply -o "fnkcsh.local/${IMAGE%@*}:sha256-$(printf 'a%.0s' {1..64})" -- fnkc-ctl admin resolve-image
  FNKC_CTL="$FAKE_BIN/fnkc-ctl" run rr resolve "$IMAGE"
  [[ "$output" == 'REFUSED unexpected image ID for '* ]]
  refute_called docker
}

@test "as root the resolver is this release's fnkc-ctl with the host settings and a fixed PATH; FNKC_CTL is ignored" {
  FNKC_CTL="$FAKE_BIN/fnkc-ctl" run --separate-stderr rr resolve-root "$IMAGE"
  assert_status 0
  [[ "${lines[1]}" == "OK $ID" ]]
  [[ "$(jq -c .argv <<<"${lines[0]}")" == "$(jq -cn --arg c "$REPO_ROOT/server/fnkc-ctl" --arg a "$ETC/agent.json" \
    --arg i "$IMAGE" '[$c, "admin", "resolve-image", "--agent-config", $a, "--", $i]')" ]]
  [[ "$(jq -c .env <<<"${lines[0]}")" == '{"PATH":"/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"}' ]]
}
