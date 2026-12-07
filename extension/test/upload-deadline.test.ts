import assert from 'node:assert/strict';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { delimiter, join } from 'node:path';
import { test, type TestContext } from 'node:test';
import { clientConfig } from '../src/client/config.ts';
import { SshTransport } from '../src/client/transport.ts';
import { Cancelled } from '../src/exec.ts';
import { CAPABILITIES, PROTOCOL_VERSION } from '../src/protocol.ts';

const MINUTE = 60_000;
const OPTIONS = { skip: process.platform === 'win32' && 'fake SSH is a POSIX script', timeout: 10_000 };

// Model an existing host with ordinary stderr progress and no upload deadline negotiation.
async function queuedUpload(t: TestContext) {
  const dir = mkdtempSync(join(tmpdir(), 'fnkc-upload-deadline-'));
  const path = process.env.PATH;
  const controller = new AbortController();
  t.after(() => {
    controller.abort();
    process.env.PATH = path;
    rmSync(dir, { recursive: true, force: true });
  });
  const ping = JSON.stringify({ ok: true, result: { version: '1', protocol: PROTOCOL_VERSION, capabilities: CAPABILITIES, user: 'u' } });
  writeFileSync(join(dir, 'ssh'), `#!/bin/sh
case "$*" in
  *' ping') echo '${ping}';;
  *' install-image '*)
    exec node -e '
      const { existsSync } = require("node:fs");
      const waitForReply = setInterval(() => {
        if (!existsSync(process.argv[1])) return;
        clearInterval(waitForReply);
        console.log(JSON.stringify({ ok: true, result: { installed: true } }));
      }, 10);
      process.stdin.resume();
      console.error("==> Waiting for another image upload to this host to finish");
    ' "$(dirname "$0")/reply";;
esac
`, { mode: 0o755 });
  process.env.PATH = [dir, path].join(delimiter);
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const host = { name: 'srv', ssh: 'u@srv' };
  let markQueued!: () => void;
  const queued = new Promise<void>((resolve) => { markQueued = resolve; });
  const transport = new SshTransport(host, clientConfig({ hosts: [host], cacheDir: dir }), {
    info: (line) => { if (line.includes('Waiting for another image upload')) markQueued(); },
    warn() {},
  });
  transport.signal = controller.signal;
  const result = transport.installImage({ image: 'registry.example/team/env@sha256:' + '0'.repeat(64), arch: 'x64' }, {
    manifests: [], blobs: [], size: 0,
  });
  await Promise.race([queued, result.then(() => assert.fail('upload replied before being queued'))]);
  return { result, cancel: () => controller.abort(), reply: () => writeFileSync(join(dir, 'reply'), '') };
}

test('a queued upload can finish after four hours of SSH time', OPTIONS, async (t) => {
  const upload = await queuedUpload(t);
  // 45 min waiting, 3.5 h receiving the stream, and 90 min verifying, taking the store lock, and loading.
  t.mock.timers.tick((45 + 210 + 90) * MINUTE);
  upload.reply();
  assert.deepEqual(await upload.result, { installed: true });
});

test('a host that never replies still hits the overall upload deadline', OPTIONS, async (t) => {
  const upload = await queuedUpload(t);
  t.mock.timers.tick(7 * 60 * MINUTE);
  await assert.rejects(upload.result, /ssh: operation timed out/);
});

test('the longer deadline still lets the user cancel an upload', OPTIONS, async (t) => {
  const upload = await queuedUpload(t);
  t.mock.timers.tick(5 * 60 * MINUTE);
  upload.cancel();
  await assert.rejects(upload.result, Cancelled);
});
