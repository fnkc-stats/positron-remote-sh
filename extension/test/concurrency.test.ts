import assert from 'node:assert/strict';
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { imageUpload } from '../src/client/image-download.ts';
import { LockBusy } from '../src/errors.ts';
import { Cancelled } from '../src/exec.ts';
import { withLock } from '../src/lock.ts';

test('a waiting lock says so once, an immediately free one does not', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'fnkc-wait-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const path = join(dir, 'l');
  let waits = 0;
  await withLock(path, async () => 1, 5000, () => waits++);
  assert.equal(waits, 0);
  // The holder lets go only once the waiter has said it waits: no race between the notice and the release
  let inner: Promise<number> | undefined;
  await withLock(path, async () => {
    let said!: () => void;
    const notice = new Promise<void>((resolveNotice) => { said = resolveNotice; });
    inner = withLock(path, async () => 0, 10_000, () => { waits++; said(); });
    await notice;
  });
  assert.equal(await inner, 0);
  assert.equal(waits, 1);
});

test('locks need no helper program on macOS and Linux (no python3)', { skip: process.platform === 'win32' }, async (t) => {
  // PATH holds only a python3 (and a powershell.exe) that fail loudly: the lock must not run either
  const dir = mkdtempSync(join(tmpdir(), 'fnkc-nohelper-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const bin = join(dir, 'bin');
  mkdirSync(bin);
  const marker = join(dir, 'ran');
  for (const helper of ['python3', 'powershell.exe']) {
    writeFileSync(join(bin, helper), `#!/bin/sh\necho "$0" >> '${marker}'\nexit 1\n`, { mode: 0o755 });
  }
  const savedPath = process.env.PATH;
  process.env.PATH = bin;
  t.after(() => { process.env.PATH = savedPath; });
  const path = join(dir, 'l');
  let waits = 0;
  assert.equal(await withLock(path, async () => 1, 5000, () => waits++), 1);
  // Still exclusive without a helper: a second taker times out while the first holds it
  await withLock(path, async () => {
    await assert.rejects(withLock(path, async () => 0, 100), (e: Error) => e instanceof LockBusy && e.message.endsWith(`${path}.kernel`));
  });
  assert.equal(waits, 0);
  assert.ok(!existsSync(marker), 'no helper program ran');
});

test('Cancel stops a lock wait at once, before or during it; the holder keeps its lock (N12)', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'fnkc-cancel-lock-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const path = join(dir, 'l');
  let ran = false;
  await assert.rejects(withLock(path, async () => { ran = true; }, 10_000, undefined, AbortSignal.abort()), Cancelled);
  assert.equal(ran, false);
  await withLock(path, async () => {
    const cancel = new AbortController();
    let said!: () => void;
    const waiting = new Promise<void>((r) => { said = r; });
    const started = Date.now();
    const waiter = withLock(path, async () => { ran = true; }, 3600_000, said, cancel.signal);
    await waiting;
    cancel.abort();
    await assert.rejects(waiter, Cancelled);
    assert.ok(Date.now() - started < 5000, 'returns promptly, not after the lock timeout');
    assert.equal(ran, false);
  });
  assert.equal(await withLock(path, async () => 42, 5000), 42);
});

test('Cancel while another Open downloads the same image returns at once, not after the queue timeout (N12)', async (t) => {
  const cache = mkdtempSync(join(tmpdir(), 'fnkc-cancel-download-'));
  t.after(() => rmSync(cache, { recursive: true, force: true }));
  const missing = { image: `localhost:1/fnkc-stats/r-env@sha256:${'a'.repeat(64)}`, arch: 'x64' as const };
  const quiet = { info() {}, warn() {} };
  // Cancelled before: no wait, no request
  await assert.rejects(imageUpload(cache, missing, quiet, AbortSignal.abort()), Cancelled);
  // Cancelled while another Open holds the download lock of this image
  await withLock(join(cache, 'locks', `image-${'a'.repeat(64)}`), async () => {
    const cancel = new AbortController();
    let said!: () => void;
    const waiting = new Promise<void>((r) => { said = r; });
    const upload = imageUpload(cache, missing, { info: (m: string) => { if (/Waiting for another download/.test(m)) said(); }, warn() {} }, cancel.signal);
    await waiting;
    const started = Date.now();
    cancel.abort();
    await assert.rejects(upload, Cancelled);
    assert.ok(Date.now() - started < 5000, 'returns promptly');
  });
});
