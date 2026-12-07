// Errors whose kind crosses the protocol: the agent sends `code` with the message (serve.ts), the client makes the
// same class again (hostError), and callers branch on the class, never on the wording. Server and client run
// different builds during server-first upgrades, so a reworded message must not change what a client does.
import type { ImageMissing } from './protocol.ts';

export type ErrorCode =
  | 'image-missing' // start: the host lacks the environment image (Reply.imageMissing)
  | 'checkout-pins' // start: the checkout pins another environment (Reply.checkoutPins)
  | 'quota' // start: the user's own limits (projects, memory): stopping a project helps
  | 'capacity' // start: the host's limits: the administrator's matter
  | 'busy' // a lock was not free in time: retrying helps
  | 'incompatible' // client and host builds cannot work together
  | 'unknown-command' // the host's fnkc-ctl predates the command
  | 'image-rejected' // install-image: the uploaded content does not match its digest or size
  | 'provenance-refused' // start: the image's provenance proof did not verify
  | 'replacement-not-ready'; // start: a replacement container runs but does not pass readiness (discard-replacement-v1)

export class CodedError extends Error {
  readonly code: ErrorCode;
  constructor(code: ErrorCode, message: string) {
    super(message);
    this.code = code;
  }
}

export class QuotaExceeded extends CodedError {
  constructor(message: string) { super('quota', message); }
}
export class HostCapacity extends CodedError {
  constructor(message: string) { super('capacity', message); }
}
export class LockBusy extends CodedError {
  constructor(message: string) { super('busy', message); }
}
export class Incompatible extends CodedError {
  constructor(message: string) { super('incompatible', message); }
}
export class UnknownCommand extends CodedError {
  constructor(message: string) { super('unknown-command', message); }
}
export class ImageRejected extends CodedError {
  constructor(message: string) { super('image-rejected', message); }
}
export class ProvenanceRefused extends CodedError {
  constructor(message: string) { super('provenance-refused', message); }
}

/**
 * A container that replaces the project's previous one (new pin, fnkc-ctl update) started but did not pass readiness;
 * the message ends with the tail of its readiness log. The client may offer Discard and retry: the start again with
 * StartRequest.discardReplacement (hosts with discard-replacement-v1).
 */
export class ReplacementNotReady extends CodedError {
  constructor(message: string) { super('replacement-not-ready', message); }
}

/** Thrown by start when the pinned image is not on the host: the client sends it (install-image), then retries. */
export class EnvironmentImageMissing extends CodedError {
  readonly missing: ImageMissing;
  constructor(missing: ImageMissing) {
    super('image-missing', `environment image ${missing.image} (${missing.arch}) is not on this host yet`);
    this.missing = missing;
  }
}

/** The existing checkout pins another environment than the request named: the client chooses again for this one. */
export class CheckoutPinsOther extends CodedError {
  readonly pinned: string;
  constructor(pinned: string) {
    super('checkout-pins', `the checkout on the host pins ${pinned}`);
    this.pinned = pinned;
  }
}

const CLASSES: Partial<Record<ErrorCode, new (message: string) => CodedError>> = {
  quota: QuotaExceeded, capacity: HostCapacity, busy: LockBusy, incompatible: Incompatible,
  'unknown-command': UnknownCommand, 'image-rejected': ImageRejected, 'provenance-refused': ProvenanceRefused,
  'replacement-not-ready': ReplacementNotReady,
};

/**
 * Hosts from before error codes send only the message: their wording is read, once and only here. New wording needs
 * no entry: it comes with a code.
 */
function legacyCode(message: string): ErrorCode | undefined {
  if (/unknown agent command/.test(message)) return 'unknown-command';
  if (/project quota reached|memory budget exceeded/.test(message)) return 'quota';
  if (/admits no project starts|host capacity/.test(message)) return 'capacity';
  if (/operation is busy|timed out waiting for/.test(message)) return 'busy';
  if (/incompatible protocol/.test(message)) return 'incompatible';
  if (/image upload: .*(does not match|wrong size)/.test(message)) return 'image-rejected';
  if (/provenance verification failed|manifest sent for .* does not match its digest/.test(message)) return 'provenance-refused';
  return undefined;
}

/** The tag fnkc-ctl writes its journal lines under on a host (server/fnkc-ctl FNKC_LOG_TAG). */
export const HOST_LOG_TAG = 'fnkc-ctl-sh';

/** Whether a failed reply is the host's own fault: an internal error, or a failure whose details only its journal has. */
export function isHostFault(error: string): boolean {
  return /^internal error\b|\(details in the server journal\)/.test(error);
}

/** journalctl's time format, in UTC: 2026-12-02 21:03:04 UTC. */
function journalTime(d: Date): string {
  return `${d.toISOString().slice(0, 19).replace('T', ' ')} UTC`;
}

/**
 * A request that failed on the host for a reason the analyst cannot fix (isHostFault). It carries what the
 * administrator needs to find the request in the host's journal; report() is what "Copy for the Administrator" copies.
 */
export class HostFault extends Error {
  readonly host: string;
  readonly hostMessage: string;
  readonly request: string;
  readonly started: Date;
  readonly ended: Date;
  constructor(message: string, host: string, request: string, started: Date, ended: Date, hostMessage = message) {
    super(message);
    this.host = host;
    this.hostMessage = hostMessage;
    this.request = request;
    this.started = started;
    this.ended = ended;
  }

  report(): string {
    const since = journalTime(new Date(this.started.getTime() - 60_000));
    const until = journalTime(new Date(this.ended.getTime() + 60_000));
    return [
      `FNKC Projects SH: a request failed on the server '${this.host}'.`,
      `Request: ${this.request}`,
      `Time: ${journalTime(this.ended)}`,
      `Error: ${this.message}`,
      `Server log: journalctl -t ${HOST_LOG_TAG} --since '${since}' --until '${until}'`,
    ].join('\n');
  }
}

/** The error a host's failed reply stands for: its class by `code` (or, from an older host, by its wording). */
export function hostError(message: string, code?: string, raw = message): Error {
  const known = code && code in CLASSES ? (code as ErrorCode) : code ? undefined : legacyCode(raw);
  const Class = known && CLASSES[known];
  const e = Class ? new Class(message) : new Error(message);
  // The host's own wording, without the client's "host '<name>': " prefix, for callers that read what the host said
  Object.defineProperty(e, 'hostMessage', { value: raw, enumerable: false, writable: true });
  return e;
}
