import assert from 'node:assert/strict';
import { chmodSync, existsSync, lstatSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, symlinkSync, utimesSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { legacySshAlias, sshAlias } from '../src/layout.ts';
import { addSshInclude, INCLUDE_MARKER, pruneSshConfig, removeProjectSshEntries, removeSshConfig, removeSshSetup, sshIncludePresent, withSshEntries, writeSshConfig } from '../src/client/ssh.ts';

const project = 'study';

test('SSH: the Include line comes with its comment, is upgraded, and comes out again with ~/.ssh/fnkcsh', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'pctl-ssh-'));
  try {
    writeFileSync(join(dir, 'config'), 'Host mine\n  User me\n');
    assert.equal(sshIncludePresent(dir), false);
    assert.ok(addSshInclude(dir));
    assert.equal(readFileSync(join(dir, 'config'), 'utf8'), `${INCLUDE_MARKER}\nInclude fnkcsh/*.conf\n\nHost mine\n  User me\n`);
    assert.equal(addSshInclude(dir), undefined);
    // An Include from an earlier version gets the comment
    writeFileSync(join(dir, 'config'), 'Include fnkcsh/*.conf\n\nHost mine\n  User me\n');
    assert.equal(addSshInclude(dir), undefined);
    assert.ok(readFileSync(join(dir, 'config'), 'utf8').startsWith(`${INCLUDE_MARKER}\nInclude fnkcsh/*.conf\n`));
    // An Include inside a Host block does not count
    writeFileSync(join(dir, 'config'), 'Host mine\n  User me\nInclude fnkcsh/*.conf\n');
    assert.equal(sshIncludePresent(dir), false);

    writeFileSync(join(dir, 'config'), 'Host mine\n  User me\n');
    const c = { port: 4022, project, alias: 'fnkc-local--study', knownHosts: join(dir, 'fnkcsh', 'fnkc-local--study.known_hosts'), hostKey: 'ssh-ed25519 AAAA' };
    assert.equal(writeSshConfig(dir, project, 'local', c, false), undefined, 'the caller decides about the Include');
    assert.equal(sshIncludePresent(dir), false);
    writeSshConfig(dir, project, 'local', c);
    assert.deepEqual((await removeSshSetup(dir, join(dir, 'cache'))).length, 2);
    assert.equal(readFileSync(join(dir, 'config'), 'utf8'), 'Host mine\n  User me\n', "the user's own config is as it was");
    assert.equal(existsSync(join(dir, 'fnkcsh')), false);
    assert.deepEqual(await removeSshSetup(dir, join(dir, 'cache')), []);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("SSH: positron-remote's Include line and ~/.ssh/fnkc are not ours: neither counted, changed nor removed", async () => {
  const dir = mkdtempSync(join(tmpdir(), 'pctl-ssh-'));
  try {
    const theirs = '# Added by FNKC Projects: connections to project containers (~/.ssh/fnkc). ' +
      'To remove: "FNKC: Remove SSH Configuration", or fnkc-ctl ssh-config --remove\nInclude fnkc/*.conf\n\nHost mine\n  User me\n';
    writeFileSync(join(dir, 'config'), theirs);
    mkdirSync(join(dir, 'fnkc'));
    writeFileSync(join(dir, 'fnkc', 'study.conf'), 'Host study\n');
    assert.notEqual(INCLUDE_MARKER, theirs.split('\n')[0]);
    assert.equal(sshIncludePresent(dir), false);
    assert.ok(addSshInclude(dir));
    assert.equal(readFileSync(join(dir, 'config'), 'utf8'), `${INCLUDE_MARKER}\nInclude fnkcsh/*.conf\n\n${theirs}`);
    const c = { port: 4022, project, alias: project, knownHosts: join(dir, 'fnkcsh', `${project}.known_hosts`), hostKey: 'ssh-ed25519 AAAA' };
    writeSshConfig(dir, project, 'team', c);
    assert.equal(readFileSync(join(dir, 'fnkc', 'study.conf'), 'utf8'), 'Host study\n', "their entry is left as it was");
    assert.ok(existsSync(join(dir, 'fnkcsh', 'study.conf')));
    assert.equal((await removeSshSetup(dir, join(dir, 'cache'))).length, 2);
    assert.equal(readFileSync(join(dir, 'config'), 'utf8'), theirs, "positron-remote's lines stay");
    assert.ok(existsSync(join(dir, 'fnkc', 'study.conf')) && !existsSync(join(dir, 'fnkcsh')));
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('SSH: a symlinked ~/.ssh/config (dotfile managers) stays a link, with its mode', { skip: process.platform === 'win32' }, async () => {
  const dir = mkdtempSync(join(tmpdir(), 'pctl-ssh-'));
  try {
    mkdirSync(join(dir, 'dotfiles'));
    const real = join(dir, 'dotfiles', 'ssh_config');
    writeFileSync(real, 'Host mine\n  User me\n'); chmodSync(real, 0o644);
    mkdirSync(join(dir, 'ssh'));
    symlinkSync(real, join(dir, 'ssh', 'config'));
    assert.ok(addSshInclude(join(dir, 'ssh')));
    assert.ok(lstatSync(join(dir, 'ssh', 'config')).isSymbolicLink());
    assert.ok(readFileSync(real, 'utf8').startsWith(INCLUDE_MARKER));
    assert.equal(statSync(real).mode & 0o777, 0o644);
    await removeSshSetup(join(dir, 'ssh'), join(dir, 'cache'));
    assert.ok(lstatSync(join(dir, 'ssh', 'config')).isSymbolicLink());
    assert.equal(readFileSync(real, 'utf8'), 'Host mine\n  User me\n');
    assert.deepEqual(readdirSync(join(dir, 'dotfiles')), ['ssh_config'], 'no temporary file is left');
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('SSH entries of deleted projects go: with Delete, and when a listing no longer finds the container', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'pctl-ssh-'));
  try {
    const entry = (p: string, host: string) => {
      const alias = `fnkc-${host}--${p}`;
      writeSshConfig(dir, p, host, { port: 4022, project: p, alias, knownHosts: join(dir, 'fnkcsh', `${alias}.known_hosts`), hostKey: 'ssh-ed25519 AAAA' }, false);
      const old = new Date(Date.now() - 3600_000);
      for (const e of ['conf', 'json', 'known_hosts']) utimesSync(join(dir, 'fnkcsh', `${alias}.${e}`), old, old);
      return alias;
    };
    entry('kept', 'local'); entry('gone', 'local'); entry('gone', 'server');
    assert.deepEqual(await pruneSshConfig(dir, join(dir, 'cache'), 'local', new Set(['kept']), Date.now()), ['gone']);
    assert.ok(existsSync(join(dir, 'fnkcsh', 'fnkc-local--kept.conf')));
    assert.ok(!existsSync(join(dir, 'fnkcsh', 'fnkc-local--gone.conf')) && !existsSync(join(dir, 'fnkcsh', 'fnkc-local--gone.known_hosts')));
    assert.ok(existsSync(join(dir, 'fnkcsh', 'fnkc-server--gone.conf')), 'other hosts are left alone');
    // Written after the listing started: an Open that the listing may have missed
    mkdirSync(join(dir, 'fnkcsh'), { recursive: true });
    writeSshConfig(dir, 'fresh', 'local', { port: 1, project: 'fresh', alias: 'fnkc-local--fresh', knownHosts: join(dir, 'fnkcsh', 'k'), hostKey: 'ssh-ed25519 AAAA' }, false);
    assert.deepEqual(await pruneSshConfig(dir, join(dir, 'cache'), 'local', new Set(['kept']), Date.now()), []);
    removeSshConfig(dir, 'fnkc-server--gone');
    assert.ok(!existsSync(join(dir, 'fnkcsh', 'fnkc-server--gone.json')));
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('SSH: an older alias is removed only when its metadata names this project and host', () => {
  const dir = mkdtempSync(join(tmpdir(), 'pctl-ssh-'));
  try {
    const open = (p: string, alias: string) => writeSshConfig(dir, p, 'team',
      { port: 4022, project: p, alias, knownHosts: join(dir, 'fnkcsh', `${alias}.known_hosts`), hostKey: 'ssh-ed25519 AAAA' }, false);
    // On the team server the alias is the repository name: "fnkc-team--study" is also study's legacy alias
    open('fnkc-team--study', 'fnkc-team--study');
    open('study', 'study');
    for (const e of ['conf', 'json', 'known_hosts']) assert.ok(existsSync(join(dir, 'fnkcsh', `fnkc-team--study.${e}`)), `another project's ${e} stays`);
    // A real entry of fnkc-ctl 0.3 for the same project and host goes
    rmSync(join(dir, 'fnkcsh'), { recursive: true });
    mkdirSync(join(dir, 'fnkcsh'));
    writeFileSync(join(dir, 'fnkcsh', 'fnkc-team--study.json'), JSON.stringify({ project: 'study', host: 'team' }));
    writeFileSync(join(dir, 'fnkcsh', 'fnkc-team--study.conf'), 'Host fnkc-team--study\n');
    open('study', 'study');
    assert.ok(!existsSync(join(dir, 'fnkcsh', 'fnkc-team--study.conf')) && !existsSync(join(dir, 'fnkcsh', 'fnkc-team--study.json')));
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('Delete: removes only the SSH entries whose metadata names this project and host', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'pctl-ssh-'));
  try {
    const hosts = [{ name: 'team', ssh: 'team.example' }, { name: 'local' }];
    const open = (p: string, host: string, alias: string) => writeSshConfig(dir, p, host,
      { port: 4022, project: p, alias, knownHosts: join(dir, 'fnkcsh', `${alias}.known_hosts`), hostKey: 'ssh-ed25519 AAAA' }, false);
    // B's current alias on the team server is A's (study's) legacy alias there
    const b = legacySshAlias('study', 'team');
    assert.equal(sshAlias(b, 'team', hosts), b);
    open('study', 'team', sshAlias('study', 'team', hosts));
    open(b, 'team', b);
    // "local-x" here can be project "local-x" on the team server too: a current alias may also be someone else's
    open('local-x', 'team', 'local-x');
    const del = (p: string, host: string) =>
      removeProjectSshEntries(dir, join(dir, 'cache'), p, host, [sshAlias(p, host, hosts), legacySshAlias(p, host)]);
    await del('study', 'team');
    await del('x', 'local');
    assert.ok(!existsSync(join(dir, 'fnkcsh', 'study.conf')), "study's own entry goes");
    for (const a of [b, 'local-x']) {
      for (const e of ['conf', 'json', 'known_hosts']) assert.ok(existsSync(join(dir, 'fnkcsh', `${a}.${e}`)), `another project's ${a}.${e} stays`);
    }
    // A real entry of fnkc-ctl 0.3 for the same project and host goes
    rmSync(join(dir, 'fnkcsh', `${b}.json`));
    writeFileSync(join(dir, 'fnkcsh', `${b}.json`), JSON.stringify({ project: 'study', host: 'team' }));
    await del('study', 'team');
    assert.ok(!existsSync(join(dir, 'fnkcsh', `${b}.conf`)) && !existsSync(join(dir, 'fnkcsh', `${b}.json`)));
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('Delete: the ownership check and the removal wait for an Open writing the same name', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'pctl-ssh-'));
  const cache = join(dir, 'cache');
  try {
    const legacy = legacySshAlias('study', 'team');
    const entry = (p: string) => ({ port: 4022, project: p, alias: legacy, knownHosts: join(dir, 'fnkcsh', `${legacy}.known_hosts`), hostKey: 'ssh-ed25519 AAAA' });
    // study's own legacy entry, which Delete would remove
    writeSshConfig(dir, 'study', 'team', entry('study'), false);
    let removal: Promise<void> | undefined;
    // An Open holds the lock: it replaces that name with project "fnkc-team--study"'s entry meanwhile
    await withSshEntries(cache, async () => {
      removal = removeProjectSshEntries(dir, cache, 'study', 'team', [legacy]);
      await new Promise((r) => setTimeout(r, 500));
      assert.ok(existsSync(join(dir, 'fnkcsh', `${legacy}.conf`)), 'Delete waits for the lock');
      removeSshConfig(dir, legacy);
      writeSshConfig(dir, legacy, 'team', entry(legacy), false);
    });
    await removal;
    assert.ok(existsSync(join(dir, 'fnkcsh', `${legacy}.conf`)), "the other project's new entry stays: Delete checked after the Open");
    assert.equal(JSON.parse(readFileSync(join(dir, 'fnkcsh', `${legacy}.json`), 'utf8')).project, legacy);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('a listing prune and Remove SSH Configuration wait for an Open holding the SSH entries lock', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'pctl-ssh-'));
  const cache = join(dir, 'cache');
  try {
    const alias = 'fnkc-local--study';
    const entry = { port: 4022, project: 'study', alias, knownHosts: join(dir, 'fnkcsh', `${alias}.known_hosts`), hostKey: 'ssh-ed25519 AAAA' };
    // An entry from an hour ago, and a listing that started now without study's container
    writeSshConfig(dir, 'study', 'local', entry, false);
    const old = new Date(Date.now() - 3600_000);
    for (const e of ['conf', 'json', 'known_hosts']) utimesSync(join(dir, 'fnkcsh', `${alias}.${e}`), old, old);
    const listedAt = Date.now();
    let prune: Promise<string[]> | undefined;
    // An Open holds the lock and writes study's entry afresh meanwhile
    await withSshEntries(cache, async () => {
      prune = pruneSshConfig(dir, cache, 'local', new Set(), listedAt);
      await new Promise((r) => setTimeout(r, 500));
      assert.ok(existsSync(join(dir, 'fnkcsh', `${alias}.conf`)), 'the prune waits for the lock');
      writeSshConfig(dir, 'study', 'local', entry, false);
    });
    assert.deepEqual(await prune, [], 'the prune checks after the Open: the fresh entry is not older than the listing');
    assert.ok(existsSync(join(dir, 'fnkcsh', `${alias}.conf`)), 'the fresh entry stays');

    let removal: Promise<string[]> | undefined;
    await withSshEntries(cache, async () => {
      removal = removeSshSetup(dir, cache);
      await new Promise((r) => setTimeout(r, 500));
      assert.ok(existsSync(join(dir, 'fnkcsh', `${alias}.conf`)), 'Remove SSH Configuration waits for the lock');
    });
    assert.equal((await removal)?.length, 1);
    assert.ok(!existsSync(join(dir, 'fnkcsh')));
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
