// Open copies the Gitea host keys into the project container (client/ssh-endpoint.ts containerGitKeys): from where
// ssh on this computer keeps them (ssh -G: UserKnownHostsFile, HostKeyAlias, hashed entries), under the name git in
// the container looks up, and never when ~/.ssh/config sends ssh elsewhere. ssh is a stub; ssh-keygen is the real one.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, test } from 'node:test';
import { containerGitKeys } from '../src/client/ssh-endpoint.ts';

const keygen = (() => {
  try { return execFileSync('sh', ['-c', 'command -v ssh-keygen'], { encoding: 'utf8' }).trim(); } catch { return ''; }
})();
const skip = process.platform === 'win32' ? 'stub tools are shell scripts'
  : !keygen ? 'ssh-keygen is not installed' : undefined;
const root = mkdtempSync(join(tmpdir(), 'fnkc-gitkeys-'));
const PATH = process.env.PATH;
const HOME = process.env.HOME;
const T = { dest: 'git@gitea.test', port: '2221' };
let n = 0;

after(() => {
  process.env.PATH = PATH;
  process.env.HOME = HOME;
  rmSync(root, { recursive: true, force: true });
});

/** A computer whose `ssh -G` prints `config`; returns its folders and a fresh host key ("type data"). */
function computer(config: string) {
  const dir = join(root, String(n++));
  const bin = join(dir, 'bin');
  const home = join(dir, 'home');
  mkdirSync(bin, { recursive: true });
  mkdirSync(join(home, '.ssh'), { recursive: true });
  writeFileSync(join(bin, 'ssh'), `#!/bin/sh\n[ "$1" = -G ] || exit 255\nprintf '%s\\n' '${config}'\n`);
  chmodSync(join(bin, 'ssh'), 0o755);
  symlinkSync(keygen, join(bin, 'ssh-keygen'));
  execFileSync(keygen, ['-q', '-t', 'ed25519', '-N', '', '-f', join(dir, 'hostkey')]);
  const key = readFileSync(join(dir, 'hostkey.pub'), 'utf8').trim().split(' ').slice(0, 2).join(' ');
  process.env.PATH = bin;
  process.env.HOME = home;
  return { dir, home, sshDir: join(home, '.ssh'), key };
}

test('the key in ~/.ssh/known_hosts is copied under the name the container looks up', { skip }, async () => {
  const { sshDir, key } = computer('hostname gitea.test\nport 2221\nuserknownhostsfile ~/.ssh/known_hosts ~/.ssh/known_hosts2');
  writeFileSync(join(sshDir, 'known_hosts'), `other.test ${key}\n[gitea.test]:2221 ${key}\n`);
  assert.equal(await containerGitKeys(T, sshDir), `[gitea.test]:2221 ${key}\n`);
});

test('a custom UserKnownHostsFile with a hashed entry is read where ssh reads it', { skip }, async () => {
  const { dir, sshDir, key } = computer('');
  const file = join(dir, 'team_known_hosts');
  writeFileSync(join(dir, 'bin', 'ssh'), `#!/bin/sh\nprintf 'hostname gitea.test\\nport 2221\\nuserknownhostsfile ${file}\\n'\n`);
  writeFileSync(file, `[gitea.test]:2221 ${key}\n`);
  execFileSync(keygen, ['-q', '-H', '-f', file]);
  assert.doesNotMatch(readFileSync(file, 'utf8'), /gitea\.test/, 'the entry is hashed');
  assert.equal(await containerGitKeys(T, sshDir), `[gitea.test]:2221 ${key}\n`);
});

test('a HostKeyAlias entry is copied under the address in gitRemotes', { skip }, async () => {
  const { sshDir, key } = computer('hostname gitea.test\nport 22\nhostkeyalias gitea-key\nuserknownhostsfile ~/.ssh/known_hosts');
  writeFileSync(join(sshDir, 'known_hosts'), `gitea-key ${key}\n`);
  assert.equal(await containerGitKeys({ dest: 'git@gitea.test' }, sshDir), `gitea.test ${key}\n`);
});

test('a Host alias that changes HostName or Port fails Open before anything is copied', { skip }, async () => {
  const { sshDir, key } = computer('hostname 10.0.0.5\nport 2222\nuserknownhostsfile ~/.ssh/known_hosts');
  writeFileSync(join(sshDir, 'known_hosts'), `[10.0.0.5]:2222 ${key}\n`);
  await assert.rejects(containerGitKeys({ dest: 'git@gitea' }, sshDir), /sends ssh for gitea elsewhere \(HostName 10\.0\.0\.5, Port 2222\).*Check Setup/);
});

test('no trusted key, or no answer from ssh -G and none in ~/.ssh/known_hosts: Open asks to trust it first', { skip }, async () => {
  const { dir, sshDir, key } = computer('hostname gitea.test\nport 2221\nuserknownhostsfile ~/.ssh/known_hosts');
  writeFileSync(join(sshDir, 'known_hosts'), `[gitea.test]:2222 ${key}\n`);
  await assert.rejects(containerGitKeys(T, sshDir), /verify and trust the Gitea host key for \[gitea\.test\]:2221/);
  // ssh -G fails: the target as written, in ~/.ssh/known_hosts
  writeFileSync(join(dir, 'bin', 'ssh'), '#!/bin/sh\nexit 255\n');
  await assert.rejects(containerGitKeys(T, sshDir), /\[gitea\.test\]:2221 on this computer first/);
  writeFileSync(join(sshDir, 'known_hosts'), `[gitea.test]:2221 ${key}\n`);
  assert.equal(await containerGitKeys(T, sshDir), `[gitea.test]:2221 ${key}\n`);
});
