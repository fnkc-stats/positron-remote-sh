import { spawn } from 'node:child_process';
import { constants } from 'node:fs';
import { type FileHandle, mkdir, open, stat } from 'node:fs/promises';
import { createServer } from 'node:net';
import { dirname, resolve } from 'node:path';
import { createHash } from 'node:crypto';
import { LockBusy } from './errors.ts';
import { Cancelled, throwIfCancelled } from './exec.ts';

// Kernel-owned locks, taken by this Node process itself (no python3 or other helper on macOS and Linux): the kernel
// releases them when the process ends, even on SIGKILL. Lock files are never unlinked: unlinking a locked inode
// would allow two owners.
//   macOS: flock(2) on the lock file, taken by open(2) with O_EXLOCK | O_NONBLOCK.
//   Linux: a Unix socket in the abstract namespace named after the lock file; binding it is exclusive.
//   Windows: a named mutex held by a PowerShell helper, as in positron-remote.
const O_EXLOCK = 0x20; // macOS <fcntl.h>; Node passes open flags through as given
const POLL_MS = 50;

/**
 * What happens when a lock helper (Windows) dies while its lock is held. The default ends the process: a mutation
 * must not go on without exclusion. A long-lived host process (the extension) sets its own: ending the process would
 * take every other extension down with it. On macOS and Linux no helper holds the lock, so it cannot be lost.
 */
let onLockLost: (path: string) => void = () => process.kill(process.pid, 'SIGTERM');
export function setLockLossHandler(handler: (path: string) => void): void { onLockLost = handler; }

/**
 * Runs `work` holding the lock `path`, waiting at most `timeoutMs` for it. `onWait` is called once if the lock is
 * still held by someone else a second after it was first found busy, so the caller can say what it waits for.
 * `signal` (the user's Cancel) stops the wait with Cancelled; once the lock is held, `work` alone watches it.
 */
export async function withLock<T>(
  path: string, work: () => Promise<T>, timeoutMs = 120_000, onWait?: () => void, signal?: AbortSignal,
): Promise<T> {
  throwIfCancelled(signal);
  path = `${path}.kernel`;
  await mkdir(dirname(path), { recursive: true, mode: 0o700 });
  if (process.platform === 'win32') return withHelperLock(path, work, timeoutMs, onWait, signal);
  const release = await acquire(path, timeoutMs, onWait, signal);
  try { return await work(); }
  finally { await release(); }
}

/** Tries the lock until it is free, the time is up (LockBusy) or the wait is cancelled; returns its release. */
async function acquire(path: string, timeoutMs: number, onWait?: () => void, signal?: AbortSignal): Promise<() => Promise<void>> {
  const end = Date.now() + timeoutMs;
  let waiting: NodeJS.Timeout | undefined;
  try {
    for (;;) {
      throwIfCancelled(signal);
      const release = await tryLock(path);
      if (release) return release;
      if (onWait && !waiting) waiting = setTimeout(onWait, 1000);
      if (Date.now() >= end) throw new LockBusy(`operation is busy; timed out waiting for ${path}`);
      await pause(Math.min(POLL_MS, Math.max(0, end - Date.now())), signal);
    }
  } finally {
    clearTimeout(waiting);
  }
}

/** Waits `ms`, or rejects with Cancelled as soon as `signal` aborts. */
function pause(ms: number, signal?: AbortSignal): Promise<void> {
  return new Promise((yes, no) => {
    const onAbort = () => { clearTimeout(timer); no(new Cancelled()); };
    const timer = setTimeout(() => { signal?.removeEventListener('abort', onAbort); yes(); }, ms);
    signal?.addEventListener('abort', onAbort, { once: true });
  });
}

/** One try: the release of the lock if it was free, undefined if someone holds it. */
async function tryLock(path: string): Promise<(() => Promise<void>) | undefined> {
  if (process.platform === 'darwin') {
    let fh: FileHandle;
    try {
      fh = await open(path, constants.O_RDWR | constants.O_CREAT | constants.O_NONBLOCK | O_EXLOCK, 0o600);
    } catch (e) {
      if ((e as NodeJS.ErrnoException).code === 'EAGAIN' || (e as NodeJS.ErrnoException).code === 'EWOULDBLOCK') return undefined;
      throw e;
    }
    // Run as root (an administrator's sudo): the lock file belongs to whoever owns its directory
    if (process.getuid?.() === 0) {
      try { const parent = await stat(dirname(path)); await fh.chown(parent.uid, parent.gid); }
      catch (e) { await fh.close(); throw e; }
    }
    return () => fh.close();
  }
  if (process.platform === 'linux') {
    // The name carries the user ID, so other accounts on this computer never collide with it by accident
    const name = createHash('sha256').update(resolve(path)).digest('hex');
    const server = createServer((socket) => socket.destroy());
    const bound = await new Promise<boolean>((yes, no) => {
      server.once('error', (e: NodeJS.ErrnoException) => (e.code === 'EADDRINUSE' ? yes(false) : no(e)));
      server.listen(`\0fnkcsh-lock-${process.getuid?.() ?? 0}-${name}`, () => yes(true));
    });
    if (!bound) return undefined;
    // A held lock alone does not keep the process alive
    server.unref();
    return () => new Promise<void>((yes) => server.close(() => yes()));
  }
  throw new Error(`locks are not supported on ${process.platform}`);
}

/** Windows: a named mutex held by a PowerShell helper for as long as `work` runs. */
async function withHelperLock<T>(
  path: string, work: () => Promise<T>, timeoutMs: number, onWait?: () => void, signal?: AbortSignal,
): Promise<T> {
  const name = createHash('sha256').update(resolve(path).toLowerCase()).digest('hex');
  const script = `$m = [Threading.Mutex]::new($false, 'Local\\fnkcsh-${name}'); $held = $false
try {
  try {
    $held = $m.WaitOne(0)
    if (-not $held) { [Console]::Out.WriteLine('waiting'); [Console]::Out.Flush(); $held = $m.WaitOne(${Math.ceil(timeoutMs)}) }
  } catch [Threading.AbandonedMutexException] { $held = $true }
  if (-not $held) { throw 'operation is busy; timed out waiting for lock' }
  [Console]::Out.WriteLine('locked'); [Console]::Out.Flush(); [Console]::In.ReadToEnd() | Out-Null
} finally { if ($held) { $m.ReleaseMutex() }; $m.Dispose() }`;
  const child = spawn('powershell.exe', ['-NoProfile', '-NonInteractive', '-Command', script], { windowsHide: true });
  child.stdin.on('error', () => {});
  let stderr = '';
  child.stderr.on('data', (b: Buffer) => { stderr = (stderr + b.toString()).slice(-4096); });
  let released = false;
  const closed = new Promise<void>((resolveClosed) => child.once('close', () => resolveClosed()));
  let waiting: NodeJS.Timeout | undefined;
  let acquired = false;
  let onAbort: (() => void) | undefined;
  try {
    await new Promise<void>((yes, no) => {
      // Only while waiting: ending the helper after it took the lock would leave `work` without exclusion
      onAbort = () => { if (acquired) return; child.kill(); no(new Cancelled()); };
      signal?.addEventListener('abort', onAbort, { once: true });
      if (signal?.aborted) onAbort();
      child.once('error', no);
      // The helper's timeout (PowerShell prints its own lines): only its message matters
      child.once('close', () => no(/operation is busy/.test(stderr)
        ? new LockBusy('operation is busy; timed out waiting for lock')
        : new Error(stderr.trim() || 'lock helper exited before acquiring the lock')));
      // Line protocol: an optional `waiting` (the lock was busy at the first try), then `locked`
      let out = '';
      const onData = (b: Buffer) => {
        out += b.toString();
        let nl: number;
        while ((nl = out.indexOf('\n')) >= 0) {
          const line = out.slice(0, nl).trim();
          out = out.slice(nl + 1);
          if (line === 'waiting') { if (onWait && !waiting) waiting = setTimeout(onWait, 1000); continue; }
          child.stdout.removeListener('data', onData);
          if (line !== 'locked') return no(new Error('invalid lock response'));
          acquired = true;
          return yes();
        }
      };
      child.stdout.on('data', onData);
    }).finally(() => { clearTimeout(waiting); if (onAbort) signal?.removeEventListener('abort', onAbort); });
    // Unexpected loss of the kernel lock must not leave a mutation running without exclusion.
    const lost = () => { if (!released) onLockLost(path); };
    child.once('exit', lost);
    try { return await work(); }
    finally { released = true; child.removeListener('exit', lost); }
  } finally {
    released = true;
    child.stdin.end();
    await closed;
  }
}
