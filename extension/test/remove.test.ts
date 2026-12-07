import assert from 'node:assert/strict';
import { chmodSync, existsSync, lstatSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, symlinkSync, utimesSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { deleteProject, deletedObjects, lostWork, partialDeleteNote, removalReport, stillThereNote, tagNote } from '../src/client/remove.ts';
import type { ClientConfig } from '../src/client/config.ts';
import type { Logger } from '../src/log.ts';
import { CAPABILITIES, PROTOCOL_VERSION, type RemovalCheck } from '../src/protocol.ts';
import { sshAlias } from '../src/layout.ts';
import { addSshInclude, connectionOfAlias, INCLUDE_MARKER, pruneSshConfig, removeProjectSshEntries, removeSshConfig, removeSshSetup, sshIncludePresent, withSshEntries, writeSshConfig } from '../src/client/ssh.ts';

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

test('SSH: an Open writes only its own entry; another project named like positron-remote 0.3\'s alias keeps its entry', () => {
  const dir = mkdtempSync(join(tmpdir(), 'pctl-ssh-'));
  try {
    const open = (p: string, alias: string) => writeSshConfig(dir, p, 'team',
      { port: 4022, project: p, alias, knownHosts: join(dir, 'fnkcsh', `${alias}.known_hosts`), hostKey: 'ssh-ed25519 AAAA' }, false);
    open('fnkc-team--study', 'fnkc-team--study');
    open('study', 'study');
    for (const e of ['conf', 'json', 'known_hosts']) assert.ok(existsSync(join(dir, 'fnkcsh', `fnkc-team--study.${e}`)), `another project's ${e} stays`);
    assert.deepEqual(connectionOfAlias(dir, 'fnkc-team--study'), { project: 'fnkc-team--study', host: 'team' });
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('Delete: removes only the SSH entries whose metadata names this project and host', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'pctl-ssh-'));
  try {
    const hosts = [{ name: 'team', ssh: 'team.example' }, { name: 'local' }];
    const open = (p: string, host: string, alias: string) => writeSshConfig(dir, p, host,
      { port: 4022, project: p, alias, knownHosts: join(dir, 'fnkcsh', `${alias}.known_hosts`), hostKey: 'ssh-ed25519 AAAA' }, false);
    open('study', 'team', sshAlias('study', 'team', hosts));
    // "local-x" here can be project "local-x" on the team server too: a current alias may also be someone else's
    open('local-x', 'team', 'local-x');
    // An entry whose metadata does not name its own alias (positron-remote 0.3's fnkc-<host>--<project>) is nobody's
    open('fnkc-team--study', 'team', 'fnkc-team--study');
    writeFileSync(join(dir, 'fnkcsh', 'fnkc-team--study.json'), JSON.stringify({ project: 'study', host: 'team' }));
    const del = (p: string, host: string) => removeProjectSshEntries(dir, join(dir, 'cache'), p, host, [sshAlias(p, host, hosts)]);
    await del('study', 'team');
    await del('x', 'local');
    assert.ok(!existsSync(join(dir, 'fnkcsh', 'study.conf')), "study's own entry goes");
    for (const a of ['local-x', 'fnkc-team--study']) {
      for (const e of ['conf', 'json', 'known_hosts']) assert.ok(existsSync(join(dir, 'fnkcsh', `${a}.${e}`)), `${a}.${e} stays`);
    }
    assert.equal(connectionOfAlias(dir, 'fnkc-team--study'), undefined, 'no legacy alias is derived from the metadata');
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('Delete: the ownership check and the removal wait for an Open writing the same name', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'pctl-ssh-'));
  const cache = join(dir, 'cache');
  try {
    // A name that two projects can come out with (study on the host 'team', and a project named 'team-study' elsewhere)
    const legacy = 'team-study';
    const entry = (p: string) => ({ port: 4022, project: p, alias: legacy, knownHosts: join(dir, 'fnkcsh', `${legacy}.known_hosts`), hostKey: 'ssh-ed25519 AAAA' });
    // study's own entry under that name, which Delete would remove
    writeSshConfig(dir, 'study', 'team', entry('study'), false);
    let removal: Promise<void> | undefined;
    // An Open holds the lock: it replaces that name with project "team-study"'s entry meanwhile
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

test('a partial delete says what is already gone and what is still there', () => {
  const full = { project: 'study', container: 'c1', volumes: [{ name: 'v1' }, { name: 'v2' }], network: 'n1' } as unknown as RemovalCheck;
  const after = { project: 'study', volumes: [{ name: 'v2' }], network: 'n1' } as unknown as RemovalCheck;
  assert.equal(partialDeleteNote(full, after), ' Already deleted: c1, v1. Still there: v2, n1.');
  const none = { project: 'study', volumes: [] } as unknown as RemovalCheck;
  assert.equal(partialDeleteNote(full, full), ' Already deleted: nothing. Still there: c1, v1, v2, n1.');
  assert.equal(partialDeleteNote(full, none), ' Already deleted: c1, v1, v2, n1. Still there: nothing.');
});

test('a partial delete reported by a newer host needs no second look', () => {
  const full = { project: 'study', container: 'c1', volumes: [{ name: 'v1' }, { name: 'v2' }], network: 'n1' } as unknown as RemovalCheck;
  assert.equal(stillThereNote(full, 'cannot delete v2: docker failed; deleted before: c1, v1'), ' Still there: v2, n1.');
  assert.equal(stillThereNote(full, 'cannot delete c1: docker failed; deleted before: nothing'), ' Still there: c1, v1, v2, n1.');
  assert.equal(stillThereNote(full, 'cannot delete c1: docker failed with exit code 1 (details in the server journal)'), undefined);
});

/** deleteProject through the real SshTransport with a fake `ssh` that answers `fnkc-ctl agent <command>`. */
async function deleteThroughFakeSsh(replies: { remove: string; check?: string }) {
  const dir = mkdtempSync(join(tmpdir(), 'partial-'));
  const oldPath = process.env.PATH;
  try {
    const ping = JSON.stringify({ ok: true, result: { version: '1', protocol: PROTOCOL_VERSION, capabilities: CAPABILITIES, user: 'u' } });
    writeFileSync(join(dir, 'ssh'), `#!/usr/bin/env bash
case "$*" in
  *' ping') echo '${ping}';;
  *' remove-check '*) echo '${replies.check ?? '{"ok":false,"error":"no check"}'}';;
  *' remove '*) echo '${replies.remove}';;
esac
`);
    chmodSync(join(dir, 'ssh'), 0o755);
    process.env.PATH = `${dir}:${oldPath}`;
    const cfg = { hosts: [{ name: 'srv', ssh: 'u@srv' }], sshDir: join(dir, 'ssh-dir'), cacheDir: join(dir, 'cache') } as unknown as ClientConfig;
    const full = { project: 'study', container: 'c1', volumes: [{ name: 'v1' }, { name: 'v2' }], network: 'n1' } as unknown as RemovalCheck;
    const log = { info() {}, warn() {}, error() {} } as unknown as Logger;
    return await deleteProject(cfg, full, 'srv', log).then(() => 'no error', (e: Error) => e.message);
  } finally {
    process.env.PATH = oldPath;
    rmSync(dir, { recursive: true, force: true });
  }
}

test('a partial delete through the real transport gets its note despite the host prefix', { skip: process.platform === 'win32' ? 'the fake ssh is a shell script' : undefined }, async () => {
  const newer = await deleteThroughFakeSsh({ remove: JSON.stringify({ ok: false, error: 'cannot delete v2: docker failed; deleted before: c1, v1' }) });
  assert.match(newer, /^host 'srv': cannot delete v2: .* Still there: v2, n1\.$/);
  const check = JSON.stringify({ ok: true, result: { project: 'study', volumes: [{ name: 'v2' }], network: 'n1' } });
  const older = await deleteThroughFakeSsh({ remove: JSON.stringify({ ok: false, error: 'cannot delete v2: docker failed' }), check });
  assert.match(older, /Already deleted: c1, v1\. Still there: v2, n1\.$/);
  const plain = await deleteThroughFakeSsh({ remove: JSON.stringify({ ok: false, error: 'the project changed' }) });
  assert.equal(plain, "host 'srv': the project changed");
});

const cleanGit: NonNullable<RemovalCheck['git']> = {
  branch: 'main', unpushedCount: 0, unpushed: [], stashes: [], changed: [], untracked: [], ignored: [], regenerable: [], auxiliary: [],
};
const emptyCheck: RemovalCheck = { project, fingerprint: '0'.repeat(64), volumes: [], outside: [] };

test('Delete: an edited home file outside the project (C ~/.bashrc) is lost work, so Delete asks the local-work confirmation', () => {
  const check = { ...emptyCheck, container: 'c1', git: cleanGit, outside: ['.bashrc'] };
  assert.deepEqual(lostWork(check), ['1 file or folder in the container’s home, outside the project folder']);
  assert.deepEqual(lostWork({ ...check, outside: [] }), []);
});

test('Delete: lists all loss categories and shows the files and commit details in the report', () => {
  const commits = Array.from({ length: 50 }, (_, i) => `abc${i.toString(16).padStart(4, '0')} Analysis update ${i + 1}`);
  const check: RemovalCheck = {
    ...emptyCheck,
    container: 'c1',
    outside: ['.bashrc', 'notes/'],
    git: {
      ...cleanGit,
      noRemoteRefs: true,
      unpushedCount: 52,
      unpushed: commits,
      stashes: ['stash@{0}: analysis', 'stash@{1}: notes'],
      changed: [{ code: 'AM', path: 'analysis.R' }, { code: 'UU', path: 'conflict.R' }],
      untracked: ['scratch.R'],
      ignored: ['data.csv', 'results/'],
      regenerable: ['renv/library/'],
      auxiliary: ['.Rhistory'],
    },
  };
  assert.deepEqual(lostWork(check), [
    '52 commits not pushed to Gitea (the checkout has never seen Gitea’s branches)',
    '2 stashes',
    '2 files with uncommitted changes',
    '1 untracked file or folder',
    '2 files and folders ignored by .gitignore (never pushed)',
    '2 files and folders in the container’s home, outside the project folder',
  ]);
  const report = removalReport(check, 'srv');
  assert.match(report, /^# Delete study on srv\?/);
  assert.match(report, /## Commits not pushed to Gitea\n\n- `abc0000 Analysis update 1`/);
  assert.match(report, /- `abc0031 Analysis update 50`\n- … and 2 more/);
  assert.match(report, /## Stashes\n\n- `stash@\{0\}: analysis`\n- `stash@\{1\}: notes`/);
  assert.match(report, /- `~\/study\/analysis\.R  \(added, staged; modified\)`\n- `~\/study\/conflict\.R  \(merge conflict\)`/);
  assert.match(report, /## Untracked files and folders\n\n- `~\/study\/scratch\.R`/);
  assert.match(report, /## Ignored by \.gitignore \(never pushed\)\n\n- `~\/study\/data\.csv`\n- `~\/study\/results\/`/);
  assert.match(report, /## In the container’s home, outside the project folder\n\n- `~\/\.bashrc`\n- `~\/notes\/`/);
  assert.match(report, /Editor and system files, not synced with Gitea and not counted as work: `\.Rhistory`/);
  assert.doesNotMatch(report, /renv\/library/);
});

test('Delete: an unreadable or non-Git checkout puts the whole project folder at risk', () => {
  const missing = { ...emptyCheck, git: { ...cleanGit, missing: true, topLevel: ['analysis.R'] } };
  assert.deepEqual(lostWork(missing), ['the project folder is not a git checkout: 1 entry in it']);
  const unreadable = { ...emptyCheck, git: { ...cleanGit, error: 'cannot read index', topLevel: ['analysis.R', 'data/'] } };
  assert.deepEqual(lostWork(unreadable), ['the checkout could not be read (cannot read index): everything in the project folder']);
  assert.match(removalReport(unreadable, 'srv'), /## Everything in ~\/study\n\n- `~\/study\/analysis\.R`\n- `~\/study\/data\/`/);
});

test('Delete: the report for a clean checkout still lists every Docker object', () => {
  const check: RemovalCheck = {
    ...emptyCheck,
    container: 'c1',
    volumes: [{ name: 'v1', kib: 1536 * 1024, holds: 'project files' }, { name: 'v2', holds: 'home files' }],
    network: 'n1',
    git: cleanGit,
  };
  assert.deepEqual(deletedObjects(check), [
    'container c1',
    'volume v1 (1.5 GB): project files',
    'volume v2: home files',
    'network n1',
  ]);
  assert.deepEqual(deletedObjects({ ...emptyCheck, network: 'n1' }), ['network n1']);
  const report = removalReport(check, 'srv');
  assert.match(report, /\*\*No work that is not on Gitea was found\.\*\* The checkout in ~\/study \(branch main\)/);
  assert.match(report, /## Deleted in both cases\n\n- container c1\n- volume v1 \(1\.5 GB\): project files\n- volume v2: home files\n- network n1/);
  assert.match(report, /The repository on Gitea is not touched/);
});

test('Delete: local tags on pushed commits are informational and limited to twenty names', () => {
  assert.equal(tagNote(emptyCheck), undefined);
  assert.equal(tagNote({ ...emptyCheck, git: cleanGit }), undefined);
  assert.equal(tagNote({ ...emptyCheck, git: { ...cleanGit, tags: [] } }), undefined);
  const tags = Array.from({ length: 22 }, (_, i) => `v${i + 1}`);
  const check = { ...emptyCheck, git: { ...cleanGit, tags } };
  const note = `Local tags are removed with the checkout: ${tags.slice(0, 20).join(', ')} and 2 more. ` +
    'Their commits are on Gitea; a tag itself is there only if it was pushed.';
  assert.equal(tagNote(check), note);
  assert.deepEqual(lostWork(check), []);
  assert.ok(removalReport(check, 'srv').includes(note));
});
