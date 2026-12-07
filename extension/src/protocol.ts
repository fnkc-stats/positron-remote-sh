import packageInfo from '../package.json' with { type: 'json' };
import { type ErrorCode, Incompatible } from './errors.ts';
// What the client asks the agent and what it gets back. Over SSH, a request is one JSON object on stdin
// and the reply is one JSON line on stdout; progress messages go to stderr.

export interface StartRequest {
  project: string;
  repository: string;
  revision: string;
  /** Environment image with a specific tag, from the project's container.json. */
  image: string;
  /** Version and commit of the user's Positron client; the image must contain the server of this build. */
  positron: { version: string; commit: string };
  /** Key for logging in to the container. Ignored on a server: there the key comes from the host's config. */
  sshPublicKey?: string;
  /**
   * The image to run: `image` (an R environment, see env/positron.Dockerfile) with the server of the client's
   * Positron. Its r-env.base label must be `image`, and the checkout must pin `image`; otherwise the host answers
   * with the image the checkout pins (Reply.checkoutPins), and the client looks again for that one.
   */
  positronImage?: { image: string };
  /** GitHub artifact attestation bundle for the image the host will run. */
  provenanceBundle?: string;
  /** The runnable image's top manifest or index (base64), whose sha256 is its digest: what the bundle is verified against offline. */
  provenanceSubject?: string;
  /** The client's fnkc-ctl version: only recorded in the server's journal (journal.ts). */
  client?: string;
  /**
   * Discard and retry (capability discard-replacement-v1), after the host answered ReplacementNotReady: a replacement
   * container that is running but still does not pass readiness is removed (never its volumes) and the project's
   * container is created afresh. The fnkc.recovery.* container stays for operators until a start succeeds; a ready
   * replacement is never discarded. Older hosts ignore the field (they never answer ReplacementNotReady either).
   */
  discardReplacement?: boolean;
}

export interface StartResult {
  container: string;
  /** Port of the container's sshd on the host's 127.0.0.1. */
  sshPort: number;
  /** The container was created anew (first start, or the image or key changed). */
  created: boolean;
  /** The image the container runs. */
  image: string;
  /** The checkout's container.json image, when the container runs a positronImage instead. */
  pinnedImage?: string;
  revision: string;
  hostKey: string;
  /**
   * The container runs on as it was: a new start would set it up differently (new pin, fnkc-ctl, key, limits), which
   * happens only after an explicit stop. Older clients ignore this field and connect as usual.
   */
  updatePending?: boolean;
}

/**
 * A project on a host as the checkout query (agent checkout, capability checkout-query-v1) sees it, before Open chooses
 * an image: an existing checkout's pin and revision take precedence over remote HEAD.
 */
export interface CheckoutState {
  /** The project's container, if there is one: the repository it was created for, and whether it runs. */
  container?: { repository?: string; running: boolean };
  /**
   * none: no checkout yet (no volume, an empty one, or an initialization not ready): Open starts from remote HEAD.
   * present: repository, revision and image are the checkout's. unknown: it could not be read (`reason`); the start decides.
   */
  checkout: 'none' | 'present' | 'unknown';
  repository?: string;
  revision?: string;
  /** The environment the checkout's container.json pins. */
  image?: string;
  reason?: string;
}

/** What agent stop did. `stopped` is all an older client reads: true when the project has a container (now stopped). */
/**
 * What a stop found on the host: no container of the project, a container that was not running, one it stopped, or
 * (a qualified stop) the container of another repository, left as it was.
 */
export type StopOutcome = 'absent' | 'already-stopped' | 'stopped' | 'other-repository';

export interface StopResult {
  /** The project's container exists and is not running now (also when it was already stopped); kept for older clients. */
  stopped: boolean;
  /** The finer outcome; an older host does not send it (stopOutcome derives it from the other fields). */
  outcome?: StopOutcome;
  /**
   * A qualified stop (with a repository; capability qualified-stop-v1) found the project's container created for
   * another repository, or for one it cannot tell: the container was left as it was. Its label, if any.
   */
  otherRepository?: string;
}

/** A host's StopResult as an outcome; from an older host 'stopped' also covers a container that was already stopped. */
export function stopOutcome(r: StopResult): StopOutcome {
  if (r.outcome) return r.outcome;
  if (r.stopped) return 'stopped';
  return r.otherRepository !== undefined ? 'other-repository' : 'absent';
}

export interface ContainerInfo {
  project: string;
  repository?: string;
  container: string;
  running: boolean;
  state: string;
  image: string;
  sshPort?: number;
  /** Memory in use and the container's limit, e.g. "1.4GiB / 8GiB" (running containers only). */
  memory?: string;
  /** Running on a host that stops unused containers (idleMinutes): no window since then (ISO 8601). */
  noWindowSince?: string;
  /** When it stops without a window (ISO 8601): idle, or 3 days after the last window closed while it computes. */
  stopsAt?: string;
  /** It computes (CPU, or a fnkc-projects run job). */
  busy?: boolean;
  /** Busy without a window for a day: the user's Positron offers Keep (agent keep) or Stop. */
  notice?: boolean;
  /** Running, but its memory or idle state was not read within the host's time for metrics (a slow Docker daemon). */
  metricsMissing?: boolean;
}

/** A process that is still computing in a project container (agent busy): Stop asks before it ends them. */
export interface BusyProcess {
  pid: number;
  /** Percent of one CPU core over the last two seconds. */
  cpu: number;
  /** "R console", "Python console", or the command line. */
  what: string;
}

/** An environment image on a host (agent images): what the Images panel shows under the host. */
export interface HostImage {
  /** The pins this image answers to (repository@sha256:...), as in container.json. */
  references: string[];
  /** Docker's image ID. */
  id: string;
  architecture: string;
  /** Unpacked size on the host's disk, in bytes. */
  size: number;
  created?: string;
  /** The image's r-env.* and positron.* labels (R version, Positron version, CRAN snapshot, ...). */
  labels: Record<string, string>;
  /** Project containers of all users on this host made from this image, and how many of them run. */
  containers: number;
  running: number;
  /** The asking user's own projects among them. */
  projects: string[];
}

/**
 * What deleting a stopped project (agent remove-check) would lose: the work that is not on Gitea, and the Docker
 * objects that go. Gitea is known only as the checkout last saw it (its origin/* refs after the last push or pull):
 * the container has no network for the check.
 */
export interface RemovalCheck {
  project: string;
  /** The container, if there is one (volumes can outlive it). */
  container?: string;
  /** The project's volumes with their size in KiB (when it could be measured) and what they hold. */
  volumes: { name: string; kib?: number; holds: string }[];
  network?: string;
  /** The checkout in the project volume; absent without a project volume. */
  git?: {
    /** No .git directory: every top-level entry of the project folder is lost. */
    missing?: boolean;
    /** git failed: nothing could be verified, so every top-level entry is listed in `topLevel`. */
    error?: string;
    branch?: string;
    /** The checkout has never seen Gitea's branches (no origin/* refs): all its commits count as unpushed. */
    noRemoteRefs?: boolean;
    /** Commits on local branches or HEAD that no origin/* ref contains: count, and up to 50 "<hash> <subject>". */
    unpushedCount: number;
    unpushed: string[];
    stashes: string[];
    /**
     * Local tags whose commit is on Gitea (absent from older hosts): deleted with the checkout, named for
     * information only. Tags on unpushed commits count in `unpushed` instead.
     */
    tags?: string[];
    /** Uncommitted changes to tracked files: git status' two-letter code and the path. */
    changed: { code: string; path: string }[];
    /** Files and folders git does not track (folders end in /). */
    untracked: string[];
    /** Ignored by .gitignore, so never pushed: data, results, caches. */
    ignored: string[];
    /** Ignored, but rebuilt by itself on the next Open (renv's library and similar): not counted as lost. */
    regenerable: string[];
    /** Editor, IDE and OS files (.vscode/, .positron/, .Rhistory, .DS_Store…), untracked or ignored: not counted as lost. */
    auxiliary: string[];
    /** Every entry of the project folder, when nothing else could be checked (missing or error). */
    topLevel?: string[];
  };
  /** Files and folders in the container's home outside the project folder (not on any volume), except those tools create by themselves. */
  outside: string[];
  /** Identifies this result: remove refuses if the project changed since. */
  fingerprint: string;
}

export interface PingResult {
  /** Actual installed build, independent of wire compatibility. */
  version: string;
  /** The newest protocol this host speaks. */
  protocol?: number;
  /** The oldest protocol this host still serves (absent: only `protocol`). */
  minProtocol?: number;
  capabilities?: string[];
  user: string;
  /** Whether the host refuses project starts without a valid image attestation. */
  requiresProvenance?: boolean;
  /** When the host's Sigstore trust root was last refreshed (ISO time), if it requires provenance. */
  trustRootRefreshed?: string;
}

/** The host lacks the pinned environment image: the client downloads it by digest and sends it (install-image). */
export interface ImageMissing {
  image: string;
  /** The host's architecture: the version of a multi-architecture image to send. */
  arch: 'x64' | 'arm64';
}

/** A failure's `code` says what kind it is (errors.ts); hosts from before codes send only `error`. */
export type Reply<T> = { ok: true; result: T } | { ok: false; error: string; code?: ErrorCode; imageMissing?: ImageMissing; checkoutPins?: string };

export const CTL_VERSION = packageInfo.version;
/**
 * The protocol this build speaks, and the oldest one its agent still serves. A change clients cannot ignore raises
 * PROTOCOL_VERSION; the agent keeps serving the previous one until no client of it is left, so servers are upgraded
 * first and clients follow (docs/lifecycle.md). New optional behaviour is a capability instead.
 */
export const PROTOCOL_VERSION = 1;
export const MIN_PROTOCOL = 1;
export const CAPABILITIES = ['content-removal-v1', 'explicit-snapshot-v1', 'project-locks-v1', 'resumable-init-v1', 'image-provenance-v1', 'long-running-v1'];

/** Advertised by the agent, but not required of a host: the client uses each only where the host has it. */
export const OPTIONAL_CAPABILITIES = ['checkout-query-v1', 'qualified-stop-v1', 'discard-replacement-v1'];

/** Whether a host that answered `p` serves a client of `protocol` that needs `capabilities`. */
export function serves(p: Pick<PingResult, 'protocol' | 'minProtocol' | 'capabilities'>, protocol: number, capabilities: string[]): boolean {
  if (p.protocol === undefined) return false;
  return (p.minProtocol ?? p.protocol) <= protocol && protocol <= p.protocol && capabilities.every((c) => p.capabilities?.includes(c));
}

export function requireCompatible(p: PingResult): void {
  if (serves(p, PROTOCOL_VERSION, CAPABILITIES)) return;
  const problems: string[] = [];
  if (p.protocol === undefined) {
    problems.push(`host did not advertise a protocol version, this client requires ${PROTOCOL_VERSION}`);
  } else if (!serves(p, PROTOCOL_VERSION, [])) {
    const protocol = p.minProtocol ?? p.protocol;
    const range = protocol === p.protocol ? String(protocol) : `${protocol} to ${p.protocol}`;
    problems.push(`host serves protocol ${range}, this client requires ${PROTOCOL_VERSION}`);
  }
  const missing = CAPABILITIES.filter((capability) => !p.capabilities?.includes(capability));
  if (missing.length) problems.push(`missing capabilities: ${missing.join(', ')}`);
  throw new Incompatible(
    `host runs fnkc-ctl ${p.version} with incompatible protocol/capabilities (${problems.join('; ')}); upgrade the server before using this client (${CTL_VERSION})`,
  );
}

/** "1.4GiB / 8GiB" -> "1.4 of 8 GB" */
export function shortMemory(use: string): string {
  const m = /^([\d.]+)\s*([KMG]i?B)\s*\/\s*([\d.]+)\s*([KMG]i?B)$/.exec(use);
  if (!m) return use;
  const gb = (v: string, u: string) => Number(v) / ({ K: 2 ** 20, M: 2 ** 10, G: 1 }[u[0] as 'K' | 'M' | 'G']);
  const f = (x: number) => (x >= 10 ? x.toFixed(0) : x.toFixed(1));
  return `${f(gb(m[1], m[2]))} of ${f(gb(m[3], m[4]))} GB`;
}
