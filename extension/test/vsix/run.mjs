import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { downloadAndUnzipVSCode, resolveCliArgsFromVSCodeExecutablePath, runTests } from '@vscode/test-electron';

const testDir = dirname(fileURLToPath(import.meta.url));
const root = resolve(testDir, '../..');
const vsix = join(root, 'dist/fnkcsh-projects.vsix');
const files = execFileSync('unzip', ['-Z1', vsix], { encoding: 'utf8' }).trim().split(/\r?\n/);
assert.deepEqual(files.sort(), [
  '[Content_Types].xml',
  'extension.vsixmanifest',
  'extension/dist/background-stop.cjs',
  'extension/dist/extension.cjs',
  'extension/media/icon.png',
  'extension/media/logo.svg',
  'extension/package.json',
  'extension/readme.md',
], 'VSIX contents');

const manifest = JSON.parse(await readFile(join(root, 'package.json'), 'utf8'));
const version = /^(?:\^|~)?(\d+\.\d+\.\d+)$/.exec(manifest.engines.vscode)?.[1];
assert.ok(version, `Cannot select the minimum VS Code for ${manifest.engines.vscode}`);

const cachePath = join(root, '.cache', 'vscode');
await mkdir(cachePath, { recursive: true });
const code = await downloadAndUnzipVSCode({ version, cachePath });
const profile = await mkdtemp(join(tmpdir(), 'fnkc-vsix-'));
try {
  const extensions = join(profile, 'extensions');
  const user = join(profile, 'user-data');
  const driver = join(profile, 'driver');
  const config = join(profile, 'config.json');
  await mkdir(join(user, 'User'), { recursive: true });
  await mkdir(driver);
  await writeFile(join(driver, 'package.json'), JSON.stringify({
    name: 'fnkcsh-smoke-driver', version: '0.0.1', engines: { vscode: manifest.engines.vscode },
  }));
  await writeFile(config, '{}');
  await writeFile(join(user, 'User', 'settings.json'), JSON.stringify({ 'fnkcshProjects.checkForUpdates': false }));
  const profileArgs = ['--extensions-dir', extensions, '--user-data-dir', user];
  const [cli, ...args] = resolveCliArgsFromVSCodeExecutablePath(code, { reuseMachineInstall: true });
  execFileSync(cli, [...args, ...profileArgs, '--install-extension', vsix], { stdio: 'inherit' });

  delete process.env.ELECTRON_RUN_AS_NODE; // IDE terminals can inherit this from their extension host.
  await runTests({
    vscodeExecutablePath: code,
    extensionDevelopmentPath: driver,
    extensionTestsPath: join(testDir, 'suite.cjs'),
    launchArgs: profileArgs,
    extensionTestsEnv: { FNKC_CTL_SH_CONFIG: config, FNKC_SMOKE_EXTENSIONS_DIR: extensions, HOME: profile },
  });
} finally {
  await rm(profile, { recursive: true, force: true });
}
