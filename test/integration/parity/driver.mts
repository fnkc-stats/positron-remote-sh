// Parity driver (test/integration/parity.sh): the extension's own SshTransport, unchanged, against the bash server
// over real SSH. Runs with Node's type stripping (Node >= 22.18, no build step and no npm install) in a node container.
// Each reply is checked against its interface in extension/src/protocol.ts, field for field (docs/spec.md «Requests»:
// names, optionality, types; optional fields are left out, never null; no fields the interface does not have), and
// against the outcome positron-remote gives for the same sequence. Exit status 1 on the first mismatch.
import { CodedError } from '../../../extension/src/errors.ts';
import type { Logger } from '../../../extension/src/log.ts';
import { CAPABILITIES, OPTIONAL_CAPABILITIES } from '../../../extension/src/protocol.ts';
import type { ClientConfig, HostConfig } from '../../../extension/src/client/config.ts';
import { SshTransport } from '../../../extension/src/client/transport.ts';

function env(name: string): string {
  const v = process.env[name];
  if (!v) throw new Error(`${name} is not set`);
  return v;
}

const project = env('PARITY_PROJECT');
const repository = env('PARITY_REPOSITORY');
const otherRepository = env('PARITY_OTHER_REPOSITORY');
const image = env('PARITY_IMAGE');
const variant = env('PARITY_VARIANT');
const revision = env('PARITY_REVISION');
const user = env('PARITY_USER');

// --- shapes (extension/src/protocol.ts) ----------------------------------------------------------------------

type Kind = 'string' | 'number' | 'boolean' | 'string[]' | Shape | [Shape];
interface Field { kind: Kind; optional?: boolean }
type Shape = Record<string, Field>;
const req = (kind: Kind): Field => ({ kind });
const opt = (kind: Kind): Field => ({ kind, optional: true });

const PING: Shape = {
  version: req('string'), protocol: opt('number'), minProtocol: opt('number'), capabilities: opt('string[]'),
  user: req('string'), requiresProvenance: opt('boolean'), trustRootRefreshed: opt('string'),
};
const CONTAINER_INFO: Shape = {
  project: req('string'), repository: opt('string'), container: req('string'), running: req('boolean'),
  state: req('string'), image: req('string'), sshPort: opt('number'), memory: opt('string'),
  noWindowSince: opt('string'), stopsAt: opt('string'), busy: opt('boolean'), notice: opt('boolean'),
};
const START_RESULT: Shape = {
  container: req('string'), sshPort: req('number'), created: req('boolean'), image: req('string'),
  pinnedImage: opt('string'), revision: req('string'), hostKey: req('string'), updatePending: opt('boolean'),
};
const CHECKOUT_STATE: Shape = {
  container: opt({ repository: opt('string'), running: req('boolean') }), checkout: req('string'),
  repository: opt('string'), revision: opt('string'), image: opt('string'), reason: opt('string'),
};
const STOP_RESULT: Shape = { stopped: req('boolean'), outcome: opt('string'), otherRepository: opt('string') };
const BUSY_PROCESS: Shape = { pid: req('number'), cpu: req('number'), what: req('string') };
const REMOVAL_GIT: Shape = {
  missing: opt('boolean'), error: opt('string'), branch: opt('string'), noRemoteRefs: opt('boolean'),
  unpushedCount: req('number'), unpushed: req('string[]'), stashes: req('string[]'), tags: opt('string[]'),
  changed: req([{ code: req('string'), path: req('string') }]), untracked: req('string[]'), ignored: req('string[]'),
  regenerable: req('string[]'), auxiliary: req('string[]'), topLevel: opt('string[]'),
};
const REMOVAL_CHECK: Shape = {
  project: req('string'), container: opt('string'),
  volumes: req([{ name: req('string'), kib: opt('number'), holds: req('string') }]), network: opt('string'),
  git: opt(REMOVAL_GIT), outside: req('string[]'), fingerprint: req('string'),
};

/** The mismatches between `v` and `shape`, as "path: why". */
function mismatches(v: unknown, shape: Shape, path: string): string[] {
  if (typeof v !== 'object' || v === null || Array.isArray(v)) return [`${path}: not an object`];
  const o = v as Record<string, unknown>;
  const out: string[] = [];
  for (const k of Object.keys(o)) if (!(k in shape)) out.push(`${path}.${k}: not in the interface`);
  for (const [k, f] of Object.entries(shape)) {
    if (!(k in o)) {
      if (!f.optional) out.push(`${path}.${k}: missing`);
      continue;
    }
    out.push(...kindMismatches(o[k], f.kind, `${path}.${k}`));
  }
  return out;
}

function kindMismatches(v: unknown, kind: Kind, path: string): string[] {
  if (v === null) return [`${path}: null (optional fields are left out)`];
  if (kind === 'string[]') {
    if (!Array.isArray(v)) return [`${path}: not an array`];
    return v.flatMap((x, i) => (typeof x === 'string' ? [] : [`${path}[${i}]: not a string`]));
  }
  if (Array.isArray(kind)) {
    if (!Array.isArray(v)) return [`${path}: not an array`];
    return v.flatMap((x, i) => mismatches(x, kind[0], `${path}[${i}]`));
  }
  if (typeof kind === 'object') return mismatches(v, kind, path);
  if (kind === 'number') return typeof v === 'number' && Number.isFinite(v) ? [] : [`${path}: not a number`];
  return typeof v === kind ? [] : [`${path}: not a ${kind}`];
}

// --- checks ----------------------------------------------------------------------------------------------------

let failures = 0;
function check(what: string, ok: boolean, detail?: unknown): void {
  if (ok) {
    console.log(`ok: ${what}`);
    return;
  }
  failures++;
  console.log(`FAIL: ${what}${detail === undefined ? '' : `: ${JSON.stringify(detail)}`}`);
}
function shape(what: string, v: unknown, s: Shape | [Shape]): void {
  const m = Array.isArray(s) ? kindMismatches(v, s, what) : mismatches(v, s, what);
  check(`${what} has the interface's shape`, m.length === 0, m.length ? m : undefined);
}
async function refused(what: string, call: () => Promise<unknown>, message: RegExp): Promise<void> {
  try {
    const r = await call();
    check(`${what} is refused`, false, r);
  } catch (e) {
    const msg = e instanceof Error ? e.message : String(e);
    // Codes are what clients act on (docs/spec.md «Error codes»); these refusals carry none.
    check(`${what} is refused without a code (${msg})`, message.test(msg) && !(e instanceof CodedError), msg);
  }
}

const ISO = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{3})?Z$/;
const HEX64 = /^[0-9a-f]{64}$/;

const log: Logger = {
  info: (m) => console.log(`  info: ${m}`),
  warn: (m) => console.log(`  warn: ${m}`),
};
const host: HostConfig = { name: 'parity', ssh: env('PARITY_SSH') };
const cfg = {
  hosts: [host], gitRemotes: [], sshKey: env('PARITY_SSH_KEY'), decryptionHosts: [], envRepository: '',
  templateRepository: '', local: {}, engine: { localEngine: 'auto', wslDistro: 'fnkc' },
  cacheDir: '/tmp/parity-cache', sshDir: '/tmp/parity-ssh', imageCacheLimit: 0,
} as unknown as ClientConfig;
const t = new SshTransport(host, cfg, log);

// 1. ping: compatible (requireCompatible in ping), every capability advertised, the enrolled user
const p = await t.ping();
shape('ping', p, PING);
check('ping: protocol 1, minProtocol 1', p.protocol === 1 && p.minProtocol === 1, p);
const missing = [...CAPABILITIES, ...OPTIONAL_CAPABILITIES].filter((c) => !p.capabilities?.includes(c));
check('ping: all required and optional capabilities', missing.length === 0, missing);
check('ping: user', p.user === user, p.user);
check('ping: requiresProvenance false (agent.json), no trustRootRefreshed',
  p.requiresProvenance === false && p.trustRootRefreshed === undefined, p);

// 2. nothing yet
const list0 = await t.list();
shape('list (empty)', list0, [CONTAINER_INFO]);
check('list: no projects', list0.length === 0, list0);
const co0 = await t.checkout(project);
shape('checkout (none)', co0, CHECKOUT_STATE);
check('checkout: no container, no checkout', JSON.stringify(co0) === '{"checkout":"none"}', co0);
const busy0 = await t.busy(project);
check('busy: [] when not running', Array.isArray(busy0) && busy0.length === 0, busy0);
const stop0 = await t.stop(project);
shape('stop (absent)', stop0, STOP_RESULT);
check('stop: outcome absent', stop0.stopped === false && stop0.outcome === 'absent', stop0);
await refused('keep of a project that does not run', () => t.keep(project), /is not running/);

// 3. start with the Positron image built on the pinned environment, as Open sends it
const startReq = {
  project, repository, revision, image, positronImage: { image: variant },
  positron: { version: env('PARITY_POSITRON_VERSION'), commit: env('PARITY_POSITRON_COMMIT') },
};
const s1 = await t.start(startReq);
shape('start', s1, START_RESULT);
check('start: created, sshPort 22, the variant runs, the pin is pinnedImage, the request revision',
  s1.created === true && s1.sshPort === 22 && s1.image === variant && s1.pinnedImage === image &&
  s1.revision === revision && s1.updatePending === undefined, s1);
check('start: host key', /^ssh-ed25519 [A-Za-z0-9+/]+=*( \S.*)?$/.test(s1.hostKey), s1.hostKey);
const s2 = await t.start(startReq);
shape('start again', s2, START_RESULT);
check('start again: reconnects to the same container', s2.created === false && s2.container === s1.container &&
  s2.hostKey === s1.hostKey, s2);

// 4. running
const list1 = await t.list();
shape('list (running)', list1, [CONTAINER_INFO]);
const info = list1.find((c) => c.project === project);
check('list: the project runs from the variant, for its repository',
  list1.length === 1 && info !== undefined && info.running && info.state === 'running' && info.image === variant &&
  info.repository === repository && info.container === s1.container, list1);
const co1 = await t.checkout(project);
shape('checkout (running)', co1, CHECKOUT_STATE);
check('checkout: the running container of the repository, no clone yet',
  co1.container?.running === true && co1.container.repository === repository && co1.checkout === 'none', co1);
const busy1 = await t.busy(project);
shape('busy', busy1, [BUSY_PROCESS]);
const kept = await t.keep(project);
shape('keep', kept, { until: req('string') });
const days = (Date.parse(kept.until) - Date.now()) / 86_400_000;
check('keep: until is ISO, about 3 days from now', ISO.test(kept.until) && days > 2.9 && days < 3.1, kept);
await refused('remove-check of a running project', () => t.removalCheck(project), /running|stop/i);

// 5. stop: a qualified stop of another repository leaves it running; then stop, then stop again
const other = await t.stop(project, otherRepository);
shape('stop (other repository)', other, STOP_RESULT);
check('stop: another repository is left running',
  other.stopped === false && other.outcome === 'other-repository' && other.otherRepository === repository, other);
check('list: still running after the qualified stop', (await t.list()).some((c) => c.project === project && c.running));
const stop1 = await t.stop(project, repository);
shape('stop', stop1, STOP_RESULT);
check('stop: outcome stopped', stop1.stopped === true && stop1.outcome === 'stopped', stop1);
const stop2 = await t.stop(project);
check('stop again: outcome already-stopped', stop2.stopped === true && stop2.outcome === 'already-stopped', stop2);
const busy2 = await t.busy(project);
check('busy: [] when stopped', Array.isArray(busy2) && busy2.length === 0, busy2);
await refused('keep of a stopped project', () => t.keep(project), /is not running/);
const list2 = await t.list();
check('list: stopped', list2.length === 1 && list2[0].running === false && list2[0].state === 'exited', list2);

// 6. remove-check, then remove with its fingerprint
const rc = await t.removalCheck(project);
shape('remove-check', rc, REMOVAL_CHECK);
check('remove-check: the project, its container, four volumes (with the extensions volume), its network, a fingerprint',
  rc.project === project && rc.container === s1.container && rc.volumes.length === 4 && rc.network !== undefined &&
  HEX64.test(rc.fingerprint), rc);
check('remove-check: an empty project volume has no checkout', rc.git?.missing === true, rc.git);
const rc2 = await t.removalCheck(project);
check('remove-check again: the same fingerprint', rc2.fingerprint === rc.fingerprint, [rc.fingerprint, rc2.fingerprint]);
await refused('remove with another fingerprint', () => t.remove(project, '0'.repeat(64)), /changed|fingerprint|check/i);
const removed = await t.remove(project, rc.fingerprint);
shape('remove', removed, { removed: req('string[]') });
const objects = [rc.container, ...rc.volumes.map((v) => v.name), rc.network].filter((x): x is string => !!x);
check('remove: the container, volumes and network the check named',
  objects.every((o) => removed.removed.includes(o)), { removed: removed.removed, objects });
const list3 = await t.list();
check('list: empty after remove', list3.length === 0, list3);

console.log(failures === 0 ? 'parity: all checks passed' : `parity: ${failures} check(s) failed`);
process.exit(failures === 0 ? 0 : 1);
