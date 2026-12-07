// Delete Project: what a stopped project would lose (agent remove-check), the report the user reads before deciding,
// and the deletion itself with this computer's SSH entries for the project. The extension and the CLI share it.
import { sshAlias } from '../layout.ts';
import type { Logger } from '../log.ts';
import type { RemovalCheck } from '../protocol.ts';
import { checkProject } from '../validate.ts';
import { type ClientConfig, hostByName } from './config.ts';
import { removeProjectSshEntries } from './ssh.ts';
import { transportFor } from './transport.ts';

function transport(cfg: ClientConfig, host: string, log: Logger) {
  return transportFor(hostByName(cfg, host), cfg, log);
}

export async function checkRemoval(cfg: ClientConfig, project: string, host: string, log: Logger): Promise<RemovalCheck> {
  return transport(cfg, host, log).removalCheck(checkProject(project));
}

/** A delete reached its last step and the checked network remains. The project may be gone from the panel. */
export class RemovalNetworkError extends Error {
  constructor(cause: Error) { super(cause.message, { cause }); }
}

/**
 * Deletes what `check` listed (the host refuses if the project changed since) and the project's SSH entries here: only
 * those whose metadata names this project and host, checked and removed under the SSH entries lock.
 */
export async function deleteProject(cfg: ClientConfig, check: RemovalCheck, host: string, log: Logger): Promise<string[]> {
  let removed: string[];
  try {
    ({ removed } = await transport(cfg, host, log).remove(check.project, check.fingerprint));
  } catch (e) {
    throw await explainPartialDelete(e, cfg, check, host, log);
  }
  await removeProjectSshEntries(cfg.sshDir, cfg.cacheDir, check.project, host,
    [sshAlias(check.project, host, cfg.hosts)]);
  return removed;
}

/** Names of the Docker objects a check lists: the container, the volumes, the network. */
export function objectNames(c: RemovalCheck): string[] {
  return [...(c.container ? [c.container] : []), ...c.volumes.map((v) => v.name), ...(c.network ? [c.network] : [])];
}

/** What a delete that stopped part-way left: the objects of `before` that `after` no longer lists are gone. */
export function partialDeleteNote(before: RemovalCheck, after: RemovalCheck): string {
  const left = new Set(objectNames(after));
  const all = objectNames(before);
  const list = (xs: string[]) => xs.join(', ') || 'nothing';
  return ` Already deleted: ${list(all.filter((n) => !left.has(n)))}. Still there: ${list(all.filter((n) => left.has(n)))}.`;
}

/**
 * What a delete still left, from the host's own "; deleted before: a, b" list (newer servers; Docker names hold no
 * comma or space); undefined when the error does not carry it (older servers).
 */
export function stillThereNote(check: RemovalCheck, message: string): string | undefined {
  const m = /; deleted before: ([^;]*)$/.exec(message);
  if (!m) return undefined;
  const gone = new Set(m[1] === 'nothing' ? [] : m[1].split(', '));
  return ` Still there: ${objectNames(check).filter((n) => !gone.has(n)).join(', ') || 'nothing'}.`;
}

/**
 * A delete that stopped part-way (the host names the object it could not delete): says which of the listed objects
 * are already gone and which remain, from the host's list or, from an older host, by looking again; if the host
 * cannot be asked, the error stays as it was.
 */
async function explainPartialDelete(e: unknown, cfg: ClientConfig, check: RemovalCheck, host: string, log: Logger): Promise<unknown> {
  if (!(e instanceof Error)) return e;
  // The message carries the client's "host '<name>': " prefix; the host's own wording is on `hostMessage`
  const said = (e as Error & { hostMessage?: string }).hostMessage ?? e.message;
  if (!/^cannot delete /.test(said)) return e;
  const note = stillThereNote(check, said);
  if (note !== undefined) e.message += note;
  else {
    try {
      e.message += partialDeleteNote(check, await checkRemoval(cfg, check.project, host, log));
    } catch { /* the original error says enough */ }
  }
  return check.network && said.startsWith(`cannot delete ${check.network}: `) ? new RemovalNetworkError(e) : e;
}

/** The work that would be lost, as short lines ("2 unpushed commits"); none: everything is on Gitea. */
export function lostWork(c: RemovalCheck): string[] {
  const n = (k: number, one: string, many = `${one}s`) => `${k} ${k === 1 ? one : many}`;
  const g = c.git;
  const lost: string[] = [];
  if (g?.error) lost.push(`the checkout could not be read (${g.error}): everything in the project folder`);
  else if (g?.missing) lost.push(`the project folder is not a git checkout: ${n(g.topLevel?.length ?? 0, 'entry', 'entries')} in it`);
  if (g?.unpushedCount) lost.push(`${n(g.unpushedCount, 'commit')} not pushed to Gitea${g.noRemoteRefs ? ' (the checkout has never seen Gitea’s branches)' : ''}`);
  if (g?.stashes.length) lost.push(n(g.stashes.length, 'stash', 'stashes'));
  if (g?.changed.length) lost.push(`${n(g.changed.length, 'file')} with uncommitted changes`);
  if (g?.untracked.length) lost.push(`${n(g.untracked.length, 'untracked file or folder', 'untracked files and folders')}`);
  if (g?.ignored.length) lost.push(`${n(g.ignored.length, 'file or folder', 'files and folders')} ignored by .gitignore (never pushed)`);
  if (c.outside.length) lost.push(`${n(c.outside.length, 'file or folder', 'files and folders')} in the container’s home, outside the project folder`);
  return lost;
}

/**
 * What the checks found when no work would be lost, worded to cover only what they looked at: the checkout (against
 * Gitea as of its last push or pull) and, with a container, its home outside the project folder.
 */
export function nothingLost(c: RemovalCheck, host: string): string {
  const g = c.git;
  const checkout = g
    ? `The checkout in ~/${c.project}${g.branch ? ` (branch ${g.branch})` : ''} has nothing uncommitted, unpushed, stashed or ` +
      'ignored, compared with Gitea as of its last push or pull.'
    : `${c.project} has no project folder on '${host}'.`;
  const home = c.container
    ? ' Outside the project folder, the container’s home holds only files that tools create by themselves (caches, histories, Positron’s server).'
    : '';
  return checkout + home;
}

/**
 * Local tags whose commit is on Gitea: removed with the checkout, named for information (no loss warning). Whether a
 * tag itself was pushed cannot be read offline, so the line says so instead of claiming either.
 */
export function tagNote(c: RemovalCheck): string | undefined {
  const tags = c.git?.tags ?? [];
  if (!tags.length) return undefined;
  const shown = tags.slice(0, 20).join(', ') + (tags.length > 20 ? ` and ${tags.length - 20} more` : '');
  return `Local tags are removed with the checkout: ${shown}. Their commits are on Gitea; a tag itself is there only if it was pushed.`;
}

export function size(kib?: number): string {
  if (kib === undefined) return '';
  return kib >= 1024 ** 2 ? `${(kib / 1024 ** 2).toFixed(1)} GB` : kib >= 1024 ? `${Math.round(kib / 1024)} MB` : `${kib} KB`;
}

/** What gets deleted: the container, each volume with what it holds and its size, the network. */
export function deletedObjects(c: RemovalCheck): string[] {
  return [
    ...(c.container ? [`container ${c.container}`] : []),
    ...c.volumes.map((v) => `volume ${v.name}${v.kib !== undefined ? ` (${size(v.kib)})` : ''}: ${v.holds}`),
    ...(c.network ? [`network ${c.network}`] : []),
  ];
}

/** The whole report as Markdown: what is lost, file by file, and what gets deleted. */
export function removalReport(c: RemovalCheck, host: string): string {
  const g = c.git;
  const lost = lostWork(c);
  const folder = `~/${c.project}`;
  const out = [`# Delete ${c.project} on ${host}?`, ''];
  if (!lost.length) {
    out.push(`**No work that is not on Gitea was found.** ${nothingLost(c, host)}`, '');
  } else {
    out.push('**This work is not on Gitea and is lost when the project is deleted:**', '', ...lost.map((l) => `- ${l}`), '');
    const list = (title: string, items: string[], more = 0) => {
      if (!items.length) return;
      out.push(`## ${title}`, '', ...items.map((i) => `- \`${i}\``), ...(more > 0 ? [`- … and ${more} more`] : []), '');
    };
    if (g?.error || g?.missing) list(`Everything in ${folder}`, (g.topLevel ?? []).map((p) => `${folder}/${p}`));
    if (g) {
      list('Commits not pushed to Gitea', g.unpushed, g.unpushedCount - g.unpushed.length);
      list('Stashes', g.stashes);
      list('Uncommitted changes', g.changed.map((f) => `${folder}/${f.path}  (${describe(f.code)})`));
      list('Untracked files and folders', g.untracked.map((p) => `${folder}/${p}`));
      list('Ignored by .gitignore (never pushed)', g.ignored.map((p) => `${folder}/${p}`));
    }
    list('In the container’s home, outside the project folder', c.outside.map((p) => `~/${p}`));
    out.push(`To keep it: open ${c.project}, commit and push (or copy the files elsewhere), stop it, then delete it again.`, '');
  }
  const tags = tagNote(c);
  if (tags) out.push(tags, '');
  out.push('## Deleted in both cases', '', ...deletedObjects(c).map((o) => `- ${o}`), '');
  if (g?.auxiliary.length) {
    out.push(`Editor and system files, not synced with Gitea and not counted as work: ${g.auxiliary.map((p) => `\`${p}\``).join(', ')}.`, '');
  }
  out.push(`The repository on Gitea is not touched: Open clones ${c.project} again, as on a new computer.`);
  return out.join('\n') + '\n';
}

function describe(code: string): string {
  const words: Record<string, string> = { M: 'modified', A: 'added', D: 'deleted', R: 'renamed', C: 'copied', U: 'conflict', T: 'type changed' };
  if (code.includes('U') || code === 'AA' || code === 'DD') return 'merge conflict';
  const [staged, unstaged] = [...code];
  const w = (x: string) => words[x];
  return [staged !== ' ' ? `${w(staged) ?? staged}, staged` : '', unstaged !== ' ' ? w(unstaged) ?? unstaged : ''].filter(Boolean).join('; ');
}
