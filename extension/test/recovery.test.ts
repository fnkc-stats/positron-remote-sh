import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { once } from 'node:events';
import { test } from 'node:test';
import { withLock } from '../src/lock.ts';
import { CAPABILITIES, PROTOCOL_VERSION, requireCompatible } from '../src/protocol.ts';
import { LockBusy } from '../src/errors.ts';

test('kernel lock releases after SIGKILL of its owner; unrelated locks stay available', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'fnkc-crash-lock-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const path = join(dir, 'project');
  // Run the real lock implementation in an independently killed Node process. A held lock does not keep a process
  // alive by itself (no helper process since the Node-only lock), so the holder's work does, with a timer.
  const child = spawn(process.execPath, ['--experimental-strip-types', '--input-type=module', '-e',
    `import {withLock} from ${JSON.stringify(new URL('../src/lock.ts', 'file://' + resolve('test/recovery.test.ts')).href)};
     await withLock(${JSON.stringify(path)}, async () => { console.log('ready'); await new Promise(() => setInterval(() => {}, 60_000)); });`]);
  t.after(() => child.kill('SIGKILL'));
  let err = '';
  child.stderr.on('data', (d: Buffer) => { err += d.toString(); });
  await Promise.race([once(child.stdout, 'data'), once(child, 'exit').then(() => { throw Error(err); })]);
  // A busy lock is a LockBusy with one clean line (no Python traceback), so the extension offers Retry
  await assert.rejects(withLock(path, async () => 1, 20), (e: Error) => e instanceof LockBusy && /^operation is busy; timed out waiting for/.test(e.message) && !e.message.includes('\n'));
  assert.equal(await withLock(join(dir, 'other'), async () => 42), 42);
  child.kill('SIGKILL');
  await once(child, 'exit');
  assert.equal(await withLock(path, async () => 43, 5000), 43);
});

test('protocol compatibility uses capabilities rather than release number equality', () => {
  requireCompatible({ version: '0.3.999', user: 'alice', protocol: PROTOCOL_VERSION, capabilities: CAPABILITIES });
  assert.throws(() => requireCompatible({ version: '0.3.0', user: 'alice' }), /incompatible/);
  assert.throws(() => requireCompatible({ version: '0.3.999', user: 'alice', protocol: PROTOCOL_VERSION, capabilities: [] }), /incompatible/);
});
