// Entry point of dist/background-stop.cjs, run with Positron's own Node by stopCurrent (extension.ts):
//   background-stop.cjs <project> <config file> <status file> [<host>]
import { backgroundStop } from './client/background-stop.ts';
import { stderrLogger } from './log.ts';

backgroundStop(process.argv.slice(2), stderrLogger).then(
  (code) => { process.exitCode = code; },
  (e: Error) => { process.stderr.write(`Error: ${e.message}\n`); process.exitCode = 1; },
);
