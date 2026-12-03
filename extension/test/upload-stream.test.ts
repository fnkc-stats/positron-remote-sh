// The upload the client sends with install-image, byte for byte. test/fixtures/upload/upload.stream is what
// uploadStream writes for the image in that folder (an index for arm64 and amd64, its manifest, config and gzip layer);
// test/server/install-image.bats sends the same file to the host's install-image, which must install it. A change to
// either side's format fails one of the two tests.
import assert from 'node:assert/strict';
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { type ImageUpload, uploadStream } from '../src/client/image-download.ts';
import { hexOf, imageManifest, isIndex, platformManifest, sha256, uploadBlobs } from '../src/oci.ts';

const FIXTURE = join(__dirname, '..', '..', '..', 'test', 'fixtures', 'upload');
const fixture = (name: string) => readFileSync(join(FIXTURE, name));

test('uploadStream writes the fixture stream that install-image accepts (test/server/install-image.bats)', async (t) => {
  const cache = mkdtempSync(join(tmpdir(), 'fnkc-upload-'));
  t.after(() => rmSync(cache, { recursive: true, force: true }));
  // The cache as downloadImage leaves it: the blobs under their digests' hex; the manifests are sent from memory
  const index = fixture('index.json');
  const manifest = fixture('manifest.json');
  assert.ok(isIndex(index));
  assert.equal(platformManifest(index, 'x64').digest, sha256(manifest));
  const blobs = uploadBlobs(imageManifest(manifest));
  mkdirSync(join(cache, 'images', 'blobs'), { recursive: true });
  for (const [b, name] of blobs.map((b, i) => [b, ['config.json', 'layer.tgz'][i]] as const)) {
    assert.equal(sha256(fixture(name)), b.digest, `${name} is the blob the manifest names`);
    copyFileSync(join(FIXTURE, name), join(cache, 'images', 'blobs', hexOf(b.digest)));
  }
  const upload: ImageUpload = { manifests: [index, manifest], blobs, size: index.length + manifest.length + blobs.reduce((n, b) => n + b.size, 0) };
  const sent: Buffer[] = [];
  for await (const chunk of uploadStream(cache, upload)) sent.push(chunk as Buffer);
  assert.deepEqual(Buffer.concat(sent), fixture('upload.stream'));
});
