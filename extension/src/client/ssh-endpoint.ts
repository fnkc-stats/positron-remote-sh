// Where this computer's OpenSSH really connects for a target and which known_hosts files it checks (`ssh -G`, the
// effective configuration). Check Setup and Open both use it for Gitea: Check Setup's ssh -T follows ~/.ssh/config,
// while git in the project container has none of it and uses the address in gitRemotes as it is.
import { existsSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { run } from '../exec.ts';
import type { SshTarget } from './ssh.ts';

export interface SshEndpoint {
  /** HostName ssh connects to (the target's host unless ~/.ssh/config changes it), lowercase as ssh uses it. */
  host: string;
  port: string;
  hostKeyAlias?: string;
  /** ProxyJump / ProxyCommand ssh -G reports (the command itself is not kept); git in the container cannot use them. */
  proxy?: 'ProxyJump' | 'ProxyCommand';
  /** UserKnownHostsFile and GlobalKnownHostsFile as ssh -G prints them; empty when ssh -G gave no answer. */
  userKnownHosts: string[];
  globalKnownHosts: string[];
}

const targetHost = (t: SshTarget) => t.dest.split('@').pop()!.toLowerCase();

/** The effective endpoint of `t`; without an answer from ssh -G, the target as written and no files. */
export async function resolveSshEndpoint(t: SshTarget, signal?: AbortSignal): Promise<SshEndpoint> {
  let out = '';
  try {
    const r = await run('ssh', ['-G', ...(t.port ? ['-p', t.port] : []), t.dest], { timeoutMs: 15_000, signal });
    if (r.code === 0) out = r.stdout;
  } catch { /* ssh is missing or did not answer: the defaults below */ }
  const opt = (k: string) => new RegExp(`^${k} (.+)$`, 'm').exec(out)?.[1].trim();
  const list = (k: string) => opt(k)?.split(/\s+/).filter(Boolean) ?? [];
  const host = opt('hostname');
  const port = opt('port');
  const alias = opt('hostkeyalias');
  const jump = opt('proxyjump');
  const command = opt('proxycommand');
  return {
    host: host && /^[A-Za-z0-9][A-Za-z0-9.:_-]*$/.test(host) ? host.toLowerCase() : targetHost(t),
    port: port && /^\d{1,5}$/.test(port) ? port : (t.port ?? '22'),
    ...(alias && alias !== 'none' ? { hostKeyAlias: alias } : {}),
    ...(jump && jump !== 'none' ? { proxy: 'ProxyJump' as const }
      : command && command !== 'none' ? { proxy: 'ProxyCommand' as const } : {}),
    userKnownHosts: list('userknownhostsfile'),
    globalKnownHosts: list('globalknownhostsfile'),
  };
}

/** The name of a host key entry: `host` on port 22, `[host]:port` otherwise. */
const entryName = (host: string, port: string | undefined) => (port && port !== '22' ? `[${host}]:${port}` : host);

/** The known_hosts entry ssh on this computer checks for the endpoint. */
export const endpointKeyName = (e: SshEndpoint) => e.hostKeyAlias ?? entryName(e.host, e.port);

/** The known_hosts entry a container's ssh (no ~/.ssh/config of this computer) checks for the target. */
export const targetKeyName = (t: SshTarget) => entryName(targetHost(t), t.port);

/**
 * Settings of this computer's ssh config that git in the container cannot follow: it connects to the target as
 * written, so a HostName or Port that differs sends it elsewhere. HostKeyAlias and UserKnownHostsFile are carried
 * (Open copies the key from where ssh keeps it, under the name the container looks up).
 */
export function uncarried(t: SshTarget, e: SshEndpoint): string[] {
  return [
    ...(e.host !== targetHost(t) ? [`HostName ${e.host}`] : []),
    ...(e.port !== (t.port ?? '22') ? [`Port ${e.port}`] : []),
  ];
}

/** The files ssh checks, expanded (`~`, `%d`) and existing, then `sshDir`/known_hosts (Open's place before ssh -G). */
export function knownHostsFiles(e: SshEndpoint, sshDir: string): string[] {
  const home = homedir();
  const files = [...e.userKnownHosts, ...e.globalKnownHosts]
    .filter((f) => f !== 'none')
    .map((f) => f.replace(/^~(?=[/\\]|$)/, home).replace(/%d/g, home))
    .filter((f) => !f.includes('%'));
  files.push(join(sshDir, 'known_hosts'));
  return [...new Set(files)].filter((f) => existsSync(f));
}

const MARKER = /^@(cert-authority|revoked)$/;
const KEY_TYPE = /^[A-Za-z0-9@._-]+$/;
const KEY_DATA = /^[A-Za-z0-9+/]+={0,3}$/;

/**
 * The host keys this computer trusts for the endpoint (ssh-keygen -F in each file ssh checks, hashed entries too),
 * as known_hosts lines under `name`; empty when there are none.
 */
export async function trustedKeys(e: SshEndpoint, files: string[], name: string, signal?: AbortSignal): Promise<string> {
  const lookup = endpointKeyName(e);
  const lines: string[] = [];
  for (const file of files) {
    const r = await run('ssh-keygen', ['-F', lookup, '-f', file], { signal });
    if (r.code !== 0) continue;
    for (const line of r.stdout.split('\n')) {
      const f = line.trim().split(/\s+/);
      if (!f[0] || f[0].startsWith('#')) continue;
      const marker = MARKER.test(f[0]) ? `${f.shift()} ` : '';
      const [, type, key] = f;
      if (type && key && KEY_TYPE.test(type) && KEY_DATA.test(key)) lines.push(`${marker}${name} ${type} ${key}`);
    }
  }
  return lines.length ? `${[...new Set(lines)].join('\n')}\n` : '';
}

/**
 * The Gitea host keys for the project container's known_hosts, from where ssh on this computer keeps them and under
 * the name git in the container looks up. Throws when ~/.ssh/config changes the endpoint or no key is trusted.
 */
export async function containerGitKeys(t: SshTarget, sshDir: string, signal?: AbortSignal): Promise<string> {
  const e = await resolveSshEndpoint(t, signal);
  const moved = uncarried(t, e);
  if (moved.length) {
    throw new Error(`your ssh config sends ssh for ${targetKeyName(t)} elsewhere (${moved.join(', ')}), which git in the`
      + ' project container cannot follow: run Check Setup and set gitRemotes to the address ssh connects to');
  }
  const keys = await trustedKeys(e, knownHostsFiles(e, sshDir), targetKeyName(t), signal);
  if (!keys) throw new Error(`verify and trust the Gitea host key for ${endpointKeyName(e)} on this computer first`);
  return keys;
}
