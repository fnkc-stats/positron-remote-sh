// provenance-proof.mts <owner>/<repo> <image@sha256:…>: the proof the extension sends with a start
// (extension/src/client/provenance.ts, unchanged), printed as the StartRequest fields
// {"provenanceBundle": …, "provenanceSubject": …}. Run by provenance-pin.sh in the Node container of
// test/helpers/versions.bash (type stripping, no build); GH_TOKEN raises GitHub's API rate limit.
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { provenanceProof } from '../../extension/src/client/provenance.ts';

const [repository, image, ...rest] = process.argv.slice(2);
if (!repository || !image || rest.length > 0) {
  process.stderr.write('usage: provenance-proof.mts <owner>/<repo> <image@sha256:digest>\n');
  process.exit(2);
}
// A fresh cache: the proof is always fetched from GitHub and the registry.
const cache = mkdtempSync(join(tmpdir(), 'provenance-proof-'));
try {
  const proof = await provenanceProof(cache, repository, image);
  process.stdout.write(`${JSON.stringify({ provenanceBundle: proof.bundle, provenanceSubject: proof.subject })}\n`);
} catch (e) {
  process.stderr.write(`provenance-proof: ${e instanceof Error ? e.message : String(e)}\n`);
  process.exitCode = 1;
} finally {
  rmSync(cache, { recursive: true, force: true });
}
