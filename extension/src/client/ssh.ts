import { chmodSync, existsSync, mkdirSync, readdirSync, readFileSync, realpathSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { CONTAINER_USER, legacySshAlias } from '../layout.ts';
import { withLock } from '../lock.ts';
import { checkProject, checkSshKey } from '../validate.ts';

export interface SshTarget { dest: string; port?: string }
export function parseSshTarget(s: string): SshTarget {
  const m = /^(?:ssh:\/\/)?([A-Za-z0-9._-]+@)?([A-Za-z0-9][A-Za-z0-9.-]*)(?::(\d+))?\/?$/.exec(s.trim());
  if (!m || (m[3] && (Number(m[3]) < 1 || Number(m[3]) > 65535))) throw new Error(`invalid SSH address: '${s}'`);
  return { dest: `${m[1] ?? ''}${m[2]}`, port: m[3] };
}
export const jumpOf = (t: SshTarget) => t.port ? `${t.dest}:${t.port}` : t.dest;

export interface ContainerSsh {
  port: number;
  jump?: SshTarget;
  identity?: string;
  project: string;
  alias: string;
  knownHosts: string;
  hostKey: string;
}

function configPath(value: string): string {
  if (/[\r\n"%]/.test(value)) throw new Error('unsupported characters in SSH path');
  return `"${value.replace(/\\/g, '/')}"`;
}
/** One word of a ProxyCommand for the shell ssh runs it with: cmd.exe on Windows, sh elsewhere. */
function shellWord(value: string, platform: NodeJS.Platform): string {
  if (/[\r\n%]/.test(value)) throw new Error('unsupported characters in proxy command');
  if (platform === 'win32') {
    if (/["!^&|<>]/.test(value)) throw new Error('unsupported Windows proxy argument');
    return `"${value}"`;
  }
  return `'${value.replace(/'/g, `'"'"'`)}'`;
}

/** This SSH connection has no forwarding privileges; only the broker can select a destination. */
export function proxyCommand(c: ContainerSsh, platform: NodeJS.Platform = process.platform): string | undefined {
  if (!c.jump) return undefined;
  checkProject(c.project);
  return ['ssh', '-T', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes', '-o', 'ConnectTimeout=10',
    ...(c.identity ? ['-i', c.identity, '-o', 'IdentitiesOnly=yes'] : []),
    ...(c.jump.port ? ['-p', c.jump.port] : []), c.jump.dest,
    'fnkc-ctl', 'agent', 'connect', c.project].map((w) => shellWord(w, platform)).join(' ');
}

export function containerSshArgs(c: ContainerSsh, timeout = 10): string[] {
  const proxy = proxyCommand(c);
  return ['-o', 'BatchMode=yes', '-o', `ConnectTimeout=${timeout}`, '-o', 'StrictHostKeyChecking=yes',
    '-o', `UserKnownHostsFile=${configPath(c.knownHosts)}`, '-o', `HostKeyAlias=${c.alias}`,
    '-p', String(c.port), ...(c.identity ? ['-i', c.identity, '-o', 'IdentitiesOnly=yes'] : []),
    ...(proxy ? ['-o', `ProxyCommand=${proxy}`] : NO_PROXY.flatMap((o) => ['-o', o.replace(' ', '=')])), `${CONTAINER_USER}@127.0.0.1`];
}

/**
 * A container on this computer is reached directly. fnkc-ctl's own ssh calls say so explicitly, so a ProxyJump or
 * ProxyCommand the user has for all hosts ("Host *", e.g. a company bastion) does not route 127.0.0.1 elsewhere.
 * Not in the ~/.ssh/fnkcsh entries: Positron's Remote SSH (open-remote-ssh) reads its config itself and takes "none"
 * literally, as a jump host or a command named none (getaddrinfo ENOTFOUND none).
 */
const NO_PROXY = ['ProxyCommand none', 'ProxyJump none'];

export function sshConfigEntry(project: string, hostName: string, c: ContainerSsh): string {
  const proxy = proxyCommand(c);
  return [`# Written by fnkc-ctl: project ${project} on host '${hostName}'`,
    `Host ${c.alias}`, '  HostName 127.0.0.1', `  Port ${c.port}`, `  User ${CONTAINER_USER}`,
    ...(c.identity ? [`  IdentityFile ${configPath(c.identity)}`, '  IdentitiesOnly yes'] : []),
    '  ForwardAgent no', ...(proxy ? [`  ProxyCommand ${proxy}`] : []),
    '  StrictHostKeyChecking yes', `  UserKnownHostsFile ${configPath(c.knownHosts)}`, `  HostKeyAlias ${c.alias}`,
    '  ServerAliveInterval 30', '  ServerAliveCountMax 3'].join('\n') + '\n';
}

/**
 * Our project entries in ~/.ssh: a directory of our own, apart from positron-remote's ~/.ssh/fnkc, so both
 * extensions can be installed side by side (plan.md decisions 4, 7).
 */
export const SSH_ENTRY_DIR = 'fnkcsh';

/** The comment above our Include line in ~/.ssh/config: what it is for and how to take it out again. */
export const INCLUDE_MARKER = '# Added by FNKC Projects SH: connections to project containers (~/.ssh/fnkcsh). ' +
  'To remove: "FNKC Projects SH: Remove SSH Configuration"';
const INCLUDE = 'Include fnkcsh/*.conf';

/**
 * Replaces a file in one step. A symlinked file (stow, chezmoi, yadm, home-manager) stays a link: the file it points to
 * is replaced, keeping its mode; a new file is private.
 */
function writeAtomic(file: string, text: string) {
  let target = file;
  let mode = 0o600;
  try {
    target = realpathSync(file);
    mode = statSync(target).mode & 0o777;
  } catch { /* a new file */ }
  const tmp = `${target}.${process.pid}.tmp`;
  try {
    writeFileSync(tmp, text, { mode });
    chmodSync(tmp, mode);
    renameSync(tmp, target);
  } catch (e) {
    rmSync(tmp, { force: true });
    throw e;
  }
}

/** Whether ~/.ssh/config includes our entries: before its first Host or Match block, where Include applies to all. */
export function sshIncludePresent(sshDir: string): boolean {
  const main = join(sshDir, 'config');
  const text = existsSync(main) ? readFileSync(main, 'utf8') : '';
  return new RegExp(`^${INCLUDE.replace(/[*.]/g, '\\$&')}$`, 'm').test(text.split(/^(Host|Match)\s/im)[0]);
}

/** Adds the Include line with its comment at the top of ~/.ssh/config; returns what it did, or undefined if nothing. */
export function addSshInclude(sshDir: string): string | undefined {
  const main = join(sshDir, 'config');
  const text = existsSync(main) ? readFileSync(main, 'utf8') : '';
  if (sshIncludePresent(sshDir)) {
    // An Include written by an earlier version, without the comment that says what it is
    if (text.includes(INCLUDE_MARKER)) return undefined;
    writeAtomic(main, text.replace(new RegExp(`^${INCLUDE.replace(/[*.]/g, '\\$&')}$`, 'm'), `${INCLUDE_MARKER}\n${INCLUDE}`));
    return undefined;
  }
  mkdirSync(sshDir, { recursive: true, mode: 0o700 });
  writeAtomic(main, `${INCLUDE_MARKER}\n${INCLUDE}\n\n${text}`);
  return 'added one Include line for project containers to ~/.ssh/config';
}

/**
 * Takes everything FNKC Projects SH wrote out of ~/.ssh: the Include line with its comment, and ~/.ssh/fnkcsh. The next
 * Open sets it up again. Returns what it removed. Under the SSH entries lock: an Open writing meanwhile finishes first.
 */
export function removeSshSetup(sshDir: string, cacheDir: string): Promise<string[]> {
  return withSshEntries(cacheDir, () => removeSshSetupLocked(sshDir));
}

function removeSshSetupLocked(sshDir: string): string[] {
  const done: string[] = [];
  const main = join(sshDir, 'config');
  if (existsSync(main)) {
    const text = readFileSync(main, 'utf8');
    const kept = text.split('\n').filter((l) => l !== INCLUDE_MARKER && l.trim() !== INCLUDE).join('\n').replace(/^\n+/, '');
    if (kept !== text) { writeAtomic(main, kept); done.push(`the Include line in ${main}`); }
  }
  const dir = join(sshDir, SSH_ENTRY_DIR);
  if (existsSync(dir)) {
    const n = readdirSync(dir).filter((f) => f.endsWith('.conf')).length;
    rmSync(dir, { recursive: true, force: true });
    done.push(`${dir} (${n} project connection${n === 1 ? '' : 's'})`);
  }
  return done;
}

/** Writes the project's SSH entry; the Include line only if `include` (the caller asked the user, or it is there). */
export function writeSshConfig(sshDir: string, project: string, hostName: string, c: ContainerSsh, include = true): string | undefined {
  const dir = join(sshDir, SSH_ENTRY_DIR);
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const alias = c.alias;
  if (!/^[A-Za-z0-9_.-]+$/.test(alias)) throw new Error(`invalid SSH host name: '${alias}'`);
  // Another project on another host can come out with the same name ("local-x" on the server, "x" on this computer)
  const other = connectionOfAlias(sshDir, alias);
  if (other && (other.project !== project || other.host !== hostName)) {
    throw new Error(`the SSH host name ${alias} is already used by project ${other.project} on '${other.host}': ` +
      `stop it, or remove ~/.ssh/fnkcsh/${alias}.conf and ${alias}.json if it is no longer used`);
  }
  writeAtomic(c.knownHosts, `${alias} ${checkSshKey(c.hostKey).split(' ').slice(0, 2).join(' ')}\n`);
  writeAtomic(join(dir, `${alias}.conf`), sshConfigEntry(project, hostName, c));
  writeAtomic(join(dir, `${alias}.json`), JSON.stringify({ project, host: hostName, alias }));
  // The same project and host under the name of older versions: no second entry in the Remote Explorer. Only if its
  // metadata says so: that name can also be another project's current alias ("fnkc-team--study" on the team server)
  const legacy = legacySshAlias(project, hostName);
  if (legacy !== alias) removeOwnSshConfig(sshDir, legacy, project, hostName);
  return include ? addSshInclude(sshDir) : undefined;
}

/**
 * One lock for this computer's SSH entries: an ownership check and the write or removal it allows happen together,
 * so a Delete of one project never removes the entry another project's Open has just written under the same name.
 * Open (writeSshConfig), Delete (removeProjectSshEntries), the listing's prune (pruneSshConfig) and Remove SSH
 * Configuration (removeSshSetup) take it.
 */
export function withSshEntries<T>(cacheDir: string, work: () => T | Promise<T>): Promise<T> {
  return withLock(join(cacheDir, 'locks', 'ssh-entries'), async () => work());
}

/**
 * Removes the entry `alias` only if its metadata names exactly this project and host: a name can also be another
 * project's (a legacy alias equals a current one, "local-x" here equals "x" on another host). Call under withSshEntries.
 */
export function removeOwnSshConfig(sshDir: string, alias: string, project: string, hostName: string): boolean {
  const owner = connectionOfAlias(sshDir, alias);
  if (owner?.project !== project || owner.host !== hostName) return false;
  removeSshConfig(sshDir, alias);
  return true;
}

/** Delete Project on this computer: the project's entries under its current and legacy names, if they are its own. */
export function removeProjectSshEntries(sshDir: string, cacheDir: string, project: string, hostName: string, aliases: string[]): Promise<void> {
  return withSshEntries(cacheDir, () => { for (const a of new Set(aliases)) removeOwnSshConfig(sshDir, a, project, hostName); });
}

/** Removes one project's entry (its .conf, .json and .known_hosts): Remote SSH no longer lists it. */
export function removeSshConfig(sshDir: string, alias: string): void {
  if (!/^[A-Za-z0-9_.-]+$/.test(alias)) return;
  for (const ext of ['conf', 'json', 'known_hosts']) rmSync(join(sshDir, SSH_ENTRY_DIR, `${alias}.${ext}`), { force: true });
}

/**
 * Removes the entries of `host` whose project has no container there any more (`projects`: the host's containers,
 * as a listing that started at `listedAt` found them), so Remote SSH does not offer connections that cannot work.
 * Only entries written before the listing started: an Open meanwhile has its container, the listing may not. Under the
 * SSH entries lock, so the ownership and age checks see an Open's entry once it is complete, never half-written.
 */
export function pruneSshConfig(sshDir: string, cacheDir: string, host: string, projects: Set<string>, listedAt: number): Promise<string[]> {
  return withSshEntries(cacheDir, () => pruneSshConfigLocked(sshDir, host, projects, listedAt));
}

function pruneSshConfigLocked(sshDir: string, host: string, projects: Set<string>, listedAt: number): string[] {
  const dir = join(sshDir, SSH_ENTRY_DIR);
  let files: string[];
  try { files = readdirSync(dir); } catch { return []; }
  const pruned: string[] = [];
  for (const f of files.filter((x) => x.endsWith('.json'))) {
    const alias = f.slice(0, -'.json'.length);
    const v = connectionOfAlias(sshDir, alias);
    if (!v || v.host !== host || projects.has(v.project)) continue;
    try { if (statSync(join(dir, `${alias}.conf`)).mtimeMs >= listedAt - 60_000) continue; } catch { /* no .conf: remove the rest */ }
    removeSshConfig(sshDir, alias);
    pruned.push(v.project);
  }
  return pruned;
}

/** Window identity is immutable: look up its full alias, never a project-global last-host pointer. */
export function connectionOfAlias(sshDir: string, alias: string): { project: string; host: string } | undefined {
  if (!/^[A-Za-z0-9_.-]+$/.test(alias)) return undefined;
  try {
    const v = JSON.parse(readFileSync(join(sshDir, SSH_ENTRY_DIR, `${alias}.json`), 'utf8')) as { project: string; host: string; alias?: string };
    checkProject(v.project);
    if ((v.alias ?? legacySshAlias(v.project, v.host)) !== alias) return undefined;
    return { project: v.project, host: v.host };
  } catch { return undefined; }
}

export function gitSshTarget(remote: string): SshTarget | undefined {
  const url = /^ssh:\/\/([^/]+)/.exec(remote);
  if (url) { try { return parseSshTarget(url[1]); } catch { return undefined; } }
  const scp = /^([^@/\s]+@[^:/\s]+):/.exec(remote);
  return scp ? parseSshTarget(scp[1]) : undefined;
}
