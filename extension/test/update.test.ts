import assert from 'node:assert/strict';
import { test } from 'node:test';
import { latestRelease, RELEASE_REPOSITORY, serverReadiness } from '../src/client/update.ts';

const requires = { protocol: 1, capabilities: ['a', 'b'] };

test('a release is offered only when every server that answered has what it needs', () => {
  assert.deepEqual(serverReadiness(requires, [{ host: 'srv', version: '0.4.9', protocol: 1, capabilities: ['a', 'b', 'c'] }]), { behind: [], unknown: [] });
  assert.deepEqual(serverReadiness(requires, [{ host: 'srv', version: '0.4.1', protocol: 1, capabilities: ['a'] }]).behind, ["'srv' (fnkc-ctl 0.4.1)"]);
  assert.deepEqual(serverReadiness(requires, [{ host: 'srv', version: '0.5.0', protocol: 2, capabilities: ['a', 'b'] }]).behind.length, 1);
  // A newer server that still serves protocol 1 (server first) is ready for this release
  assert.deepEqual(serverReadiness(requires, [{ host: 'srv', version: '0.6.0', protocol: 2, minProtocol: 1, capabilities: ['a', 'b'] }]).behind, []);
});

test('unreachable servers are unknown, not behind; releases without requirements are not held back', () => {
  assert.deepEqual(serverReadiness(requires, [{ host: 'srv', error: 'timeout' }]), { behind: [], unknown: ["'srv'"] });
  assert.deepEqual(serverReadiness(undefined, [{ host: 'srv', protocol: 0, capabilities: [] }]), { behind: [], unknown: [] });
});

test("updates come from this repository's releases, never from positron-remote's extension", async (t) => {
  assert.equal(RELEASE_REPOSITORY, 'fnkc-stats/positron-remote-sh');
  const real = globalThis.fetch;
  t.after(() => { globalThis.fetch = real; });
  const asked: string[] = [];
  let tag = 'fnkc-projects-v9.9.9';
  let prefix = 'fnkc-projects';
  globalThis.fetch = (async (url: string | URL) => {
    asked.push(String(url));
    return Response.json({ tag_name: tag, html_url: 'https://github.test/release', assets: [
      { name: `${prefix}.vsix`, browser_download_url: `https://github.test/dl/${prefix}.vsix` },
      { name: `${prefix}.vsix.sha256`, browser_download_url: `https://github.test/dl/${prefix}.vsix.sha256` }] });
  }) as typeof fetch;
  // positron-remote's tag and asset names are not ours: nothing is offered
  assert.equal(await latestRelease(RELEASE_REPOSITORY), undefined);
  assert.deepEqual(asked, ['https://api.github.com/repos/fnkc-stats/positron-remote-sh/releases/latest']);
  tag = 'fnkcsh-projects-v9.9.9';
  assert.equal(await latestRelease(RELEASE_REPOSITORY), undefined, 'our tag with their asset names is not ours either');
  prefix = 'fnkcsh-projects';
  const r = await latestRelease(RELEASE_REPOSITORY);
  assert.equal(r?.version, '9.9.9');
  assert.equal(r?.vsix, 'https://github.test/dl/fnkcsh-projects.vsix');
});
