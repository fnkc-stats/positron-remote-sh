// Check Setup (client/doctor.ts, client/fix.ts) on computers where things are missing or broken: every problem is
// found, said in plain words, and comes with a fix that works (commands parse, need admin rights only when they say
// so, and have a way to do it by hand). The tools the checks run are stubs on PATH, so each case is a computer of
// its own; macOS, Linux and Windows are each checked on any system.
import assert from 'node:assert/strict';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir, userInfo } from 'node:os';
import { join } from 'node:path';
import { after, test } from 'node:test';
import { clientConfig, settingSources, withSettings } from '../src/client/config.ts';
import { type Check, GET_CONFIG, HOMEBREW_INSTALL, linuxPackager, quotePath, runChecks, settingLines, settingSourceText, TRUST_ROOT_MAX_DAYS }
  from '../src/client/doctor.ts';
import { CAPABILITIES, PROTOCOL_VERSION } from '../src/protocol.ts';
import { adminReport, COPY_ADMIN, elevatedPowerShell, explainFailure, fixSteps, RUN_ADMIN } from '../src/client/fix.ts';
import { assertClear } from './clear.ts';

const skip = process.platform === 'win32' ? 'stub tools are shell scripts (Windows: windows.acceptance.ts)' : undefined;
const root = mkdtempSync(join(tmpdir(), 'fnkc-doctor-'));
const quiet = { info() {}, warn() {} };
const UBUNTU = 'NAME="Ubuntu"\nID=ubuntu\nID_LIKE=debian\n';
const FEDORA = 'NAME="Fedora Linux"\nID=fedora\n';
const PATH = process.env.PATH;
const HOME = process.env.HOME;
let n = 0;

after(() => {
  process.env.PATH = PATH;
  process.env.HOME = HOME;
  rmSync(root, { recursive: true, force: true });
});

type Stub = { code?: number; stdout?: string; stderr?: string } | string;

/** A computer: a home folder and a PATH with only these tools (a string is the script's body). */
function computer(tools: Record<string, Stub> = {}) {
  const dir = join(root, String(n++));
  const bin = join(dir, 'bin');
  const home = join(dir, 'home');
  mkdirSync(bin, { recursive: true });
  mkdirSync(home, { recursive: true });
  for (const [name, s] of Object.entries(tools)) {
    const body = typeof s === 'string' ? s
      : `printf '%s' ${sq(s.stdout ?? '')}\nprintf '%s' ${sq(s.stderr ?? '')} >&2\nexit ${s.code ?? 0}`;
    writeFileSync(join(bin, name), `#!/bin/sh\n${body}\n`);
    chmodSync(join(bin, name), 0o755);
  }
  process.env.PATH = bin;
  process.env.HOME = home;
  return { dir, bin, home };
}
const sq = (s: string) => `'${s.replace(/'/g, `'\\''`)}'`;

function positronApp(dir: string) {
  const app = join(dir, 'positron');
  mkdirSync(app, { recursive: true });
  writeFileSync(join(app, 'product.json'), JSON.stringify({ positronVersion: '2026.07.1', positronBuildNumber: 5, commit: 'd3cd' }));
  return app;
}

function sshKey(home: string, name = 'id_ed25519') {
  mkdirSync(join(home, '.ssh'), { recursive: true });
  writeFileSync(join(home, '.ssh', name), 'private');
  writeFileSync(join(home, '.ssh', `${name}.pub`), 'ssh-ed25519 AAAA test');
  return join(home, '.ssh', name);
}

const GITEA = 'ssh://git@gitea.test:2221/stats';
const HOST_KEY = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGitea';
const GREET = "echo \"Hi there, alice! You've successfully authenticated, but Gitea does not provide shell access.\" >&2; exit 1";
// A host without an ssh address (Docker on this computer, unsupported: reported, nothing runs); without "hosts" nothing is configured yet
const cfg = (extra: Record<string, unknown> = {}) => clientConfig({ hosts: [{ name: 'local' }], gitRemotes: [GITEA], ...extra });
const check = (all: Check[], name: string) => {
  const c = all.find((x) => x.name === name);
  assert.ok(c, `no check '${name}' in ${all.map((x) => x.name).join(', ')}`);
  return c;
};

const PLATFORMS: { name: string; platform: NodeJS.Platform; osRelease?: string }[] = [
  { name: 'macOS', platform: 'darwin' },
  { name: 'Ubuntu', platform: 'linux', osRelease: UBUNTU },
  { name: 'Fedora', platform: 'linux', osRelease: FEDORA },
  { name: 'another Linux', platform: 'linux', osRelease: 'ID=arch\n' },
  { name: 'Windows', platform: 'win32' },
];

for (const p of PLATFORMS) {
  test(`${p.name} with nothing installed: every problem is found and said clearly, with a fix`, { skip }, async () => {
    computer();
    const all = await runChecks(cfg(), quiet, { appRoot: join(root, 'no-positron'), platform: p.platform, osRelease: p.osRelease ?? '' });
    const failed = all.filter((c) => !c.ok);
    for (const c of failed) assertClear(c, p.platform);
    const names = failed.map((c) => c.name);
    for (const name of ['Configuration', 'Positron', 'git', 'SSH key', 'ssh-agent', 'Gitea (gitea.test)', "Server 'local'", 'GnuPG']) {
      assert.ok(names.includes(name), `${p.name}: '${name}' not reported among ${names.join(', ')}`);
    }
    // Locks need PowerShell on Windows only; elsewhere the extension takes them itself (no python3)
    assert.equal(names.includes('Lock runtime'), p.platform === 'win32', `${p.name}: Lock runtime`);
    if (p.platform !== 'win32') assert.equal(check(all, 'Lock runtime').detail, 'kernel locks, taken by the extension itself');
    const git = check(all, 'git');
    if (p.platform === 'darwin') {
      // The install commands use Homebrew, which is missing too: that comes first, with its own installer
      assert.equal(all[0].name, 'Homebrew');
      assert.equal(all[0].command, HOMEBREW_INSTALL);
      assert.equal(git.command, 'xcode-select --install');
    } else if (p.platform === 'win32') {
      assert.equal(git.command, 'winget install --id Git.Git -e');
      assert.equal(git.admin, false);
      // No ssh-add: the OpenSSH Client feature, which needs administrator rights
      assert.match(check(all, 'ssh-agent').command!, /^Add-WindowsCapability/);
      assert.equal(check(all, 'ssh-agent').admin, true);
    } else if (p.osRelease === UBUNTU) {
      assert.equal(git.command, 'sudo apt-get update && sudo apt-get install -y git');
    } else if (p.osRelease === FEDORA) {
      assert.equal(git.command, 'sudo dnf install -y git');
      assert.match(check(all, 'GnuPG').command!, /gnupg2 pinentry-gnome3/);
    } else {
      // Unknown package manager: no command that might be wrong, but a fix and the way by hand
      assert.equal(git.command, undefined);
      assert.match(git.fix!, /Install git/);
    }
    assert.ok(!all.some((c) => c.name === 'Homebrew') || p.platform === 'darwin');
  });
}

test('a computer with everything set up: all checks pass', { skip }, async () => {
  const { dir, home } = computer({
    git: { stdout: 'git version 2.47.0\n' },
    'ssh-add': { stdout: '256 SHA256:abc test (ED25519)\n' },
    // The server's agent answers its ping; Gitea greets the key
    ssh: `case "$*" in *'agent ping') echo ${sq(JSON.stringify({ ok: true, result: { version: '0.4.0', protocol: PROTOCOL_VERSION, capabilities: CAPABILITIES, user: 'alice' } }))};;
      *) echo "Hi there, alice! You've successfully authenticated with the key named test, but Gitea does not provide shell access." >&2; exit 1;; esac`,
    gpg: { stdout: 'sec:u:255:22:ABCDEF:1700000000:::u:::scESC:::+:::23::0:\n' },
    gpgconf: 'case "$1" in --list-components) echo "pinentry:Passphrase Entry:/usr/bin/pinentry-gnome3";; --list-dirs) echo "$HOME/.gnupg";; esac',
    // Gitea's host key is trusted, so Open can copy it into the container
    'ssh-keygen': { stdout: `# Host [gitea.test]:2221 found: line 1\n[gitea.test]:2221 ${HOST_KEY}\n` },
  });
  sshKey(home);
  writeFileSync(join(home, '.ssh', 'known_hosts'), `[gitea.test]:2221 ${HOST_KEY}\n`);
  const c = cfg({ hosts: [{ name: 'stats', ssh: 'fnkc@stats.test' }] });
  const all = await runChecks(c, quiet, { appRoot: positronApp(dir), platform: 'linux', osRelease: UBUNTU });
  assert.deepEqual(all.filter((x) => !x.ok), []);
  assert.equal(check(all, 'Configuration').detail, 'server: stats');
  assert.equal(check(all, "Server 'stats'").detail, "fnkc@stats.test: you are 'alice', fnkc-ctl 0.4.0");
});

test('a rejected server key points its administrator to the installed add-user command', { skip }, async () => {
  computer({ ssh: { code: 255, stderr: 'fnkcsh@stats.test: Permission denied (publickey).\n' } });
  const c = cfg({ hosts: [{ name: 'stats', ssh: 'fnkcsh@stats.test' }] });
  const server = check(await runChecks(c, quiet, { platform: 'linux', osRelease: UBUNTU }), "Server 'stats'");
  assert.equal(server.ok, false);
  assert.match(server.fix!, /sudo \/opt\/fnkc-ctl-sh\/fnkc-ctl admin add-user/);
});

test('server setup distinguishes replies from SSH connection failures', { skip }, async () => {
  const c = cfg({ hosts: [{ name: 'stats', ssh: 'fnkcsh@stats.test' }] });
  const serverCheck = async (ssh: Stub) => {
    computer({ ssh });
    const row = check(await runChecks(c, quiet, { platform: 'linux', osRelease: UBUNTU }), "Server 'stats'");
    assertClear(row, 'linux');
    assert.equal(row.ok, false);
    return row;
  };
  const failedReply = (error: string, code?: string) => ({ code: 1, stdout: JSON.stringify({ ok: false, error, code }) });

  const missingKey = await serverCheck(failedReply("no SSH key for user 'alice' on this host"));
  assert.match(missingKey.detail, /no SSH key for user 'alice'/);
  assert.match(missingKey.fix!, /sudo \/opt\/fnkc-ctl-sh\/fnkc-ctl admin add-user/);

  const missing = CAPABILITIES.slice(-2);
  const old = await serverCheck({ stdout: JSON.stringify({ ok: true, result: {
    version: '0.4.0', user: 'alice', protocol: PROTOCOL_VERSION, capabilities: CAPABILITIES.slice(0, -2),
  } }) });
  assert.match(old.detail, new RegExp(`missing capabilities: ${missing.join(', ')}`));
  assert.doesNotMatch(old.detail, new RegExp(CAPABILITIES[0]));
  assert.match(old.fix!, /upgrade.*server/i);

  const protocol = await serverCheck({ stdout: JSON.stringify({ ok: true, result: {
    version: '0.3.0', user: 'alice', protocol: PROTOCOL_VERSION - 1, capabilities: CAPABILITIES,
  } }) });
  assert.match(protocol.detail, /protocol 0.*requires 1/);
  assert.doesNotMatch(protocol.detail, /missing capabilities/);
  assert.match(protocol.fix!, /upgrade.*server/i);

  const unknown = await serverCheck(failedReply("unknown agent command: 'ping'", 'unknown-command'));
  assert.match(unknown.fix!, /upgrade.*server/i);
  const other = await serverCheck(failedReply('internal error: ping failed (status 1)'));
  assert.match(other.fix!, /server.*admin/i);
  assert.doesNotMatch(other.fix!, /VPN/);

  const unreachable = await serverCheck({ code: 255, stderr: 'ssh: connect to host stats.test port 22: Connection refused\n' });
  assert.match(unreachable.fix!, /network \(VPN\?\)/);
});

test("Positron: another version than the team's is information, not a failure", { skip }, async () => {
  const dir = mkdtempSync(join(tmpdir(), 'pctl-doctor-'));
  try {
    const app = positronApp(dir);
    const mine = check(await runChecks(cfg(), quiet, { appRoot: app, platform: 'linux', osRelease: UBUNTU }), 'Positron');
    const version = /^version (\S+)$/.exec(mine.detail)?.[1];
    assert.ok(version, `without the team's version only this one: ${mine.detail}`);
    assert.equal(check(await runChecks(cfg(), quiet, { appRoot: app, platform: 'linux', osRelease: UBUNTU, teamPositron: async () => version }), 'Positron').detail,
      `version ${version}`, 'the same as the team: nothing more');
    const other = check(await runChecks(cfg(), quiet, { appRoot: app, platform: 'linux', osRelease: UBUNTU, teamPositron: async () => '2099.01.0-1' }), 'Positron');
    assert.equal(other.ok, true);
    assert.match(other.detail, /The team uses Positron 2099\.01\.0-1: projects open from yours once an administrator builds/);
    assert.equal(check(await runChecks(cfg(), quiet, { appRoot: app, platform: 'linux', osRelease: UBUNTU, teamPositron: () => Promise.reject(new Error('x')) }), 'Positron').ok, true);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('no configuration yet: the first row says to get one; nothing is said about hosts and Gitea nobody configured', { skip }, async () => {
  computer();
  const all = await runChecks(clientConfig({}), quiet, { platform: 'linux', osRelease: UBUNTU });
  assert.equal(all[0].name, 'Configuration');
  assert.equal(all[0].ok, false);
  assert.equal(all[0].detail, 'no configuration yet: no server is configured');
  assert.equal(all[0].fix, GET_CONFIG);
  assertClear(all[0], 'linux');
  for (const name of ["Server 'local'", 'Gitea']) assert.ok(!all.some((x) => x.name === name), `'${name}' reported without a configuration`);

  // A host without an ssh address (Docker on this computer, which v1 does not support): reported with the way to the
  // team's configuration, and no docker command is run
  const { dir } = computer({ docker: `touch ${sq(join(root, 'docker-ran'))}` });
  const local = await runChecks(cfg(), quiet, { platform: 'linux', osRelease: UBUNTU });
  assert.equal(check(local, 'Configuration').detail, 'no server is configured (no host has an ssh address)');
  const host = check(local, "Server 'local'");
  assertClear(host, 'linux');
  assert.match(host.detail, /'local' is Docker on this computer, which this version does not support/);
  assert.equal(host.fix, GET_CONFIG);
  assert.ok(!local.some((x) => /Docker on this computer|Colima/.test(x.name)), 'no local Docker check');
  assert.ok(!existsSync(join(root, 'docker-ran')), `docker was run (${dir})`);
});

test('Gitea: an unknown or changed host key is not reported as a network problem', { skip }, async () => {
  computer({ ssh: { code: 255, stderr: 'No ED25519 host key is known for [gitea.test]:2221 and you have requested strict checking.\r\nHost key verification failed.\r\n' } });
  let g = check(await runChecks(cfg(), quiet, { platform: 'linux', osRelease: UBUNTU }), 'Gitea (gitea.test)');
  assertClear(g, 'linux');
  assert.match(g.detail, /does not know the host key of Gitea/);
  assert.equal(g.command, 'ssh -T -p 2221 git@gitea.test');
  assert.match(g.fix!, /compare the fingerprint/);
  assert.doesNotMatch(g.fix!, /network|VPN/);

  computer({ ssh: { code: 255, stderr: '@@@@@@@@@@@\n@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\n@@@@@@@@@@@\nHost key verification failed.\n' } });
  g = check(await runChecks(cfg(), quiet, { platform: 'darwin' }), 'Gitea (gitea.test)');
  assertClear(g, 'darwin');
  assert.equal(g.command, 'ssh-keygen -R "[gitea.test]:2221"');
  assert.match(g.fix!, /Ask the admin/);

  // A Host alias in ~/.ssh/config: the entry to forget is the one ssh -G resolves (HostName and Port, or HostKeyAlias)
  const changed = '@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\nHost key verification failed.\n';
  computer({ ssh: `case "$1" in -G) printf 'hostname 10.0.0.5\\nport 2222\\nuserknownhostsfile ~/.ssh/known_hosts ~/.ssh/known_hosts2\\n';; *) printf '%s' ${sq(changed)} >&2; exit 255;; esac` });
  g = check(await runChecks(cfg(), quiet, { platform: 'linux', osRelease: UBUNTU }), 'Gitea (gitea.test)');
  assert.equal(g.command, 'ssh-keygen -R "[10.0.0.5]:2222"');
  // As real ssh -G prints it: the default file expanded to the home folder, still the default
  computer({ ssh: `case "$1" in -G) printf 'hostname 10.0.0.5\\nport 2222\\nuserknownhostsfile ${userInfo().homedir}/.ssh/known_hosts ${userInfo().homedir}/.ssh/known_hosts2\\n';; *) printf '%s' ${sq(changed)} >&2; exit 255;; esac` });
  g = check(await runChecks(cfg(), quiet, { platform: 'linux', osRelease: UBUNTU }), 'Gitea (gitea.test)');
  assert.equal(g.command, 'ssh-keygen -R "[10.0.0.5]:2222"');
  computer({ ssh: `case "$1" in -G) printf 'hostname 10.0.0.5\\nport 22\\nhostkeyalias gitea-key\\nuserknownhostsfile /etc/fnkc/known_hosts\\n';; *) printf '%s' ${sq(changed)} >&2; exit 255;; esac` });
  g = check(await runChecks(cfg(), quiet, { platform: 'linux', osRelease: UBUNTU }), 'Gitea (gitea.test)');
  assert.equal(g.command, 'ssh-keygen -f /etc/fnkc/known_hosts -R gitea-key');

  computer({ ssh: { code: 255, stderr: 'git@gitea.test: Permission denied (publickey).\n' } });
  g = check(await runChecks(cfg(), quiet, { platform: 'linux', osRelease: UBUNTU }), 'Gitea (gitea.test)');
  assert.equal(g.detail, 'your key is not accepted');

  // ssh is there but cannot be started: not "not installed"
  const { bin } = computer();
  writeFileSync(join(bin, 'ssh'), '#!/bin/sh\n');
  g = check(await runChecks(cfg(), quiet, { platform: 'linux', osRelease: UBUNTU }), 'Gitea (gitea.test)');
  assertClear(g, 'linux');
  assert.equal(g.detail, 'ssh could not be started');
  assert.match(g.fix!, /network/);

  computer({ ssh: { code: 255, stderr: 'ssh: connect to host gitea.test port 2221: Operation timed out\n' } });
  g = check(await runChecks(cfg(), quiet, { platform: 'linux', osRelease: UBUNTU }), 'Gitea (gitea.test)');
  assert.match(g.fix!, /network \(VPN\?\)/);
});

test('Gitea: what ssh accepts but the project container cannot follow is named with the address and file to set', { skip }, async () => {
  // A Host alias in ~/.ssh/config: ssh -T passes, git in the container would look up "gitea" itself
  const alias = (config: string) => `case "$1" in -G) printf '${config}';; *) ${GREET};; esac`;
  computer({ ssh: alias('hostname 10.0.0.5\\nport 2222\\nuserknownhostsfile ~/.ssh/known_hosts\\n'), 'ssh-keygen': { stdout: `[10.0.0.5]:2222 ${HOST_KEY}\n` } });
  let g = check(await runChecks(cfg({ gitRemotes: ['ssh://git@gitea/stats'] }), quiet, { platform: 'linux', osRelease: UBUNTU }), 'Gitea (gitea)');
  assertClear(g, 'linux');
  assert.equal(g.ok, false);
  assert.match(g.detail, /your key is accepted, but your ssh config sends ssh for gitea elsewhere \(HostName 10\.0\.0\.5, Port 2222\)/);
  assert.match(g.fix!, /Git Remotes to the address ssh connects to, ssh:\/\/git@10\.0\.0\.5:2222\/stats/);
  // The scp form keeps its path
  g = check(await runChecks(cfg({ gitRemotes: ['git@gitea:stats'] }), quiet, { platform: 'linux', osRelease: UBUNTU }), 'Gitea (gitea)');
  assert.match(g.fix!, /ssh:\/\/git@10\.0\.0\.5:2222\/stats,/);

  // HostKeyAlias and a custom UserKnownHostsFile are carried: the key is found where ssh keeps it
  computer({
    ssh: alias(`hostname gitea.test\\nport 2221\\nhostkeyalias gitea-key\\nuserknownhostsfile ${join(root, 'team_known_hosts')}\\n`),
    'ssh-keygen': `[ "$2" = gitea-key ] && [ "$4" = ${sq(join(root, 'team_known_hosts'))} ] && echo "gitea-key ${HOST_KEY}"`,
  });
  writeFileSync(join(root, 'team_known_hosts'), `gitea-key ${HOST_KEY}\n`);
  g = check(await runChecks(cfg(), quiet, { platform: 'linux', osRelease: UBUNTU }), 'Gitea (gitea.test)');
  assert.deepEqual([g.ok, g.detail], [true, 'your key is accepted']);

  // ProxyJump / ProxyCommand: a note, the check still passes; "none" is no proxy
  for (const [line, kind] of [['proxyjump bastion.test', 'ProxyJump'], ['proxycommand corp-proxy-cmd', 'ProxyCommand']]) {
    computer({
      ssh: alias(`hostname gitea.test\\nport 2221\\n${line}\\nuserknownhostsfile ${join(root, 'team_known_hosts')}\\n`),
      'ssh-keygen': `echo "gitea.test ${HOST_KEY}"`,
    });
    writeFileSync(join(root, 'team_known_hosts'), `gitea.test ${HOST_KEY}\n`);
    g = check(await runChecks(cfg(), quiet, { platform: 'linux', osRelease: UBUNTU }), 'Gitea (gitea.test)');
    assert.equal(g.ok, true);
    assert.match(g.detail, new RegExp(`^your key is accepted; note: .* through ${kind}, git in the project container connects directly`));
    assert.ok(!g.detail.includes('bastion') && !g.detail.includes('corp-proxy-cmd'));
  }
  computer({ ssh: alias(`hostname gitea.test\\nport 2221\\nproxyjump none\\nproxycommand none\\nuserknownhostsfile ${join(root, 'team_known_hosts')}\\n`), 'ssh-keygen': `echo "gitea.test ${HOST_KEY}"` });
  writeFileSync(join(root, 'team_known_hosts'), `gitea.test ${HOST_KEY}\n`);
  g = check(await runChecks(cfg(), quiet, { platform: 'linux', osRelease: UBUNTU }), 'Gitea (gitea.test)');
  assert.equal(g.detail, 'your key is accepted');

  // ssh trusts the key from a source Open cannot read (KnownHostsCommand): the file to trust it in, and how
  const { home } = computer({ ssh: alias('hostname gitea.test\\nport 2221\\nuserknownhostsfile ~/.ssh/known_hosts\\n'), 'ssh-keygen': { code: 1 } });
  g = check(await runChecks(cfg(), quiet, { platform: 'linux', osRelease: UBUNTU }), 'Gitea (gitea.test)');
  assertClear(g, 'linux');
  assert.equal(g.ok, false);
  assert.match(g.detail, /Open cannot find the Gitea host key for \[gitea\.test\]:2221/);
  assert.equal(g.command, `ssh -T -o UserKnownHostsFile=${join(home, '.ssh', 'known_hosts')} -p 2221 git@gitea.test`);
  assert.match(g.fix!, /compare the fingerprint/);

  // No ssh-keygen: said, not thrown
  computer({ ssh: alias('hostname gitea.test\\nport 2221\\n') });
  mkdirSync(join(process.env.HOME!, '.ssh'), { recursive: true });
  writeFileSync(join(process.env.HOME!, '.ssh', 'known_hosts'), `[gitea.test]:2221 ${HOST_KEY}\n`);
  g = check(await runChecks(cfg(), quiet, { platform: 'linux', osRelease: UBUNTU }), 'Gitea (gitea.test)');
  assert.match(g.detail, /ssh-keygen could not be run/);
});

test('ssh-agent: no agent, an agent without keys, and no key at all each get their own fix', { skip }, async () => {
  let { home } = computer({ 'ssh-add': { code: 2, stderr: 'Could not open a connection to your authentication agent.\n' } });
  let a = check(await runChecks(cfg(), quiet, { platform: 'linux', osRelease: UBUNTU }), 'ssh-agent');
  assertClear(a, 'linux');
  assert.equal(a.detail, 'no ssh-agent is running for your session');
  assert.equal(a.command, undefined);

  computer({ 'ssh-add': { code: 2, stderr: 'Error connecting to agent: No such file or directory\n' } });
  a = check(await runChecks(cfg(), quiet, { platform: 'win32' }), 'ssh-agent');
  assertClear(a, 'win32');
  assert.match(a.command!, /Start-Service ssh-agent/);
  assert.match(a.manual!, /services\.msc/);

  // No key yet: no ssh-add command for a file that does not exist
  computer({ 'ssh-add': { code: 1, stdout: 'The agent has no identities.\n' } });
  a = check(await runChecks(cfg(), quiet, { platform: 'darwin' }), 'ssh-agent');
  assertClear(a, 'darwin');
  assert.equal(a.command, undefined);
  assert.match(a.fix!, /Create an SSH key first/);

  // A key in a folder with a space (a Windows user name, say): quoted, so the command works when pasted
  ({ home } = computer({ 'ssh-add': { code: 1, stdout: 'The agent has no identities.\n' } }));
  const key = sshKey(join(home, 'Jane Doe'));
  a = check(await runChecks(cfg({ sshKey: key }), quiet, { platform: 'darwin' }), 'ssh-agent');
  assertClear(a, 'darwin');
  assert.equal(a.command, `ssh-add --apple-use-keychain '${key}'`);
  // PowerShell: single quotes, so $ and , in a user name stay part of the path; POSIX: a backslash is quoted
  assert.equal(quotePath('C:\\Users\\Jane Doe\\.ssh\\id_ed25519', 'win32'), "'C:\\Users\\Jane Doe\\.ssh\\id_ed25519'");
  assert.equal(quotePath('C:\\Users\\ad$min\\.ssh\\id_ed25519', 'win32'), "'C:\\Users\\ad$min\\.ssh\\id_ed25519'");
  assert.equal(quotePath('C:\\keys\\a,b\\id', 'win32'), "'C:\\keys\\a,b\\id'");
  assert.equal(quotePath("C:\\Users\\O'Brien\\id", 'win32'), "'C:\\Users\\O''Brien\\id'");
  assert.equal(quotePath('C:\\Users\\jane\\.ssh\\id_ed25519', 'win32'), 'C:\\Users\\jane\\.ssh\\id_ed25519');
  assert.equal(quotePath('/home/a\\b/id', 'linux'), "'/home/a\\b/id'");
  assert.equal(quotePath('/home/jane/.ssh/id_ed25519', 'linux'), '/home/jane/.ssh/id_ed25519');
});

test('macOS: Homebrew is reported only when it is missing', { skip }, async () => {
  computer({ brew: { stdout: 'Homebrew 4.4.0\n' } });
  const all = await runChecks(cfg(), quiet, { platform: 'darwin' });
  assert.ok(all.some((c) => !c.ok && c.command?.startsWith('brew ')), 'a fix that uses brew');
  assert.ok(!all.some((c) => c.name === 'Homebrew'), 'Homebrew is installed: not reported');
});

test('GPG passphrase window: the command writes to the right gpg-agent.conf, quoted', { skip }, async () => {
  const gnupg = join(root, 'with space', '.gnupg');
  computer({
    gpg: { stdout: 'sec:u:255:22:ABCDEF:1700000000:::u:::scESC:::+:::23::0:\n' },
    gpgconf: `case "$1" in --list-components) echo "pinentry:Passphrase Entry:/opt/homebrew/opt/pinentry/bin/pinentry-curses";; --list-dirs) echo ${sq(gnupg)};; esac`,
  });
  let w = check(await runChecks(cfg(), quiet, { platform: 'darwin' }), 'GPG passphrase window');
  assertClear(w, 'darwin');
  assert.match(w.detail, /pinentry-curses asks in a terminal/);
  const conf = `'${join(gnupg, 'gpg-agent.conf')}'`;
  assert.ok(w.command!.includes(`sed -i.bak '/^[[:space:]]*pinentry-program/d' ${conf} && echo "pinentry-program $(brew --prefix)/bin/pinentry-mac" >> ${conf}`), w.command);
  w = check(await runChecks(cfg(), quiet, { platform: 'linux', osRelease: UBUNTU }), 'GPG passphrase window');
  assertClear(w, 'linux');
  assert.match(w.command!, /^sudo apt-get update && sudo apt-get install -y pinentry-gnome3 && mkdir -p .* && echo "pinentry-program \/usr\/bin\/pinentry-gnome3" >> .* && gpgconf --kill gpg-agent$/);
});

test('servers: an unknown host key and a missing ssh say so', { skip }, async () => {
  computer({ ssh: { code: 255, stderr: 'Host key verification failed.\n' } });
  const c = cfg({ hosts: [{ name: 'stats', ssh: 'fnkc@stats.test:2222' }] });
  const s = check(await runChecks(c, quiet, { platform: 'linux', osRelease: UBUNTU }), "Server 'stats'");
  assertClear(s, 'linux');
  assert.equal(s.command, 'ssh -p 2222 fnkc@stats.test fnkc-ctl agent ping');

  computer();
  for (const p of PLATFORMS.filter((x) => x.name !== 'another Linux')) {
    const m = check(await runChecks(c, quiet, { platform: p.platform, osRelease: p.osRelease ?? '' }), "Server 'stats'");
    assertClear(m, p.platform);
    assert.equal(m.detail, 'the ssh command was not found');
  }
});

test('servers: a trust root not refreshed for a month is reported for the admin', { skip }, async () => {
  const c = cfg({ hosts: [{ name: 'stats', ssh: 'fnkc@stats.test' }] });
  const answer = (days: number) => {
    const ping = { version: '0.4.50', protocol: PROTOCOL_VERSION, capabilities: CAPABILITIES, user: 'alice', requiresProvenance: true,
      trustRootRefreshed: new Date(Date.now() - days * 86_400_000).toISOString() };
    computer({ ssh: { stdout: JSON.stringify({ ok: true, result: ping }) + '\n' } });
  };
  answer(TRUST_ROOT_MAX_DAYS - 1);
  let s = check(await runChecks(c, quiet, { platform: 'linux', osRelease: UBUNTU }), "Server 'stats'");
  assert.equal(s.ok, true, s.detail);
  answer(45);
  s = check(await runChecks(c, quiet, { platform: 'linux', osRelease: UBUNTU }), "Server 'stats'");
  assert.equal(s.ok, false);
  assert.match(s.detail, /trust root was last refreshed 45 days ago/);
  assert.match(s.fix!, /sudo \/opt\/fnkc-ctl-sh\/refresh-trust-root\.sh/);
});

test('Settings section: each setting with its value, the source that won, and the ones it overrode', { skip }, async () => {
  const { home } = computer();
  const fileKey = sshKey(home, 'id_file');
  const settingKey = sshKey(home, 'id_setting');
  const path = join(home, 'team', 'config.json');
  const at = `config.json at ${path}`;
  const file = { hosts: [{ name: 'stats', ssh: 'fnkc@stats.test' }], gitRemotes: [GITEA], sshKey: fileKey };
  const lines = (sources: ReturnType<typeof settingSources>, user: Record<string, unknown> = {}) =>
    Object.fromEntries(settingLines(clientConfig(withSettings(file, user)), sources).map((l) => [l.key, `${l.value} (${settingSourceText(l)})`]));

  // In Positron: the user's setting wins over config.json, and both are named; a workspace value is never used
  const user = { sshKey: settingKey };
  const ext = lines(settingSources(file, path, { user, workspace: ['gitRemotes'] }), user);
  assert.equal(ext.sshKey, `${settingKey} (from Positron user settings; overrides ${at})`);
  assert.equal(ext.gitRemotes, `${GITEA} (from ${at}; the workspace value is ignored (only user settings count))`);
  assert.equal(ext.hosts, `stats (fnkc@stats.test) (from ${at})`);
  // Local Docker mode is gone: its settings are not listed
  for (const k of ['localEngine', 'wslDistro', 'idleMinutes']) assert.equal(ext[k], undefined, k);

  // The command line reads only the file: the file or the built-in default
  const cli = lines(settingSources(file, path));
  assert.equal(cli.sshKey, `${fileKey} (from ${at})`);
  const none = Object.fromEntries(settingLines(clientConfig({}), settingSources({}, path)).map((l) => [l.key, `${l.value} (${settingSourceText(l)})`]));
  assert.equal(none.sshKey, 'none found in ~/.ssh (from the built-in default)');
  assert.equal(none.hosts, 'none (from the built-in default)');

  // The checks themselves say what they said before: the sources are only in the Settings section
  const c = check(await runChecks(clientConfig(withSettings(file, user)), quiet, { platform: 'linux', osRelease: UBUNTU }), 'SSH key');
  assert.equal(c.detail, settingKey);
});

test('the Linux package manager comes from /etc/os-release', () => {
  assert.equal(linuxPackager(UBUNTU), 'apt');
  assert.equal(linuxPackager('ID=debian\n'), 'apt');
  assert.equal(linuxPackager('ID=linuxmint\nID_LIKE="ubuntu debian"\n'), 'apt');
  assert.equal(linuxPackager(FEDORA), 'dnf');
  assert.equal(linuxPackager('ID="rocky"\nID_LIKE="rhel centos fedora"\n'), 'dnf');
  assert.equal(linuxPackager('ID=arch\n'), undefined);
  assert.equal(linuxPackager(''), undefined);
});

const GIT: Check = {
  name: 'git', ok: false, detail: 'the git command was not found', fix: 'Install git, then restart Positron',
  command: 'sudo apt-get update && sudo apt-get install -y git', admin: true, manual: "Install git with your system's software app, or ask your IT admin to install it",
};
const AGENT_WIN: Check = {
  name: 'ssh-agent', ok: false, detail: 'the OpenSSH Authentication Agent service is not running', fix: 'Start it',
  command: 'Set-Service ssh-agent -StartupType Automatic; Start-Service ssh-agent', admin: true, manual: 'Press Win+R',
};

test('a fix that did not work is explained in plain words, with what to do next', () => {
  // Output as the real tools print it
  const cases: [Check, number | undefined, string, RegExp, RegExp][] = [
    [GIT, 1, 'alice is not in the sudoers file.  This incident will be reported.\n', /not allowed to install software/, new RegExp(`IT admin[\\s\\S]*${COPY_ADMIN}[\\s\\S]*by hand: Install git`)],
    [GIT, 1, 'Sorry, user alice may not run sudo on stats-laptop.\n', /not allowed to install software/, /IT admin/],
    [GIT, 1, '[sudo] password for alice: \r\nSorry, try again.\r\n[sudo] password for alice: \r\nsudo: 3 incorrect password attempts\r\n', /password was not accepted/, /log in to this computer/],
    [GIT, 100, 'E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 4242 (unattended-upgr)\n', /Another installation is running/, /Wait until it finishes/],
    [GIT, 100, "Err:1 http://archive.ubuntu.com/ubuntu noble InRelease\n  Temporary failure resolving 'archive.ubuntu.com'\n", /could not reach the internet/, /VPN/],
    [GIT, 1, 'curl: (6) Could not resolve host: ghcr.io\nError: Failed to download resource "gnupg"\n', /could not reach the internet/, /VPN/],
    [GIT, 100, 'E: You don\'t have enough free space in /var/cache/apt/archives/.\nNo space left on device\n', /disk of this computer is full/, /Free some space/],
    [GIT, 127, 'zsh: command not found: brew\n', /not installed: brew/, /Install Homebrew first/],
    [GIT, 127, 'bash: brew: command not found\n', /not installed: brew/, /Install Homebrew first/],
    [GIT, 1, "winget : The term 'winget' is not recognized as the name of a cmdlet, function, script file, or operable program.\n", /not installed: winget/, /Restart Positron/],
    [AGENT_WIN, 1, 'Start-Process : This command cannot be run due to the error: The operation was canceled by the user.\n', /chose No/, /choose Yes/],
    [AGENT_WIN, 1, "Set-Service : Service 'OpenSSH Authentication Agent (ssh-agent)' cannot be configured due to the following error: Access is denied\n", /not allowed to install software/, /IT admin/],
    [AGENT_WIN, 1, 'Add-WindowsCapability : The requested operation requires elevation.\n', /not allowed/, /IT admin/],
    [GIT, 255, 'git@gitea.test: Permission denied (publickey).\n', /key is not accepted/, /public key/],
    [GIT, 1, 'cp: /usr/local/bin/x: Permission denied\n', /not allowed to change a file/, /IT admin/],
    [GIT, 0, '', /finished, but git is still not ready/, /installer window/],
    [GIT, 3, 'something unexpected\n', /stopped with an error/, /last lines in the terminal/],
  ];
  for (const [c, code, out, problem, next] of cases) {
    const o = explainFailure(c, code, `\x1b[1m${out}\x1b[0m`, c);
    assert.match(o.problem, problem, out);
    assert.match(o.next, next, out);
    for (const s of [o.problem, o.next]) {
      assert.match(s, /^[A-Z]/, s);
      assert.match(s, /\.$/, s);
      assert.doesNotMatch(s, /undefined|\x1b/, s);
    }
  }
});

test('the report for an administrator has the check, the command and the end of its output', () => {
  const r = adminReport(GIT, 'linux', `${'line\n'.repeat(50)}alice is not in the sudoers file.\n`);
  assert.match(r, /Check Setup on Linux: "git" is not ready/);
  assert.match(r, /Command \(needs administrator rights\): sudo apt-get update && sudo apt-get install -y git/);
  assert.match(r, /not in the sudoers file/);
  assert.ok(r.split('\n').length < 40, 'only the end of a long output');
});

test('an administrator command on Windows runs in an elevated window that keeps its exit code and error', () => {
  const args = elevatedPowerShell(AGENT_WIN.command!, 'C:\\Users\\Jane O\'Brien\\AppData\\Local\\Temp\\fnkc-fix.txt');
  const outer = args.at(-1)!;
  assert.match(outer, /Start-Process -FilePath powershell\.exe -Verb RunAs -Wait -PassThru/);
  assert.match(outer, /exit \$p\.ExitCode/);
  const inner = Buffer.from(/'-EncodedCommand','([^']+)'/.exec(outer)![1], 'base64').toString('utf16le');
  assert.ok(inner.includes(`try { ${AGENT_WIN.command}; if ($LASTEXITCODE)`), inner);
  assert.ok(inner.includes("-LiteralPath 'C:\\Users\\Jane O''Brien\\AppData\\Local\\Temp\\fnkc-fix.txt'"), 'the path is quoted for PowerShell');
  assert.match(fixSteps(AGENT_WIN, 'win32'), new RegExp(`^1\\. "${RUN_ADMIN}" opens a separate PowerShell window`));
});

