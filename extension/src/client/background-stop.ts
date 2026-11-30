// Stops a project after its window closed (extension.ts, stopCurrent), in a process of its own (src/background-stop.ts).
// The outcome goes to the status file as JSON, which the next window reports (reportBackgroundStops); this replaces
// positron-remote's `fnkc-ctl stop --status-file`, as the Node CLI is not part of this extension (decision 7).
import { writeFileSync } from 'node:fs';
import type { Logger } from '../log.ts';
import { loadClientConfig } from './config.ts';
import { type HostStop, stopProject, stopSummary } from './open.ts';

/** argv: <project> <config file> <status file> [<host>]. Exit code 1 if a host could not be checked. */
export async function backgroundStop(argv: string[], log: Logger): Promise<number> {
  if (argv.length < 3 || argv.length > 4) throw new Error('usage: background-stop <project> <config> <status-file> [<host>]');
  const [project, config, statusFile, host] = argv;
  // hosts: the outcome on each host (stopProject); ok is false if a host could not be checked
  const status = (ok: boolean, message: string, hosts?: HostStop[]) =>
    writeFileSync(statusFile, JSON.stringify({ ok, project, host, message, hosts, at: new Date().toISOString() }));
  try {
    const results = await stopProject(loadClientConfig(config), project, host, log);
    const { message, found, failed } = stopSummary(project, results);
    // A host that could not be checked may still run the project: a partial stop is a failure (exit 1)
    if (found && !failed) log.info(message); else log.warn(message);
    status(!failed, message, results);
    return failed ? 1 : 0;
  } catch (e) {
    status(false, (e as Error).message);
    throw e;
  }
}
