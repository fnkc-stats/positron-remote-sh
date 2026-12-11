# Spec: the contract of positron-remote-sh

The contract every rewrite task builds against. Source of behaviour: positron-remote @ 9ff6fca (`src/` below means
its `ctl/src/`, `ctl/` its `ctl/`) and the frozen docs in [reference/](../reference/). Decisions in
[plan.md](plan.md#decisions-user-2026-11-24) are final; this file only fills in what they leave open.

Rules for this file:

- Messages are not repeated here: port the wording from the cited source line. What clients act on is the `code`,
  never the text ([errors](#error-codes)).
- Each task marks only its own rows: change `Status` from `todo` to `done (#PR)`, or to `changed (#PR): why`.
- A row marked **open** is a question for the user; its task must not guess the answer
  ([open questions](#open-questions)).

## Open questions

None in this list; a few rows below are still marked **open** in their own tables.

Answered:

- **Q-S1** (host paths and account; user, 2026-11-24, option a): own names, distinct from positron-remote's
  (`fnkc`, `/opt/fnkc-ctl`, `/etc/fnkc-ctl`, tag and marker `fnkc-ctl`) so both run on one pilot host (Decision 4):
  account `fnkcsh`, install prefix `/opt/fnkc-ctl-sh`, configuration `/etc/fnkc-ctl-sh`, journal tag `fnkc-ctl-sh`,
  `authorized_keys` marker `fnkc-ctl-sh:<user>`. The program is still `fnkc-ctl` (Decision 6), inside that prefix.
  See [plan.md](plan.md#decisions-user-2026-11-24), decision 8.

## Wire contract

Source: `src/cli.ts` (`serve`), `src/serve.ts`, `src/protocol.ts`, `src/errors.ts`, `src/validate.ts`,
`src/repository.ts`, `src/image-store.ts`. The extension's `SshTransport` is the client, unchanged except for its
identity (R24), so every shape below is exact.

### Entry

`authorized_keys` (written by `admin add-user`, R18), one line per user:

```
command="/opt/fnkc-ctl-sh/fnkc-ctl serve --user <user>",restrict <key type> <key data> fnkc-ctl-sh:<user>
```

`fnkc-ctl serve --user <user> [--agent-config <file>] [--path <dirs>]` (`--path` replaces the fixed `PATH`, for
tests; like `--agent-config` it is in the authorized_keys command line, so a client cannot set it):

1. Clears the environment (keeps nothing it did not set itself: `PATH`, `LANG`, `IFS`, `BASH_ENV`, `ENV` are reset
   before any other code runs; it reads only `SSH_ORIGINAL_COMMAND` and `SSH_CONNECTION`). *Changed:* new hardening.
   `$FNKC_CTL_AGENT_CONFIG` is *dropped*; `--agent-config` stays for admins and tests.
2. Reads the config (`agent.json`, `config.sh`: a `--agent-config` file must exist, else the default path if it
   exists, else all defaults); `keysDir` unset → stderr `server mode requires keysDir`, exit 1. Each request loads
   the same file again through `request.sh`, so it sees every `CFG_*` setting.
3. Parses `SSH_ORIGINAL_COMMAND` as `parseCommand`: split on whitespace, drop a leading `fnkc-ctl`, the next word
   must be `agent`, the rest are the request words. Otherwise stderr `Error: unsupported command: …`, exit 1, no
   JSON reply (as positron-remote: the failure happens before a request exists).
4. Rechecks the user's key on every request (`<keysDir>/<user>.pub` exists and is a valid key, `authorized()` in
   `src/agent.ts`): a revoked user's open SSH transport gets nothing more. `server/lib/keys.sh` also handles the
   key reads at start and under the host lock just before admission (R75).
5. Runs the request, writes one [reply](#reply-envelope) line to stdout, one [journal line](#journal), exits 0 (ok)
   or 1 (error). Progress messages go to stderr.

Errors outside a request (bad `serve` arguments, unreadable config) print `Error: <message>` on stderr, exit 1.

### Requests

Words after `agent`; arguments are validated by the regexes in [arguments](#argument-rules) before any Docker call.
A word count other than the one listed → error `too many arguments` or `<request>: …` (wording from
`src/serve.ts`), without a code. An unknown first word → code `unknown-command`. The error lists requests installed on
the gateway. An enrolled user can run `agent --help` to get the same list in the successful reply's `result.usage`
field. Help ignores stdin.

| Request | argv | stdin | Result (`result` field) | Codes | Source | Task |
| --- | --- | --- | --- | --- | --- | --- |
| `ping` | none | ignored | [`PingResult`](#protocol-and-capabilities) | — | `agent.ts` `ping` | R3 |
| `list` | none | ignored | `ContainerInfo[]` | — | `agent.ts` `list`, `idleState` | R8 |
| `images` | none | ignored | `HostImage[]` | — | `agent.ts` `images` | R14 |
| `start` | none | JSON [`StartRequest`](#startrequest), ≤ 2 MiB, read within 10 s | `StartResult` | image-missing, checkout-pins, quota, capacity, busy, provenance-refused, replacement-not-ready | `agent.ts` `startLocked` | R11, R12 |
| `stop` | `<project>` | ignored | `StopResult` | busy | `agent.ts` `stop` | R13 |
| `stop` | `<project> <repository>` (qualified-stop-v1) | ignored | `StopResult`, `outcome: other-repository` when the container belongs to another repository | busy | `agent.ts` `stop` | R13 |
| `busy` | `<project>` | ignored | `BusyProcess[]` (`[]` if not running) | — | `agent.ts` `busy`, `parseBusy` | R13 |
| `keep` | `<project>` | ignored | `{ "until": "<ISO time>" }` (now + 3 days); not running → error | busy | `agent.ts` `keep` | R13 |
| `checkout` | `<project>` | ignored | `CheckoutState` | — | `agent.ts` `checkout` | R51 |
| `remove-check` | `<project>` | ignored | `RemovalCheck` | busy | `agent.ts` `removalCheck`, `removal-inspection.ts` | R17 |
| `remove` | `<project> <fingerprint>` | ignored | `{ "removed": ["<name>", …] }` | busy | `agent.ts` `remove` | R17 |
| `install-image` | `<image>` | [upload stream](#install-image-stream) | `{ "installed": true }` | image-rejected, busy | `agent.ts` `installImage`, `image-store.ts` | R15 |
| `connect` | `<project>` | raw SSH stream | none: [raw stream](#connect) | — | `cli.ts` `serve`, `agent.ts` `connectProject` | R7 |

Result types are the TypeScript interfaces in `src/protocol.ts`, field for field (names, optionality, types);
optional fields are left out, never `null`. R3's tests check the envelope; each request's task checks its result
against the interface.

### Argument rules

Anchored regexes, from `src/validate.ts` and `src/repository.ts`. In bash: `[[ $v =~ $re ]]` with the regex in a
variable, after checking the value has no newline or NUL. The project, user and commit patterns and their length caps
are written once, in `server/lib/names.sh`; `server/lib/grammar.sh` takes them from there (R43), and so do the jq
programs of `images.sh` and `capacity.sh` (`jq --arg`). The messages for a refused user or project name are written
once there too (`FNKC_USER_INVALID`, `FNKC_PROJECT_INVALID`); `client/fnkc`'s `PROJECT_RE` is the same pattern,
anchored, and a test keeps them equal (R97).

| Value | Regex | Extra rule |
| --- | --- | --- |
| project | `^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$` | — |
| user (`--user`, admin) | `^[a-z][a-z0-9]{0,31}$` | letters and digits only, so `<prefix>-<user>-` never overlaps another user |
| fingerprint | `^[0-9a-f]{64}$` | — |
| image | `^[a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64}$` | its repository (before `@`, minus a `:tag`) must be in `allowedImages` |
| repository | `^(ssh://([A-Za-z0-9._-]+@)?[A-Za-z0-9.-]+(:[0-9]+)?/\|https://[A-Za-z0-9.-]+(:[0-9]+)?/\|[A-Za-z0-9._-]+@[A-Za-z0-9.-]+:)[A-Za-z0-9_./-]+$` | no `..` path segment; trailing `/` removed |
| Positron version | `^[0-9]{4}\.[0-9]{2}\.[0-9]+-[0-9]+$` | — |
| commit (revision, Positron commit) | `^[0-9a-f]{40}$` | — |
| SSH public key | `^(ssh-ed25519\|ssh-rsa\|ecdsa-sha2-nistp(256\|384\|521)\|sk-ssh-ed25519@openssh\.com\|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+/]+={0,3}( [^\r\n]*)?$` | trimmed first |

(`\|` above is a table escape for `|`.)

### StartRequest

One JSON object on stdin (`src/protocol.ts` `StartRequest`), checked with `jq` (types first, then the regexes):
`project`, `repository`, `revision` (commit), `image` (pinned image), `positron.version`, `positron.commit` required;
`sshPublicKey` ignored on a server; `positronImage.image` (pinned image), `provenanceBundle`, `provenanceSubject`
(base64), `client` (journal only), `discardReplacement` (boolean) optional; unknown fields ignored (newer clients).
The project must equal the repository's name (`repositoryName`: last path part without `.git`).

The gateway limits the entire stdin JSON to 2 MiB, including the provenance bundle, the base64-encoded
manifest, and the rest of the request. The bundle and JSON overhead leave less than 2 MiB for
`provenanceSubject`. The verifier's separate limit allows roughly 5.33 MiB of base64, enough to encode a
4 MiB manifest.

### Reply envelope

One line of JSON on stdout, written with `jq -n --arg`/`--argjson` (`src/serve.ts` `answer`):

```
{"ok":true,"result":<result>}
{"ok":false,"error":"<message>","code":"<code>","imageMissing":{"image":"<image>","arch":"x64|arm64"},"checkoutPins":"<image>"}
```

`code`, `imageMissing` and `checkoutPins` appear only where they apply: `imageMissing` with code `image-missing`,
`checkoutPins` with code `checkout-pins`. Exit status 0 for ok, 1 for an error.

Docker's own error text never reaches the client (changed, R42): it can name other users' objects (a mixed
`inspect` failure while listing). In a request, a failed docker call reads `docker failed with exit code <n> (details
in the server journal)` in the reply, in `die` text on stderr and in warnings; a timeout still reads `operation timed
out`. Docker's stderr goes to the request's journal line, as a `docker: …` entry of `warnings`. Admin commands
(trusted operators) keep docker's text (`_docker_why` in `server/lib/docker.sh`).

A `docker exec` in the user's own, ownership-checked container (`busy`, the readiness checks of `start`) splits its
stderr (R99, `docker_exec_why`): the command's own message is the user's own text and stays in the reply (the last
line for `busy`, the readiness log for `start`), as in positron-remote; Docker's is handled as above. Docker's is
exit status 124-127 (timeout; exec could not run the command) or any stderr line that starts like a Docker CLI or
daemon error (`Error:`, `Error response from daemon:`, `OCI runtime `, `Cannot connect to the Docker daemon`,
`error during connect`, `permission denied while trying to connect to the Docker daemon`); a command message that
looks like one is hidden too. Readiness journals Docker's text once, for the last check.

Refusals carry their message (changed, R105): what the libraries refuse for the user (an object under the project's
name that is not the user's, a restored-archive volume, an image the host does not allow or whose digest Docker's
image does not carry, a failed docker call such as `docker create: docker failed with exit code 1 (details in the
server journal)`) is the reply's `error`, through one seam, `refuse` in `server/lib/core.sh` (`server/lib/request.sh`
in a request). Only a broken invariant answers `internal error: <request> failed (status <n>)`. The client offers
"Copy for the Administrator" for an `internal error` and for a reply that points to the server journal: the host,
the request, the UTC time and a `journalctl -t fnkc-ctl-sh --since … --until …` line around the request.

### Error codes

From `src/errors.ts`; the complete list (a new one is its own task).

| Code | When | Task |
| --- | --- | --- |
| `image-missing` | start: the pinned image is not on the host (or its upload tag cannot be trusted); reply carries `imageMissing` | R11, R14 |
| `checkout-pins` | start: the existing checkout pins another image; reply carries `checkoutPins` | R11 |
| `quota` | start: the user's own limits (`maxProjectsPerUser`, `maxMemoryPerUser`) | R10 |
| `capacity` | start: the host's limits (`reserveMemory`, `maxProjectsPerUser: 0`; Docker's address pools used up, R108) | R10 |
| `busy` | a lock was not free in time | R6 |
| `incompatible` | client and host cannot work together (client side only; the server never sends it) | R23 |
| `unknown-command` | first request word unknown, or its request file missing | R3 |
| `image-rejected` | install-image: content does not match digest, size, architecture or bounds | R15 |
| `provenance-refused` | start: the image's attestation did not verify | R16 |
| `replacement-not-ready` | start: a replacement container runs but fails readiness (discard-replacement-v1) | R12 |

### Protocol and capabilities

`ping` answers `PingResult`: `version` (this release), `protocol: 1`, `minProtocol: 1`, `capabilities`, `user`,
`requiresProvenance`, and `trustRootRefreshed` (mtime of `trustedRootFile`, ISO) when provenance is required.

| Capability | Required by the extension | Behaviour | Task |
| --- | --- | --- | --- |
| `content-removal-v1` | yes | remove-check / remove with fingerprint | R17 |
| `explicit-snapshot-v1` | yes | container scripts: renv snapshot only when asked (`snapshot.R`); advertised by `start` (R11) | R9, R11 |
| `project-locks-v1` | yes | per-project locks, `busy` code; advertised by `start` (R11) | R6, R11 |
| `resumable-init-v1` | yes | start resumes an interrupted clone/init: a ready initialization counts as the checkout; advertised by `start` (R51) | R11, R51 |
| `image-provenance-v1` | yes | provenance on start, `requiresProvenance` in ping; advertised by `start` (R79) | R16, R79 |
| `long-running-v1` | yes | `busy`, `keep`, idle notice fields in `list` | R13 |
| `checkout-query-v1` | no | `checkout` | R51 |
| `qualified-stop-v1` | no | `stop <project> <repository>` | R13 |
| `discard-replacement-v1` | no | `StartRequest.discardReplacement` | R12 |

The meanings of the first five are inferred from the behaviour (positron-remote names them only in
`src/protocol.ts`). `ping` advertises a capability only once its task has merged; the extension refuses a host
missing a required one, which is expected until all are in.

The terminal client uses the base `list` request directly, without a `ping`. Its `doctor` and plain `stop`
check the `ping` protocol range; only repository-qualified `stop` also requires `qualified-stop-v1`
(R170). Both clients test against the same current and older `ping` replies in
`test/fixtures/ping-compatibility.json`; the older reply represents the gateway at `8a8fa24` (after `list` landed).

### install-image stream

Raw stdin (`src/image-store.ts` header): parts, each `<size in bytes>\n` then that many bytes, in order: the
manifest or index the pinned digest names; for an index, the manifest for the host's architecture; the config; each
distinct layer in manifest order. Each part is checked against its digest and size before the next is read. Bounds
(reference/lifecycle.md «Upload and storage bounds»): manifest ≤ 4 MiB, compressed image ≤ 32 GiB,
`maxUnpackedImage`, `maxImageStorage`, `imageReserve`. An image already present answers
`{"installed":true}` without reading the stream. The client's stream (`uploadStream` in
`extension/src/client/image-download.ts`) is pinned by `test/fixtures/upload/`: `extension/test/upload-stream.test.ts`
checks that it writes `upload.stream` byte for byte, `test/server/install-image.bats` that the host installs it (R114).

| Phase | Server | Extension allowance within one 7 h SSH deadline (R161) |
| --- | --- | --- |
| Queue | One upload at a time (lock `image-upload`), with a progress message on stderr while waiting | 1 h, matching the server's lock timeout |
| Receive | 60 s idle waiting for data or EOF, with a separate overall read deadline | 4 h, matching the server's overall read deadline |
| Finalize | Verify architecture and unpacked size, wait up to 35 min for the `image-store` lock, run `docker load` with a 30 min timeout, and check and record the loaded image | 2 h of allowance for these steps and SSH overhead after the queue and receive budgets |

The extension uses the full deadline on every host and can cancel the SSH request in any phase.

### connect

`agent connect <project>`: no JSON reply. Refused (stderr message, exit 1) unless the user's own container of that
project runs and, with `requireProvenance`, carries the current verified-image mark (`fnkcsh.provenance` equal to
`<FNKC_IMAGE_DIGEST>|<provenanceRepository>|<provenanceWorkflow>`). Then stdin/stdout carry the container's sshd.
The user's key is rechecked every 5 s; when it is gone or changed, the stream ends.

*Changed* (plan «What changes», confirmed by R7): `docker exec -i --user root -- <container ID> /usr/sbin/sshd -i`
(sshd in inetd mode inside the container) instead of piping to the published port. The ID is the one of the inspect
that passed the ownership, running and provenance checks, so a container replaced in between is never entered. The
exec'd sshd keeps the container's capabilities, `no-new-privileges` and cgroup limits, uses the container's own host
keys, and its sessions are analyst's `sshd`/`sshd-session` processes, which the idle watch counts. Containers run no
listening sshd (R48: the entrypoint marks the end of its setup with `/run/fnkc-ready`, which readiness checks) and therefore publish no port. `StartResult.sshPort` is `22` and `ContainerInfo.sshPort` is `22` for running containers
and omitted for stopped containers. The extension writes `22` into its SSH entry, and the ProxyCommand carries
the stream. Exit: docker's own failures (status 125, 126, 127) →
`cannot reach the project's sshd (docker exec status N)`; any other status is sshd's at the end of the connection
and counts as ok (connectProject resolves on close). A revoked or changed key → `the SSH key of user '<user>' was
removed or changed; connection closed`. Server: `server/requests/connect.sh`.

### Journal

One line per request and per admin command through `logger -t fnkc-ctl-sh -p user.info` (failures `user.warning`):
`key=value` pairs (`src/journal.ts` `formatLine`: values with spaces, quotes, `=` or non-printable characters are
JSON-quoted, at most 1000 characters). Fields: `user`, `from` (first word of `SSH_CONNECTION`), `command`,
`project` or `image`, for `start` also `revision`, `image`, `positron`, `client`, `running`, `created`,
`updatePending`; then `ms`, `result` (`ok`/`error`), `code`, `error`, `warnings`, `ctl` (version). Warnings are joined
by ` | ` and include `docker: <stderr>` for failed Docker calls (see «Reply envelope») and image resolution warnings
from `start` (R76).
Admin lines: `command=admin-<sub>`, `by` (`$SUDO_USER`), and the fields `src/cli.ts` sets per command. A host
without `logger` loses the line, never the request. Task: R3 (requests), R18 (admin).

## Names

Decision 4: distinct from positron-remote's `fnkc` names so both run on one host. Prefix: **`fnkcsh`**. Every
positron-remote name starts `fnkc-` or `fnkc.`; `fnkcsh-` and `fnkcsh.` never equal one of them (the fifth character
differs), and positron-remote's exact label keys (`fnkc.user`, …) never match ours. Source: `src/layout.ts`.

| Object | Name | Source | Task |
| --- | --- | --- | --- |
| project container | `fnkcsh-<user>-<project>` | `projectNames` | R5 |
| project volumes | `fnkcsh-<user>-<project>-project`, `-data`, `-library` | `projectNames` | R5 |
| extensions volume | `fnkcsh-ext-<user>-<project>-<arch>-<commit[0:12]>` (`arch`: `x64`/`arm64`) | `extensionsVolume` | R5 |
| network | `fnkcsh-<user>-<project>-net` | `agent.ts` | R5 |
| recovery container | `fnkcsh.recovery.<user>.<project>` | `recoveryName` | R5 |
| stale container | `fnkcsh.stale.<user>.<project>`: the predecessor of a ready replacement that `docker rm` could not remove. New here (positron-remote leaves it under the recovery name, so a later start takes the stopped replacement for an unstarted one and brings the old container back). Never started or renamed back: the next start removes it (a failure only warns), delete removes it first (no refusal; its ID is in the fingerprint), offboarding counts it as a project; `list`, `stop` and `admin status` match the project container's exact name, so it never shows as a project | — | R81 |
| helper container | `fnkcsh.<read\|ext>.<user>.<project>.<12 hex>`; matched only by the anchored pattern of `helperPattern` | `helperName` | R5 |
| labels on containers, volumes, network | `fnkcsh.managed=1`, `fnkcsh.user`, `fnkcsh.project`, `fnkcsh.repository`, `fnkcsh.revision`, `fnkcsh.setup`, `fnkcsh.provenance` | `LABEL` | R5 |
| restored-archive volume label | `fnkcsh.restore` (never read, mounted or deleted as a project's) | `LABEL.restore` | R5, R22 |
| helper labels | `fnkcsh.helper=<kind>`, `fnkcsh.helper.user`, `fnkcsh.helper.project` | `HELPER_LABEL` | R5 |
| locks (files `<name>.kernel` in `lockDir`, mode 600, never deleted; `server/lib/lock.sh`) | `host`, `project-<user>-<project>`, `image-upload`, `image-store`; `restore-<name>` (`volume-backup.sh restore`) | `agent.ts`, `cli.ts`, `lock.ts` | R6, R22 |
| upload tag | `fnkcsh.local/<registry>/<path>:sha256-<hex>`, e.g. `fnkcsh.local/ghcr.io/fnkc-stats/r-env:sha256-<hex>`; a Docker Hub repository gets `docker.io/`, a registry port's `:` becomes `_` (`localhost_5000`). Changed (R147, plan decision 9): no longer positron-remote's shared `<repository>:sha256-<hex>`, because on the containerd store each tool's load writes its own manifest and image ID, so a shared tag looks moved and one tool would untag and reload the other's image. `.local` is the mDNS name space, never a public registry; nothing is pushed or pulled under it; layers stay shared. The shared tag is no pin here: never trusted, listed, untagged or reloaded | `oci.ts` `uploadedTag` | R14, R15, R147 |
| loaded-image record | `<imageStagingDir>/loaded/<digest hex>` holding `sha256:<64 hex>` | `image-store.ts` `loadedRecord` | R14, R15 |

Ownership (R5, done: `is_owned` in `server/lib/names.sh`, `own_object`/`find_owned` in `server/lib/docker.sh`): an object is the user's project object only when `fnkcsh.managed=1`, `fnkcsh.user=<user>`,
`fnkcsh.project=<project>` **and** its name is the one computed above (`isProjectContainer`, `own`). Anything else
under the name → refused (`refusing container not owned by this user/project`).

Kept unchanged, because they live inside a container or an image: container user `analyst`, `/home/analyst`,
`~/.positron-server`, `~/.fnkc-library`, `/run/fnkc-{keep,idle}`, `/run/fnkc-sshd.pid` (read only for containers still running an older entrypoint; new ones write `/run/fnkc-ready` instead, R48), `FNKC_*` environment variables, image labels
`positron.*` and `r-env.*` (set by positron-remote's image builds).

## agent.json

`/etc/fnkc-ctl-sh/agent.json`, a JSON object; read with `jq` (R4). Unknown keys are ignored by the gateway and warned about by
`admin check-config` with a suggestion (edit distance, `unknownConfigKeys`). Source: `src/agent-config.ts`.

| Key | Default | Validation | Status |
| --- | --- | --- | --- |
| `allowedImages` | `["ghcr.io/fnkc-stats/r-env"]` | non-empty list of exact repositories, each `^[a-z0-9][a-z0-9._/:-]*[a-z0-9]$` | kept |
| `keysDir` | none (required by `serve`) | absolute path | changed (R4, R118, R54, R146): `admin check-config` requires it; existing directories along the path must be root-owned, without group/other write or symlinks. No `..` components. Recommended: `/etc/fnkc-ctl-sh/keys` |
| `limits.memory` | `4g` | `^[0-9]+[bkmgBKMG]?$`, > 0, at most 15 characters and 1048576g | changed (R118): at least 6m (Docker minimum), upper cap; the other sizes have the same cap | |
| `limits.cpus` | `2` | number or string `^[0-9]+(\.[0-9]+)?$`, > 0 | kept |
| `limits.pids` | `512` | positive integer | kept |
| `idleMinutes` | `0` (idle stop disabled) | integer 0 to 525600 | changed (R118): cap. R129 sets `120` in the pilot install template |
| `skipExtensions` | `["ms-toolsai.","ms-python.debugpy","meta.pyrefly","charliermarsh.ruff","github.vscode-pull-request-github"]` | list of `^[A-Za-z0-9._-]+$` | kept |
| `idleCheckSeconds` | unset (60) | integer 0 to 86400; 0 = unset; tests only | changed (R143): cap |
| `pullImages` | `false` | boolean | kept |
| `imageStagingDir` | `~/.cache/fnkc-ctl/images` of the account | absolute path | changed: no per-`docker` namespace; absolute path |
| `docker` | — | — | dropped: a command prefix for local Docker (WSL); the server runs `docker` |
| `lockDir` | `~/.cache/fnkc-ctl/locks` | absolute path | changed: no namespace; absolute path |
| `maxProjectsPerUser` | `2` | integer 0 to 10000; 0 admits no starts | changed (R143): cap |
| `imageReserve` | `2g` | memory size | kept |
| `maxUnpackedImage` | `64g` | memory size | kept |
| `maxImageStorage` | `128g` | memory size | kept |
| `maxMemoryPerUser` | `16g` | memory size | kept |
| `reserveMemory` | `2g` | memory size | kept |
| `extraHosts` | `{}` | object: name `^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$` → IP `^[0-9A-Fa-f.:]+$` | kept |
| `cranMirror` | `https://mirror.truenetwork.ru/CRAN/` | `^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~-]+)*/$` | kept |
| `requireProvenance` | `true` when `keysDir` is set | boolean | kept |
| `provenanceRepository` | `fnkc-stats/positron-remote` | text | kept (images are built there) |
| `provenanceWorkflow` | `.github/workflows/positron.yml` | text | kept |
| `trustedRootFile` | `/etc/fnkc-ctl-sh/trusted-root.jsonl` | absolute path; `check-config` accepts only the default (R92) | changed: own directory (Q-S1); absolute path |
| `verifiedDir` | `~/.cache/fnkc-ctl/verified` | absolute path | changed: no namespace; absolute path |

"Memory size" is `checkLimit('memory')`: `^[0-9]+[bkmgBKMG]?$` and greater than 0. A wrong type or value fails the
request with `agent config: "<key>" must …` (wording from source; the memory sizes and `limits.cpus` name their key
instead of `checkLimit`'s `invalid memory limit: '<value>'`, which echoed the value).

Implemented in `server/lib/config.sh` (R4), done (#10): `config_load [file] [home]` sets readonly `CFG_*` variables and
arrays (list in the file's header). Changed from `agent-config.ts`, all stricter:

- "Absolute path": a string starting with `/`. "Text": non-empty, not starting with `-`. Every string has a length
  cap and no string may contain a control character, so each value is safe on one line and as a command argument.
- JSON `null` is a wrong type for every key (the source fell back to the default for some); `limits` must be an
  object; whole numbers stay below 2^53 (bash arithmetic).
- `docker` is not a setting any more, so `check-config` warns about it as an unknown key.
- Defaults under `~`: the gateway uses `$HOME` of the account it runs as; admin commands running as root pass the
  home of `--account` (default `fnkcsh`) from `getent passwd`.
- The file: `--agent-config <file>`, else `/etc/fnkc-ctl-sh/agent.json` if it exists, else all defaults. There is no
  environment variable for it (positron-remote's `FNKC_CTL_AGENT_CONFIG` is not read).

## Admin commands

`sudo /opt/fnkc-ctl-sh/fnkc-ctl admin <sub> …` on the installed host (R110, ported from
`src/cli.ts` and `src/admin.ts`). Options everywhere: `--account <name>` (default
`fnkcsh`), `--agent-config <file>`. Root required, except `check-config` and `resolve-image`. Each mutating
command writes a journal line. Each is `server/admin/<sub>.sh`; the dispatcher (R18) answers a missing file with a
clear error.

| Command | What | Source | Task |
| --- | --- | --- | --- |
| `check-config [file]` | prints the settings in force with defaults (JSON, pretty); warns about unknown keys | `cli.ts` | R4 |
| `resolve-image <image>` | prints the verified local image ID of an allowed image (provenance if required, moved-tag check). Prompts for sudo if a non-root caller cannot read the upload record | `host-image.ts` | R14 (done) |
| `record-image <image>` | records the image ID of an image loaded before upload records, under lock `image-store`, only when a project container runs exactly that image; written as the account (`setpriv`), never as root | `image-store.ts` `recordExistingImage` | R14 (done) |
| `add-user <name> <key file \| "key">` | writes `<keysDir>/<name>.pub` and the `authorized_keys` line, atomically (temp file, owner `fnkcsh`, mode 600), under lock `host`; replaces an existing line of that user and prints a notice to stderr when replacing the public key | `admin.ts` `addUser` | R18 |
| `remove-user <name> [--lose-work]` | unpushed-work check of every project (refuses and exits 1 if any), then removes the key under lock `host`, then stops the user's running projects; volumes kept; `--lose-work` skips the check | `cli.ts`, `offboard.ts` | R18 (revoke), R19 (check) |
| `list-users` | users with a marked line in `authorized_keys` | `admin.ts` `listUsers` | R18 |
| `status [--sizes] [--json]` | every user's projects, host memory against limits, installed releases, restore volumes; warns on stderr if restic 0.17+ is unavailable | `admin-status.ts` | R21 (done) |
| `projects <user> [--sizes] [--json]` | the same for one user, also after remove-user | `admin-status.ts` | R21 (done) |
| `remove-project <user> <project> [--delete] [--lose-work]` | removal report; `--delete` deletes unless work is not on Gitea (`--lose-work` anyway) | `cli.ts` | R33 (done) |
| `stop-all <user> \| --all-users [--yes]` | lists running projects, asks (`--yes` for scripts), stops each under its project lock | `cli.ts`, `agent.ts` `stopAll` | R33 (done) |
| `support-export [--since <time>] [--identifiers] [--json]` | journal summary for a support ticket (last day by default); field and value allowlists unless `--identifiers` is given | `journal.ts` | R34 |

Implemented in R18: the dispatcher (`server/fnkc-ctl admin`, root checked there; a command whose file is missing →
`admin <sub>: no such command in this release`; `$SUDO_USER` is the only variable it keeps, for `by`), and
`server/admin/{add-user,remove-user,list-users}.sh` on `server/lib/users.sh`. Changed from `admin.ts`:

- Every read, write and rename under the account's home (`~/.ssh`, `authorized_keys`, the lock directory) runs as the
  account (`setpriv`), never as root, so a symlink or swapped temp file planted there gains nothing. Lines without
  our marker are kept as they are.
- The account must exist (`getent passwd`), not be root, and have a plain absolute home.
- Before writing a public key, `add-user` checks the same `keysDir` ownership and permissions as `check-config`.
  It creates missing directories with mode 755 under the host lock (R54).
- `remove-user` checks `keysDir` the same way (root only) before reading or removing `<user>.pub` (R146). When it is
  unsafe it reads and removes nothing there, still removes the `authorized_keys` line and stops the running projects
  (the project check runs as if the key file were there), then fails: `<user>'s authorized_keys line is removed and
  the running projects are stopped, but <file> is not …`; journal `keysDir=unsafe`, `result=error`.
- `remove-user` (R19, `server/lib/offboard.sh`): without `--lose-work`, and while the user still has a line or a key
  file, it first runs the removal inspection (`removal_inspect`, as `remove-check`) on each of the user's projects
  under its project lock, two at a time, each in its own subshell (a refusal there ends only that inspection and
  becomes `not checked: <why>`; its exit handler runs at that subshell's exit only). Work not on Gitea (`lostWork`'s lines)
  or a project not checked (running, recovery container, restored archive, foreign object under the user's names,
  busy lock, docker failure) refuses: the list, `Details: …`, the `not revoked: ask <user> …` warning, journal
  `unverified=<projects>`, exit 1, nothing changed. Then it revokes and stops each running project under its project
  lock (`stopAll`); one stopped after a check is named `opened after the check`. Changed from `cli.ts`: the projects
  are found by the names of the user's containers and volumes (`docker ps -a`, `docker volume ls`), owned or not, not
  through `readAdminStatus` (R21), so an object under the user's names without the labels refuses instead of being
  missed. After revocation it lists each remaining project of the user, `  <project>: <state>; volumes <names>`,
  and the `admin remove-project` hint (`cli.ts`; R21, from `server/lib/status.sh`); a failure of that listing is a
  warning, the command still succeeds.
- `status` and `projects` (R21, `server/admin/{status,projects}.sh`, `server/lib/status.sh`): text and `--json` as
  `admin-status.ts` (same document fields; a volume is `{name, size?}`, without its labels), read-only, no lock, no
  journal line. A project is a managed container named `fnkcsh-<user>-<project>` with those labels and no
  `fnkcsh.restore` label (recovery and spoofed containers are not listed), or a volume under one of the project's
  names (the user is the part up to the first `-`). Restore staging volumes (named `fnkcsh.restore.<name>` or
  labelled `fnkcsh.restore`) are listed apart with creation time, age and `<snapshot>:<archive>`, never as a
  project's. Changed: the host line counts the memory limits of **every** running container on the host (one
  without a limit as the whole host), as admission does (`capacity.sh`), not only managed ones; the installed
  releases are `/opt/fnkc-ctl-sh/current` and `previous-release`. Status checks each file against its `MANIFEST`,
  names unlisted files and checks modes as `server/install.sh` `complete` does. The three release programs must
  have mode 0755, other files 0644 or 0755, and directories must disallow group or other writes. The fixed wrapper
  `/opt/fnkc-ctl-sh/fnkc-ctl` sits outside the release. Docker's strings are shown with control characters as
  `?`. A failure of `docker stats` only leaves memory use out (a warning); every other docker failure ends the
  command (exit 1). `admin-status.ts` has no journal part: the journal summary is `support-export`.
- `remove-project` and `stop-all` (R33, `server/admin/{remove-project,stop-all}.sh`, `server/lib/stop.sh`):
  `remove-project` runs the removal inspection (sizes included) under the project lock and prints `removalReport`'s
  Markdown (`offboard_report`, wording unchanged; control characters in names shown as `?`); it works for a revoked
  user too. With `--delete` it deletes under the same lock hold, right after the inspection (changed: positron-remote
  released the lock and compared fingerprints), unless work is not on Gitea (`not deleted: …`, exit 1) or
  `--lose-work` is given; journal `admin-remove-project` with `project`, `lostWork`, `removed` (only with `--delete`).
  If Docker fails during deletion, stderr and the warning log list the objects already deleted (R89).
  `stop-all` lists `  <user>: <project> (since <start>)`, asks `[y/N]` (refuses without a terminal unless `--yes`),
  then stops each project under its lock (`stop_all`, shared with `remove-user`; the `stop` request shares
  `stop_container`); a failed stop is named, the others still stop, exit 1; journal `admin-stop-all` (`user=*` with
  `--all-users`, `stopped=<user>/<project>,…`, `failed`), written only once confirmed. Users for `--all-users` are
  found from the `fnkcsh.user` label of running managed containers, then each user's own containers by ownership
  (`find_owned`): a recovery container or a container under a user's name with other labels is never stopped.
  R74/R95: `--all-users` also removes leftover helper containers after confirmation, or immediately if no projects
  are running. The sweep skips projects whose lock is held and rechecks the helper's name and labels before
  removing it by immutable ID under that lock.
- Messages go to the terminal (stderr), not to the journal; the journal gets the one `admin-<sub>` line, also when the
  command dies midway (`error="failed (exit status N)"`).

## Behaviour by area

Status: **kept** (same behaviour), **changed** (said how), **dropped** (said why). `Done` is marked by the task.

### Lifecycle

| Behaviour | Status | Source | Task | Done |
| --- | --- | --- | --- | --- |
| Forced command, `parseCommand`, 2 MiB / 10 s stdin cap, reply envelope, journal | kept; environment cleared first (changed) | `cli.ts`, `serve.ts`, `journal.ts` | R3 | changed (#8): Unicode whitespace is not a separator (refused); an unknown first word is always `unknown-command` |
| Key recheck on every request and during `connect` | kept | `agent.ts` `authorized`, `connectProject` | R3, R7 | done (#8) per request; `connect` done (R7): a key gone or changed ends the stream with an error on stderr |
| `connect` to the container's sshd | changed: `docker exec -i --user root -- <container ID> /usr/sbin/sshd -i` (confirmed by R7 against a real environment image under the hardening flags, `test/integration/connect.sh`); no published port | `agent.ts` `connectProject` | R7 | done (R7) |
| `list` with memory and idle fields (`/run/fnkc-idle`) | kept | `agent.ts` `list`, `idleState` | R8, R66, R133, R164 | done (R8, `server/requests/list.sh`); changed, all stricter: only containers that pass the ownership check (`find_owned`) and carry a project container's name are listed, and `docker stats` is asked only about those; the idle file is read with `head -c 4096` (was `cat`), counts have 1 to 9 digits (longer ones are ignored like other bad lines), a time outside years 1970–9999 is left out (the source failed the whole list), and a `memory` value with a control character or over 64 characters is left out; R66: idle files are read in parallel with up to eight readers; R133: running containers report `sshPort: 22` (see «connect»); R164: memory and idle reads share one 15 s deadline after the inventory (stats at most 10 s, each idle read at most 10 s and never past it), and a running container whose memory or idle state was cut off by it, or whose `docker stats` failed, gets the optional `metricsMissing: true` (older clients ignore it; the sidebar shows «usage unknown») |
| Container scripts (entrypoint, idle watch, `fnkc-projects`, R profile, snapshot, environment) | kept, Bash rules | `ctl/container/*` | R9 | done (#13): env values checked against the gateway patterns; autosave still in Positron's node (image has no jq); changed (R48): the entrypoint runs no listening `sshd -D` (connect starts `sshd -i`), marks the end of its setup with `/run/fnkc-ready` and waits for the stop |
| Create with hardening: capabilities `AUDIT_WRITE CHOWN DAC_OVERRIDE FOWNER KILL NET_BIND_SERVICE SETGID SETUID SYS_CHROOT` only, limits, own network, log rotation 10m×3, `--restart no`, read-only Positron server, extensions helper with `ext-owner-seccomp.json` | kept | `agent.ts` `createArgs`, `docker.ts`, `positron-server.ts`, `ctl/server/ext-owner-seccomp.json` | R10 | create arguments, volumes, network, script copy and the Positron build check done (R10, `server/lib/container.sh`); changed (R109): no published port (the source published `127.0.0.1::22`; `connect` reaches sshd through `docker exec`, see «connect»), and `test/integration/connect.sh` creates its container with these functions and the real container scripts, then runs start's readiness check; changed, all stricter: an existing volume under a project's name must carry the project's labels (the source used unlabelled ones too), and `docker create` gets the verified image ID and the inspected network ID after `--`; the extensions helper done (R56, `server/lib/extensions.sh`, called by `server/requests/start.sh` before any container starts, never for a reconnect): the three scripts and the deadlines (20 s, 60 s, 300 s) unchanged, `server/ext-owner-seccomp.json` shipped in the server bundle and read next to `lib/` (missing: a warning and `CHOWN` only); changed: a stopped container's extensions volume is first ensured with the project's labels (`ensure_volumes`), so a helper's mount never creates it unlabelled, and a helper's stderr in a message is cut to its last 2000 characters (its progress to 100 lines); old extensions volumes (one per Positron commit) are not pruned, as in positron-remote: `remove` deletes them with the project (audit 12-01 Q9); R108: the network stays while the project is stopped (start reuses the stopped container, which refers to it; `remove` deletes it), used-up Docker address pools answer `capacity` naming `default-address-pools`, and `install.sh` warns when `/etc/docker/daemon.json` does not set it |
| Admission: `quota`, `capacity` under lock `host` | kept | `capacity.ts` | R10 | done (R10, `server/lib/capacity.sh` `capacity_admit`; refuses unless the caller holds lock `host`; Docker names that do not look like names are shown as `?`) |
| Removal of the legacy `-ext` volume | dropped: clean start (Decision 4) | `layout.ts` | R10 | dropped (R10): nothing ported |
| Start: validate, create or start, readiness (30 checks, log tail 20 lines / 4000 chars) | kept | `agent.ts` `startLocked`, `ready` | R11 | done (R11, `server/requests/start.sh`): StartRequest checked with `jq` and the gateway patterns, image by `images_environment`, create, script copy, admission and `docker start` by container ID under lock `host`, readiness by container ID; changed: no published-port check in readiness and `sshPort` is 22 (see «connect»); readiness checks the entrypoint's `/run/fnkc-ready` instead of a listening sshd's pid (R48; a container still running an older entrypoint passes with its sshd's pid, only while that pid is an sshd), then `sshd -t`; the key is rechecked under lock `host` and must equal the one the container is created with; a container this start created that does not become ready is removed (never its volumes). An update pending and the replacement of a stopped container of another setup are R12 (rows below); the existing checkout is read under the project lock (R51, row «Checkout» below); provenance before a create or replacement is R79 (row «Provenance») |
| Update pending: never replace a running container (`updatePending: true`) | kept | `agent.ts` `connectPending` | R12 | done (R12, `server/requests/start.sh` `start_pending`): a running container of another setup, or whose new pin is not on the host at all (no upload asked; an untrusted upload tag still answers `image-missing`), is reconnected to as it is with `image` = its own pin (`FNKC_IMAGE_DIGEST`, else `Config.Image`), `pinnedImage` = the request's pin and `updatePending: true` (journal `updatePending=true`, warning); refused with a request to stop and reopen when its image serves another Positron build (or its build is unknown) |
| Recovery container, `replacement-not-ready`, `discardReplacement` | kept | `agent.ts` `startLocked` | R12 | done (R12, `server/lib/replace.sh`, `server/requests/start.sh` `recover`): every step by container ID under the project lock; a stopped container of another setup is renamed to `fnkcsh.recovery.<user>.<project>` after the provenance check, the new one created; any failure before readiness removes the new one and renames the old one back if the name is free (else it stays for the next start); readiness is the commit point, then the predecessor is removed with `docker rm` (no `-f`); a failure warns and renames it to `fnkcsh.stale.<user>.<project>` (R81: a stopped replacement is then never taken for an unstarted one), which the next start removes before anything else (a failure only warns); if that rename fails too, it stays under the recovery name and the warning asks for the administrator. At the next start a recovery container comes back when nothing or a stopped (unstarted) replacement is under the name; a running replacement must pass readiness, else `replacement-not-ready`; `discardReplacement: true` (only the JSON boolean) removes the unready one with `-f` (never volumes) and creates afresh, the recovery container then stays until a start succeeds; `discard-replacement-v1` advertised by `start`. A recovery container that is not the user's is refused (own_object), as before |
| Rename of legacy `<container>-previous` | dropped: clean start | `agent.ts` `startLocked` | R12 | dropped (R12): nothing ported |
| Stop (90 s), qualified stop and outcomes, `busy`, `keep` (3 days), `checkout` | kept | `agent.ts` | R13, R51 | stop, qualified stop, `busy`, `keep` done (R13; `server/requests/{stop,busy,keep}.sh`); `checkout` done (R51, row «Checkout») |
| Checkout: `CHECKOUT_SCRIPT` in a read helper, restore-label refusal, `manifestImage` + `checkImage`, `trustedEnvironmentImage`, 5 s project lock, `CheckoutState` none/present/unknown with `reason`; the start reads it again under its lock (revision and pin win, `checkout-pins` for a `positronImage` of another pin, another repository refused) | kept | `agent.ts` `checkout`, `readCheckout`, `trustedEnvironmentImage`, `CHECKOUT_SCRIPT` | R51 | done (R51, `server/lib/checkout.sh`, `server/requests/checkout.sh`, `server/requests/start.sh`; `images_trusted_environment` moved from `removal.sh` to `images.sh`); changed, all stricter: the project volume must carry the project's labels (else `unknown`, never mounted), the helper's output over 132 KiB is not read, checkout diagnostics come from the helper's stdout (at most 500 characters); Docker stderr is kept in the journal (R136), and a `container.json` image with a control character is refused; with `requireProvenance` (R103) the helper runs only an image accepted under the active policy (`provenance_accepted`, `provenance_container_marked` in `server/lib/provenance.sh`): the container's own with its current `fnkcsh.provenance` mark, or a pin verified in `verifiedDir` (`images_trusted_environment` skips the others); the start verifies the request's proof before the helper when neither applies; the query reads the container, the image chosen from it and the volume all under the one project lock (R106), so a concurrent start or removal never yields a stale container or a read with a replaced image; when the lock stays busy for 5 s the reply is `unknown` with the container read after the wait |
| Locks with timeouts, lock order (reference/lifecycle.md «Lock ordering and availability») | changed: `flock` instead of Python `fcntl`; default timeout 120 s; busy ends a script with exit status 75 and `operation is busy; timed out waiting for <file>`, and a gateway request answers `{"ok":false,"code":"busy","error":"operation is busy; timed out waiting for <file>"}` (R44: lock.sh refuses with `refuse --code busy`, which keeps the message in the request directory and exits 75 (R137), serve.sh answers code `busy` for a request ending with status 75; a caller that catches the busy status is unaffected); order project → image-upload → image-store → host enforced in-process (a violation or a repeated lock dies at once instead of waiting for itself); released by the kernel when the holder ends, even on SIGKILL; lock files are opened read-only and must be regular files, and as root a missing one is created as the lock directory's owner (`setpriv`), never chowned, so a symlink planted in the account's directory makes root create, truncate or chown nothing (R86); the open has 10 s (a SIGALRM timer whose trap refuses), so a FIFO swapped in after the checks cannot hang admin commands and backups (R90; a device swapped in through a symlink after the checks is still opened read-only for that moment before the regular-file check refuses it: bash has no `O_NOFOLLOW`, and taking the descriptor from a helper running as the account needs CAP_SYS_PTRACE; accepted (R152) because the account is in group docker, so already root-equivalent, and the lock directory must stay writable by it for project locks made on demand) | `lock.ts` | R6, R86, R44, R90, R137, R152 | done (#9, R86, R44, R90, R137, R152) |

### Images

| Behaviour | Status | Source | Task | Done |
| --- | --- | --- | --- | --- |
| `allowedImages` exact repositories, digest pins | kept | `validate.ts` `checkImage`, `agent-config.ts` | R4, R14 | done (R14): `images_check`, `images_pin`, `images_uploaded_tag` in `server/lib/images.sh` |
| Verified image IDs on classic and containerd stores, moved-tag refusal, loaded records | kept | `host-image.ts`, `image-store.ts` | R14 | done (R14): `image_on_host` (a pulled image wins over the upload tag, which is then reported stray), `images_resolve`, `images_record_existing`; stricter: the upload tag's image ID must be `sha256:<64 hex>`. Checking a fresh `docker load` against the upload's config on the containerd store (`isLoadedUpload`) is part of the upload (R15). Provenance on this host: `images_provenance_verified` reads the `verifiedDir` mark (R16) |
| `images` request (other users' containers only counted) | kept | `agent.ts` `images` | R14 | done (R14): `server/requests/images.sh` |
| `pullImages` | kept, default `false` | `agent.ts` `environment`, `imageId`, `untagStray` | R58 | done (R58): `images_environment` in `server/lib/images.sh` (the start's image ID: pull by `repository@digest` under lock `image-store`, checked again under the lock; the running container's unrecorded upload accepted untrusted; a stray upload tag removed with a warning, only noted while a container uses it); reports through `ENV_ID`/`ENV_TRUSTED` and returns 0, so the start (R11) answers `image-missing` |
| Upload verification (manifest, layers, architecture, tar bounds, staging cleanup) before `docker load` | kept | `image-store.ts`, `oci.ts`, `tar.ts` | R15 | done (R15): `server/requests/install-image.sh`, `server/lib/image-store.sh` (`store_receive`: parts read with `dd` under 60 s idle / 4 h deadlines, each checked by `sha256sum` and size before the next; architecture; unpacked size by `gzip -dc` bounded by `maxUnpackedImage`; staging space with `imageReserve`; `maxImageStorage` under lock `image-store`; `isLoadedUpload` on both stores; `images_record_loaded`), `server/lib/oci.sh` (manifests with `jq`). Changed: the `docker load` archive is written by GNU `tar` from `blobs/sha256/<hex>` and `manifest.json` instead of `tar.ts`; `image-rejected` also covers a wrong architecture, an unsupported or malformed manifest and the manifest, image and unpacked bounds (the source answered those without a code); the key is rechecked after waiting for `image-upload`. R96 tests duplicate uploads, a load waiting for a pull, and lock release and staging cleanup after a killed upload. |
| Provenance: offline `gh attestation verify --bundle … --custom-trusted-root`, `verifiedDir`, weekly trust-root refresh | kept (Decision 2) | `provenance.ts`, `ctl/server/refresh-trust-root.sh` | R16 | done (R16, R79, R68): `server/lib/provenance.sh` (`provenance_verify`: proof from the [StartRequest](#startrequest), bundle ≤ 1 MiB, base64 manifest capped at roughly 5.33 MiB in the verifier and further bounded by the gateway's 2 MiB cap on the whole request (R94), the manifest's sha256 must be the pinned digest, then `gh attestation verify <manifest> --repo --bundle --custom-trusted-root --signer-workflow <repository>/<workflow> --source-ref refs/heads/main` under a 60 s timeout; a pass writes `<verifiedDir>/<hex>` = `<repository>|<workflow>|refs/heads/main`, mode 600; a missing or oversized proof has no code, every other refusal is `provenance-refused` with gh's last line and the trust root's date; `provenance_verified`, used by `images_provenance_verified` for `images_resolve` and start, ignores links and marks of another policy), `server/refresh-trust-root.sh` (`[--from <file>] [destination]`, checked with `jq` instead of Python, replaced in one step, mode 644; its temporary file is removed also when TERM, INT or HUP stops it, R93). Done (R79, `server/requests/start.sh`): with `requireProvenance`, start runs `provenance_verify` on the image to run with its own StartRequest (`provenanceBundle`, `provenanceSubject`) before a new container is created and before a stopped one of another setup is set aside for a replacement; a running or unchanged existing container needs no proof; a refusal answers its `provenance-refused`, a missing or oversized proof plain `error`; `image-provenance-v1` advertised by `start`. Done (R68): `server/install.sh` installs the trust root (download, or `FNKC_TRUSTED_ROOT=<file>`) and the weekly `fnkc-ctl-sh-trust-root.timer` |
| `removeImage` (local Images panel) | dropped: local mode (never on the gateway) | `agent.ts` `removeImage` | — | — |

### Removal

Helper stdout and stderr independently accept at most 8 MiB each (R74, `server/lib/docker.sh`). The Docker CLI
writes to private, size-limited files. Excess output is refused before parsing and the helper is removed.
`docker diff` of the project container is bounded the same way at 8 MiB (R148, `_removal_writable` in
`server/lib/removal.sh`): it goes straight to a size-limited file, and more output refuses `remove-check` and
`remove` with "docker diff output exceeded 8388608 bytes; deletion is unavailable" before any path is parsed or
copied, so a partial change list is never fingerprinted. The leaves of that list are copied out one `docker cp`
each, all within one 600 s budget rather than 600 s per leaf (R156), so a container with very many or slow changed
files cannot keep an inspection, or the project lock `remove` holds, for hours: past the budget `remove-check` and
`remove` refuse with "copying its changed files took longer than 600 s; deletion is unavailable" and nothing is
fingerprinted or removed.

Deliberate divergence from positron-remote's `outsideProject` (R158, `REMOVAL_OUTSIDE_JQ` in
`server/lib/removal.sh`): a top-level home entry that `docker diff` marks changed (`C`), such as an edited
`~/.bashrc`, is reported as outside work like an added one (`A`); the source reported only added ones, so the
extension took the simple confirmation and the edit was lost. A top-level directory that the diff marks `C` only
because a path below it changed is not reported itself; the paths below it decide, with the generated-path
exclusions unchanged. Delete, admin preview and offboarding share this inspection.

If a partial deletion leaves only the project's network (R160), `remove-check` verifies its name and ownership
labels and reports it without looking for an environment image or running a read helper. The fingerprint includes
the inspected network ID, so a replacement under the same name requires a new check and confirmation.
The extension's network deletion error offers **Check Again** using the original project and host even after
the Projects panel refreshes. The new confirmation lists the objects from that fresh check.

| Behaviour | Status | Source | Task | Done |
| --- | --- | --- | --- | --- |
| `remove-check` report via the unchanged `REMOVAL_SCRIPT` in a `read` helper container | kept | `removal-inspection.ts` | R17 | done (R17, `server/lib/removal.sh`, `server/requests/remove-check.sh`): the script byte for byte (a test pins its hash), `parseRemovalOutput`, `outsideProject` and `writableContent` in jq and bash; without a container the newest trusted environment image reads the volumes; capability `content-removal-v1`; Git diagnostics come from the helper's report and Docker stderr stays in the journal (R136); with `requireProvenance` (R103) the helper runs the container's image only with its current mark, else a verified trusted image, else deletion is refused |
| Fingerprint, recomputed under the project lock by `remove` | changed: sha256 of a canonical `jq -S` document (opaque 64 hex to the client, as before) | `agent.ts` `inspectRemoval`, `remove` | R17 | done (R17): the RemovalCheck without sizes and `holds`, plus the volumes' content hash, the writable layer's hash and the container's image ID; `remove` deletes the container and network by their inspected IDs |
| Refuse restored-archive volumes, running projects, recovery containers; delete without `-f` | kept; changed: an object under one of the project's names (recovery container, volume, network) that is not the user's is refused, not ignored; the legacy `<container>-previous` is not looked for (clean start) | `agent.ts` `refuseRestored`, `remove` | R17 | done (R17) |
| Offboarding check before revocation, `--lose-work` | kept | `offboard.ts`, `cli.ts` | R19 | done |

### Admin and install

| Behaviour | Status | Source | Task | Done |
| --- | --- | --- | --- | --- |
| `check-config` | kept; also `--account` for the defaults under `~` | `cli.ts`, `agent-config.ts` | R4 | done (#10) |
| `add-user`, `remove-user` (revoke and stop), `list-users` | kept; command line in `authorized_keys` without Node; files under the account's home written as the account | `admin.ts`, `cli.ts` | R18 | done (#14) |
| `status`, `projects` | kept; changed: reserved memory counts every running container, as admission (see «Admin commands») | `admin-status.ts` | R21 | done |
| `remove-project`, `stop-all` | kept; `remove-project --delete` deletes under the inspection's lock hold | `cli.ts`, `agent.ts` `stopAll` | R33 | done |
| `support-export` | kept | `journal.ts` | R34 | done: reads `fnkc-ctl-sh` journal entries for the selected period, exports redacted text or JSON; `--identifiers` retains message fields and warns on stderr |
| `install.sh`: releases with `MANIFEST`, one `current` link, rollback, switch recovery, installer lock | kept, changed (see below); checks bash ≥ 5, docker, OpenSSH, flock, setpriv, getent, GNU tar, gzip, jq, gh instead of Node | `ctl/server/install.sh` | R20, R68, R120 | done (`server/install.sh`) |
| `volume-backup.sh`, `render-reviewed.py` | kept, changed (see below) | `ctl/server/` | R22 | done (`server/volume-backup.sh`, `server/render-reviewed.py`) |
| Node runtime on the host | dropped (plan) | — | R20 | done |

`server/install.sh` (R20), changed from `ctl/server/install.sh`:

- A release is the bundle's `server/` and `container/` trees, `releases/<version from server/VERSION>-<12 hex of the
  MANIFEST's sha256>`; complete means every MANIFEST checksum matches **and** the release holds no other file and no
  link **and** its modes are as staged (R104: no group- or other-writable directory, files 644 or 755, and `server/fnkc-ctl`,
  `server/install.sh`, `server/refresh-trust-root.sh` always 755 whatever the bundle says), so a reinstall repairs a
  release whose program lost its execute bit. `/opt/fnkc-ctl-sh/fnkc-ctl` is a fixed two-line wrapper that execs `current/server/fnkc-ctl`, so the program
  finds `lib/` and `container/` in its own release (`FNKC_CONTAINER_DIR` default).
- No command on `PATH`: positron-remote owns `/usr/local/bin/fnkc-ctl`; admins run `sudo /opt/fnkc-ctl-sh/fnkc-ctl
  admin …`.
- Checked before the switch (R104): the sshd `Include` with the other dependencies, then, once the release is
  staged, the account and `agent.json` set up, the staged `server/fnkc-ctl` executable, `docker info` as the account
  and the staged release's `admin check-config --account <account>` as the account. A failure there leaves `current`,
  `previous-release` and both releases as they were, and removes the candidate unless one of the two links names it
  (R132). Before switching, the installer also creates a missing configured `lockDir` as `fnkcsh` and verifies
  that it is owned by that account with mode 0700 (R46). Old releases are pruned only after every later step has passed;
  a failure after the switch prints `sudo /opt/fnkc-ctl-sh/install.sh --rollback` (with the versions).
- `/etc/fnkc-ctl-sh` and `keys/` root-owned, mode 755; `agent.json` created once from `server/agent.example.json`.
  No settings migration and no re-enrolment of keys (clean start, decision 4).
- sshd drop-in `00-fnkc-ctl-sh.conf` (`Match User fnkcsh`, no forwarding, no TTY); when `sshd -t` refuses it, the
  previous drop-in is put back. Changed (R163): the drop-in is written and checked before the switch, and the
  previous one is kept until `sshd -t`, the effective policy and the reload have passed; any of them failing puts it
  back (after a failed reload, reloads sshd with it again) and stops with `nothing switched`, the candidate removed.
  `--rollback` leaves the drop-in alone (it names no release). Without systemd it asks the admin to reload sshd instead of failing. R120 removes
  the installer's `--account` option and refuses to replace an older drop-in for a custom gateway account.
- An absent or older-than-0.17 restic warns on stderr without blocking install or `admin status` (R87).
- R120 journals completed installs, rollbacks and switch recoveries through `logger -t fnkc-ctl-sh`. A logging
  failure warns and leaves the operation's result in place.
- Trust root (R68): every run fetches `/etc/fnkc-ctl-sh/trusted-root.jsonl` with
  `current/server/refresh-trust-root.sh` (gh, 120 s limit). Without GitHub the install still succeeds: it keeps the
  installed file with a warning (its date), or, with none, warns that no image can be verified and names
  `sudo FNKC_TRUSTED_ROOT=trusted-root.jsonl ./server/install.sh`. A file given that way is checked before anything
  changes (a missing or invalid one stops the install) and installed without gh. A linked trust root is refused.
  `timeout` joins the checked dependencies. The installer always writes the default path; `admin check-config`
  (run by the installer before the switch) refuses any other `trustedRootFile` (R92).
- Weekly refresh (R68): with systemd, `/etc/systemd/system/fnkc-ctl-sh-trust-root.{service,timer}` (positron-remote:
  `fnkc-ctl-trust-root.*`), enabled with `--now`; `OnCalendar=weekly`, `Persistent=true`, up to 6 h random delay. The
  oneshot service runs `/opt/fnkc-ctl-sh/current/server/refresh-trust-root.sh` as root without capabilities,
  `ProtectSystem=strict` with only `/etc/fnkc-ctl-sh` and its state directory (gh's `HOME`) writable, `AF_UNIX`,
  `AF_INET` and `AF_INET6` only, `@system-service` syscalls. A unit that cannot be enabled is a warning; without
  systemd the installer asks the admin to refresh by hand. The refusal text `PROVENANCE_REFRESH_COMMAND` names the
  same script.

`server/volume-backup.sh` and `server/render-reviewed.py` (R22), in each release under
`/opt/fnkc-ctl-sh/current/server/`; operators run them as root (`sudo`), not through `fnkc-ctl admin` (whose cleared
environment would drop restic's settings). Changed from `ctl/server/`:

- Both run the helper or renderer only by the image ID that `fnkc-ctl admin resolve-image` of their own release
  prints (no Node); as root `FNKC_CTL` is ignored. `volume-backup.sh` also ignores every other `FNKC_*` variable and
  fixes `PATH` as root, and takes `--account` / `--agent-config` like the admin commands (passed on to the resolver).
- Backup takes only a project's volume (`fnkcsh-<user>-<project>-project|data|library`, `fnkcsh-ext-…`, checked with
  `is_project_object_name`) and holds that project's lock from `lockDir` (`server/lib/lock.sh`, no Python); any other
  volume is refused (exit 2) instead of getting a lock of its own. Snapshots are tagged `fnkcsh` and the volume name.
- Restore writes only into a new `fnkcsh.restore.<name>` (label `fnkcsh.restore=<snapshot>:<archive>`), under the
  new lock `restore-<name>` (project rank); the snapshot (hex ID) and archive path (`/…` components without `..`) are
  validated and passed to `restic dump` after `--`.
- `render-reviewed.py`: approvals in `/etc/fnkc-ctl-sh/approvals/`, settings `/etc/fnkc-ctl-sh/agent.json`, private
  results in `/var/lib/fnkc-ctl-sh/reports/fnkcsh.report.<id>`; the run's container and work volume are
  `fnkcsh.report.<id>` and `fnkcsh.report.<id>.work` (a namespace no project can match; positron-remote's
  `fnkc-report-<id>` was a valid project container name of a user `report`). Python 3 is needed only on the host that
  renders reports.
- `test/integration/backup.sh` (R85) uses Docker and restic in CI to check snapshot creation, restore metadata and
  hard links, stripped set-ID bits, target refusal, failed restore cleanup and retry, and rejection of untrusted helper
  images. `admin status` lists the `fnkcsh.restore.*` volumes (R21).

### Extension and client

| Behaviour | Status | Source | Task | Done |
| --- | --- | --- | --- | --- |
| Positron extension (sidebar, Images panel, Open/Stop/Delete, self-update) with `SshTransport` | kept, in `extension/` with its node:test suite (CI job `extension`); Stop This Project and Close the Window runs `dist/background-stop.cjs` instead of the Node CLI; positron-remote's host halves (`image-store.ts`, `capacity.ts`, `agent-config.ts`, the host names of `layout.ts`) are gone from `extension/src` (R114) | `extension.ts`, `sidebar.ts`, `images-view.ts`, `client/*` | R23 | done |
| Parity: the extension's `SshTransport` against the bash server | kept (plan Decision 7: the transport doubles as the parity test): `test/integration/parity.sh` installs the server with `server/install.sh` in a disposable Ubuntu container (runner's Docker socket), pulls the project template's base environment and its published Positron build by digest (R144), and `test/integration/parity/driver.mts` (Node of `.nvmrc`, type stripping, no build) drives `transport.ts` unchanged over real SSH through ping, list, checkout, busy, keep, start (with `positronImage`, twice), stop (absent, qualified other repository, stopped, already stopped), remove-check and remove; each reply is checked field for field against `protocol.ts` (no extra fields, no `null`) and its outcome against positron-remote's | `client/transport.ts`, `protocol.ts` | R26 | done (#PR) |
| Packaged extension smoke test and Windows SSH handoff | CI installs the built VSIX into the minimum VS Code from `engines.vscode` and checks activation and commands. The extension suite also runs on Windows and checks the Remote SSH alias, quoted paths and remote folder URI. The Docker connect fixture runs on native x64 and arm64. | `.github/workflows/ci.yml`, `extension/test/`, `test/integration/connect.sh` | R115 | done |
| Check Setup server diagnostics | changed: report missing required capabilities and protocol mismatch on an answered ping, point an unenrolled SSH key to the administrator, and give network advice for SSH connection failures | `client/doctor.ts`, `protocol.ts` | R111 | done |
| Gitea host key and endpoint for Check Setup and Open | changed (audit 12-06 U3): both resolve the Gitea target with `ssh -G`. Open copies the keys ssh trusts (HostKeyAlias, UserKnownHostsFile, GlobalKnownHostsFile, hashed entries; `~/.ssh/known_hosts` as fallback) into the container under the name git there looks up. A HostName or Port from `~/.ssh/config` cannot be carried: Check Setup names it with the address to set in Git Remotes, and Open stops before cloning. A key that ssh trusts but Open cannot find is reported with the file to trust it in | `client/ssh-endpoint.ts`, `client/doctor.ts`, `client/open.ts` | R165 | done |
| Gateway words `fnkc-ctl agent <request>` and the ProxyCommand `… fnkc-ctl agent connect <project>` | kept | `client/transport.ts`, `client/ssh.ts` | R23 | done |
| Automatic host selection for Open | Selects the first configured host. Reports it as unreachable only when the transport reports `NoAnswer` and passes other errors through. | `client/open.ts` | R138 | done |
| `LocalTransport`, in-process `Agent`, local Docker mode | dropped in v1 (Decision 7): a host without `ssh` fails with "… is Docker on this computer, which this version does not support" and points to Import Configuration; Check Setup reports it as a failed server row, the panels show it as "not supported", Import Configuration refuses a `config.json` that names no server, and the Settings schema requires `ssh`. Removed (R61): `client/engine.ts`, `colima-idle.sh`, `docker.ts`, `tar.ts`, the settings `localEngine`, `wslDistro`, `idleMinutes` (and `config.json` `local`), the commands *Set Up Docker on This Computer* and *Remove from This Computer*, the "Docker on this computer" check, decryption allowed by default on a local host, and the Node CLI hints (`fnkc-ctl build`, `images --cleanup`, `--host`, `--unlock`). The positron-remote 0.3 SSH alias `fnkc-<host>--<project>` is no longer recognized or removed (R65): an entry counts only if its metadata names its own alias | `client/*`, `agent.ts` | R23, R61, R65 | done |
| Node CLI `fnkc-ctl` on the client (`open`, `build`, `remove`, `images --cleanup`, `ssh-config`, …) | dropped; `list`, `stop`, `doctor` move to bash `client/fnkc` (Decision 6): hosts from the extension's `config.json` (`--config`, `FNKC_CTL_SH_CONFIG`, `~/.config/fnkc-ctl-sh/config.json`; under Git Bash `%USERPROFILE%` and Windows paths through `cygpath`, Decision 1), the same ssh options and gateway words as `SshTransport`; `list [--host]` prints a table, a host that fails makes exit 1; `stop <project> [--host]` checks the protocol via ping and stops on each host, prints stopped / already stopped / no container / other repository / could not check, exit 1 if a host could not be checked; `doctor` checks ssh, git, GnuPG (note only), jq, the configuration, the SSH key and each host (ping, host key, refused key, incompatible). The `owner/name` form of `stop` uses the first `gitRemotes` server. A web link to a repository on a configured Git host uses that host's matching remote, and a full SSH or HTTPS Git URL can be used directly. A qualified stop sends the repository URL only to hosts advertising `qualified-stop-v1`; a host without it reports a failure and is left alone. Changed: no `--status-file` (the extension stops through `background-stop`), no `doctor --json`; Positron's own settings are not read | `cli.ts` | R25, R78, R170 | done |
| Extension id, display name, `~/.ssh/fnkc` entry directory and Include marker, release and update URLs | changed: own values so it coexists with positron-remote's (Decisions 4, 7): id `fnkc-stats.fnkcsh-projects`, display name and command category *FNKC Projects SH*, command, view and setting ids `fnkcshProjects.*`; entries in `~/.ssh/fnkcsh`, `Include fnkcsh/*.conf` under the marker `# Added by FNKC Projects SH: …`; positron-remote's `Include fnkc/*.conf` and `~/.ssh/fnkc` are never counted, changed or removed; config `~/.config/fnkc-ctl-sh/config.json` (`FNKC_CTL_SH_CONFIG`), cache `~/.cache/fnkc-ctl-sh`; kernel lock names `fnkcsh-lock-…` / `Local\fnkcsh-…`; updates from the releases of `fnkc-stats/positron-remote-sh` (tag `fnkcsh-projects-v<x.y.z>`, assets `fnkcsh-projects.vsix`, `.sha256`, `fnkcsh-projects-compat.json`; R28 must publish these names), not from `envRepository`. Gateway words stay `fnkc-ctl agent …` (the server's forced command parses them, [Entry](#entry)). The SSH host alias stays the project name (or `<host>-<project>`), as in positron-remote (user, 2026-11-30): with both extensions installed and a project of the same name, the Include listed first in `~/.ssh/config` wins; the user docs say so (R29) | `package.json`, `client/ssh.ts`, `client/update.ts`, `client/config.ts`, `lock.ts` | R24 | done |
| Client locks through `python3` (`fcntl`) on macOS/Linux, PowerShell on Windows | changed (R36): no Python; the extension takes kernel locks itself — `flock` via `open(O_EXLOCK)` on macOS, an abstract Unix socket on Linux — released when its process ends; Windows keeps the PowerShell mutex; Check Setup checks only PowerShell | `lock.ts` | R23 | done |
| User docs in Russian (README, `manual.md`, `workflow.md`) | changed: adapted from [reference/manual.md](../reference/manual.md) and [reference/workflow.md](../reference/workflow.md) to FNKC Projects SH ([manual.md](manual.md), [workflow.md](workflow.md), README «Аналитикам», `extension/README.md`): own commands, paths and release URLs; no local Docker mode and no Node CLI `fnkc-ctl`; a section on the bash `fnkc`; a section on running next to positron-remote's extension, which says not to open projects of the same name in both (SSH alias, R64) | `docs/manual.md`, `docs/workflow.md`, `README.md` | R29 | done (#PR) |
| Compatibility file (protocol and capabilities) for server-first upgrades | kept, published by the release ([Release](#release)): written from the extension's `protocol.ts`, not from `fnkc-ctl --version --json` | `cli.ts` `--version --json`, `client/update.ts` | R28 | done (#PR) |

### Release

| Behaviour | Status | Source | Task | Done |
| --- | --- | --- | --- | --- |
| One release per version: server bundle, `.vsix`, checksums, attestation, compatibility file, notes «Server bundle … changed: yes/no» | kept, changed (below) | `.github/workflows/extension.yml`, `.github/scripts/publish-release.sh` | R28 | done (#PR) |
| Release on every change of `ctl/` in main | changed: `release.yml` runs on every push to main and releases when `server/`, `container/`, `client/` or `extension/` differ from the newest release tag merged into main (`.github/scripts/release-needed.sh`), so a change whose own run did not publish goes out with the next push; also by hand (`workflow_dispatch` on main, always releases). A push run whose commit is no longer the head of main ends with a notice (`RELEASE_SUPERSEDED=skip`) | `extension.yml` | R28, R82 | done |
| Build checks that the staged server serves the bundled extension and `fnkc` | The build runs the staged gateway's `ping` before packaging and checks its reply against both clients' requirements | `.github/scripts/build-release.sh` | R107 | done |
| The published `fnkc` reports the release version | The build stamps `client/fnkc` before hashing it. Verification checks `fnkc --version`. | `.github/scripts/build-release.sh`, `.github/scripts/verify-release.sh` | R116 | done |
| Install and upgrade from the built server archive | The CI fixture checks the archive checksums, extracts two builds, and tests fresh install, upgrade, rollback and switch recovery in Ubuntu. | `test/integration/install.sh`, `.github/scripts/build-release.sh` | R84 | done |
| CI unit tests | Static lint and three Linux bats shards run in parallel. The shards build the same pinned test image used by local Docker-backed lint and cover missing installer dependencies. Windows Git Bash uses the same bats revision. | `.github/workflows/ci.yml`, `lint.sh`, `test/helpers/` | R125 | done |
| Local client tests | With bats installed, `./lint.sh` runs the client tests natively, including on macOS with BSD chmod and Bash 3.2. | `lint.sh`, `test/helpers/` | R77 | done |
| Scheduled checks | changed: weekly `checks.yml` runs the whole CI on main and checks the latest release as users download it (assets, checksums, layout, `server/VERSION`, `fnkc --version`, attestations); the real provenance check of the template pin's image is the `provenance-pin` job of `ci.yml`, so it runs on every PR, weekly and before every release | `ctl-checks.yml` | R28, R83 | done |
| Provenance of the template pin's image before a release | kept: `.github/scripts/provenance-pin.sh` (ci.yml `provenance-pin`) checks `TEMPLATE_POSITRON_IMAGE` (`test/helpers/versions.bash`, the template pin's published Positron build) as hosts do: trust root by `server/refresh-trust-root.sh`, the proof by the extension's `provenanceProof` (`provenance-proof.mts` in the Node container), then `provenance_verify` with `requireProvenance` in an Ubuntu container without network, with the runner's `gh`; `release.yml` publishes only after it passed | `ctl-checks.yml`, `ctl/test/provenance-pin.sh` | R83 | done |

`release.yml` (R28), changed from positron-remote's `extension.yml`:

- On a push to main, first decides whether there is anything to release (`release-needed.sh`: `server/`,
  `container/`, `client/` or `extension/` changed since the newest release tag merged into main, or no release yet);
  started by hand, it always releases. Runs CI (`ci.yml` as a reusable workflow, with the `provenance-pin` job) first,
  then builds from the same commit. Version
  `<major.minor of extension/package.json>.<run number>` (`.github/scripts/release-version.sh`, tested in CI; a
  package version or run number outside the release version format stops the release before anything is built); tag
  `fnkcsh-projects-v<version>` on this repository.
- Assets (`.github/scripts/build-release.sh`): `fnkc-ctl-sh-server.tar.gz` (`server/` and `container/` at the top
  level, as committed, exec bits kept, owner 0, sorted, mtime of the commit, so the same commit gives the same bytes;
  `server/VERSION` stamped to the version, which `ping` and the journal's `ctl` field report; only names
  `server/install.sh` accepts, no links), `fnkc` (executable `client/fnkc` with the release version stamped),
  `fnkcsh-projects.vsix` (package version stamped),
  `fnkcsh-projects-compat.json` (`{"protocol": …, "capabilities": […]}`: the extension's `PROTOCOL_VERSION` and
  `CAPABILITIES` from `protocol.ts`, compared by the extension with each server's `ping`), `<asset>.sha256` and
  `SHA256SUMS`. Each of the four assets gets a build provenance attestation
  (`gh attestation verify <file> --repo fnkc-stats/positron-remote-sh`).
- Notes: whether `server/` or `container/` changed since the previous release tag, the extension's requirements, and
  confirmation that the staged server is compatible with both clients.
- Publishing (`.github/scripts/publish-release.sh`): only if main is still at the built commit (a push run that main
  has passed ends with a notice, the newer push's run releases); a draft first, every
  file uploaded, downloaded back and compared with the build (`verify-release.sh`), retried; a draft left by a failed
  run is completed by the next run, a published release is never changed. It becomes the latest release only if its
  version is newer than the current latest.
