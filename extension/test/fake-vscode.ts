// A stand-in for the vscode module, so tests can run the extension (src/extension.ts) without Positron: the test
// bundle maps "vscode" to this file (package.json, npm test). It records what the extension shows and answers its
// questions with what a test puts into `ui`.
import { mkdirSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';

type Handler = (...args: unknown[]) => unknown;

/** What the extension asked and showed, and the answers a test gives. */
export const ui = {
  /** Answer for showQuickPick: the item to pick (undefined: the user cancels). */
  quickPick: (_items: { label: string; description?: string }[], _opts: { title?: string }) => undefined as unknown,
  /** Answer for showInformationMessage: one of the buttons, or undefined. */
  info: (_message: string, _buttons: string[], _options?: { modal?: boolean; detail?: string }) => undefined as string | undefined,
  inputBox: (_opts: { title?: string; value?: string }) => undefined as string | undefined,
  /** Whether the user cancels a cancellable progress (by its title) right away. */
  cancelProgress: (_title: string) => false,
  /** The Cancel buttons of the cancellable progresses shown, for a test to press later. */
  cancels: [] as (() => void)[],
  /** Answer for showWarningMessage: one of the buttons, or undefined. */
  warning: (_message: string, _buttons: string[], _options?: { modal?: boolean; detail?: string }) => undefined as string | undefined,
  /** Documents the extension showed through its content providers: uri path -> text. */
  documents: new Map<string, string>(),
  shown: [] as { kind: 'info' | 'warning' | 'error'; message: string }[],
  clipboard: '',
  opened: [] as string[],
  /** Commands of Positron itself the extension ran (install, reload), with their arguments. */
  ran: [] as { id: string; args: unknown[] }[],
  settings: {} as Record<string, unknown>,
  /** Context keys the extension set (setContext). */
  context: {} as Record<string, unknown>,
  /** Answer for showOpenDialog: the chosen file path, or undefined (cancelled). */
  openDialog: () => undefined as string | undefined,
  workspaceFolders: undefined as { uri: Uri; name: string; index: number }[] | undefined,
  /** What a command run in a terminal does: its exit code and output (it may change the test's stub tools first). */
  terminal: (_command: string) => ({ exitCode: 0, output: '' }) as { exitCode?: number; output: string },
  /** Whether terminals get shell integration (exit codes and output); without it a command is only typed in. */
  shellIntegration: true,
  /** Commands run (or typed) in terminals, with the terminal's options. */
  terminals: [] as { command: string; options: { name?: string; shellPath?: string } }[],
  reset() {
    this.terminal = () => ({ exitCode: 0, output: '' });
    this.shellIntegration = true;
    this.terminals = [];
    this.quickPick = () => undefined;
    this.info = () => undefined;
    this.inputBox = () => undefined;
    this.cancelProgress = () => false;
    this.cancels = [];
    this.warning = () => undefined;
    this.documents = new Map();
    this.shown = [];
    this.clipboard = '';
    this.opened = [];
    this.ran = [];
    this.settings = {};
    this.openDialog = () => undefined;
    this.workspaceFolders = undefined;
  },
};

export class Uri {
  readonly scheme: string;
  readonly authority: string;
  readonly path: string;
  constructor(scheme: string, authority: string, path: string) { this.scheme = scheme; this.authority = authority; this.path = path; }
  get fsPath() { return this.path; }
  static file(p: string) { return new Uri('file', '', p); }
  static parse(s: string) { const u = new URL(s); return new Uri(u.protocol.replace(/:$/, ''), u.host, u.pathname); }
  static from(c: { scheme: string; authority?: string; path?: string }) { return new Uri(c.scheme, c.authority ?? '', c.path ?? ''); }
  static joinPath(base: Uri, ...parts: string[]) { return new Uri(base.scheme, base.authority, join(base.path, ...parts)); }
  toString() { return `${this.scheme}://${this.authority}${this.path}`; }
}

/** The panels the extension created, by view id: their data providers, for tests to walk. */
export const trees = new Map<string, { provider: unknown; view: { badge: unknown; message?: string } }>();

const registered = new Map<string, Handler>();
export const commands = {
  registerCommand(id: string, fn: Handler) {
    if (registered.has(id)) throw new Error(`command registered twice: ${id}`);
    registered.set(id, fn);
    return { dispose: () => registered.delete(id) };
  },
  async executeCommand(id: string, ...args: unknown[]) {
    if (id === 'setContext') { ui.context[String(args[0])] = args[1]; return; }
    if (id === 'vscode.openFolder') { ui.opened.push(String(args[0])); ui.ran.push({ id, args }); return; }
    if (id.startsWith('workbench.')) { ui.ran.push({ id, args }); return; }
    if (id.startsWith('markdown.')) {
      const u = args[0] as Uri;
      // As VS Code: an open document keeps its text until its provider says it changed
      if (!ui.documents.has(u.path)) ui.documents.set(u.path, String(providers.get(u.scheme)?.provideTextDocumentContent(u) ?? ''));
      ui.ran.push({ id, args });
      return;
    }
    const fn = registered.get(id);
    if (!fn) throw new Error(`command not found: ${id}`);
    return fn(...args);
  },
  /** For tests: the ids the extension registered. */
  registered: () => [...registered.keys()],
};

const disposable = { dispose() {} };
const outputChannel = { info() {}, warn() {}, error() {}, show() {}, dispose() {}, appendLine() {} };

export const window = {
  createOutputChannel: () => outputChannel,
  showQuickPick: async (items: unknown, opts: { title?: string } = {}) => ui.quickPick(await items as { label: string }[], opts),
  showInputBox: async (opts: { title?: string; value?: string }) => ui.inputBox(opts),
  showInformationMessage: async (message: string, ...rest: unknown[]) => {
    ui.shown.push({ kind: 'info', message });
    const options = typeof rest[0] === 'object' && rest[0] !== null ? rest.shift() as { modal?: boolean; detail?: string } : undefined;
    return ui.info(message, rest as string[], options);
  },
  showWarningMessage: async (message: string, ...rest: unknown[]) => {
    ui.shown.push({ kind: 'warning', message });
    const options = typeof rest[0] === 'object' && rest[0] !== null ? rest.shift() as { modal?: boolean; detail?: string } : undefined;
    return ui.warning(message, rest as string[], options);
  },
  showOpenDialog: async () => { const p = ui.openDialog(); return p ? [Uri.file(p)] : undefined; },
  showErrorMessage: async (message: string) => { ui.shown.push({ kind: 'error', message }); return undefined; },
  withProgress: async (opts: { title?: string; cancellable?: boolean }, fn: (p: { report(v: unknown): void }, t: { onCancellationRequested(f: () => void): void }) => unknown) =>
    fn({ report() {} }, { onCancellationRequested(f) {
      if (!opts.cancellable) return;
      ui.cancels.push(f);
      if (ui.cancelProgress(opts.title ?? '')) f();
    } }),
  createTreeView: (id: string, opts: { treeDataProvider: unknown }) => {
    const view = { visible: false, badge: undefined as unknown, message: undefined as string | undefined, dispose() {}, onDidChangeVisibility: () => disposable };
    trees.set(id, { provider: opts.treeDataProvider, view });
    return view;
  },
  onDidChangeWindowState: () => disposable,
  createStatusBarItem: () => ({ show() {}, dispose() {} }),
  createTerminal: (options: { name?: string; shellPath?: string } = {}) => {
    const terminal = {
      show() {}, dispose() {},
      sendText(command: string) { ui.terminals.push({ command, options }); },
      shellIntegration: undefined as unknown,
    };
    // Like Positron: shell integration arrives a moment after the terminal opens, if the shell supports it
    setTimeout(() => {
      const integration = {
        executeCommand(command: string) {
          ui.terminals.push({ command, options });
          const result = ui.terminal(command);
          const execution = { commandLine: { value: command }, async *read() { yield result.output; } };
          setTimeout(() => { for (const l of [...terminalEnd]) l({ execution, exitCode: result.exitCode, terminal }); }, 0);
          return execution;
        },
      };
      if (!ui.shellIntegration) return;
      terminal.shellIntegration = integration;
      for (const l of [...terminalIntegration]) l({ terminal, shellIntegration: integration });
    }, 0);
    return terminal;
  },
  onDidChangeTerminalShellIntegration: (l: (e: unknown) => void) => listen(terminalIntegration, l),
  onDidEndTerminalShellExecution: (l: (e: unknown) => void) => listen(terminalEnd, l),
  onDidCloseTerminal: () => disposable,
};

const terminalIntegration = new Set<(e: unknown) => void>();
const terminalEnd = new Set<(e: { execution: unknown; exitCode?: number; terminal: unknown }) => void>();
function listen<T>(set: Set<T>, l: T) { set.add(l); return { dispose: () => set.delete(l) }; }

type ContentProvider = { provideTextDocumentContent(u: Uri): string; onDidChange?: (l: (u: Uri) => void) => unknown };
const providers = new Map<string, ContentProvider>();

export const workspace = {
  registerTextDocumentContentProvider(scheme: string, p: ContentProvider) {
    providers.set(scheme, p);
    p.onDidChange?.((u) => { if (ui.documents.has(u.path)) ui.documents.set(u.path, String(p.provideTextDocumentContent(u))); });
    return { dispose: () => providers.delete(scheme) };
  },
  get workspaceFolders() { return ui.workspaceFolders; },
  getConfiguration: () => ({
    inspect: (k: string) => ({ globalValue: ui.settings[k] }),
    get: (k: string, d?: unknown) => ui.settings[k] ?? d,
    update: async (k: string, v: unknown) => { ui.settings[k] = v; },
  }),
  onDidChangeConfiguration: () => disposable,
  createFileSystemWatcher: () => ({ onDidCreate: () => disposable, onDidChange: () => disposable, onDidDelete: () => disposable, dispose() {} }),
  saveAll: async () => true,
  fs: {
    stat: async (u: Uri) => statSync(u.fsPath),
    readFile: async (u: Uri) => readFileSync(u.fsPath),
    writeFile: async (u: Uri, data: Uint8Array) => { mkdirSync(dirname(u.fsPath), { recursive: true }); writeFileSync(u.fsPath, data); },
  },
};

export const env = {
  appRoot: '',
  clipboard: { writeText: async (t: string) => { ui.clipboard = t; } },
  openExternal: async (u: Uri) => { ui.opened.push(u.toString()); return true; },
};

export class TreeItem {
  label: unknown;
  collapsibleState?: number;
  constructor(label: unknown, collapsibleState?: number) { this.label = label; this.collapsibleState = collapsibleState; }
}
export class ThemeIcon {
  id: string;
  color?: unknown;
  constructor(id: string, color?: unknown) { this.id = id; this.color = color; }
}
export class ThemeColor {
  id: string;
  constructor(id: string) { this.id = id; }
}
export class MarkdownString {
  value: string;
  constructor(value = '') { this.value = value; }
}
export class EventEmitter<T> {
  private listeners: ((e: T) => void)[] = [];
  event = (l: (e: T) => void) => { this.listeners.push(l); return disposable; };
  fire(e: T) { for (const l of this.listeners) l(e); }
  dispose() {}
}
export class RelativePattern {
  base: unknown;
  pattern: string;
  constructor(base: unknown, pattern: string) { this.base = base; this.pattern = pattern; }
}
export const ProgressLocation = { Notification: 15, Window: 10 };
export const TreeItemCollapsibleState = { None: 0, Collapsed: 1, Expanded: 2 };
export const ViewColumn = { Active: -1, Beside: -2 };
export const StatusBarAlignment = { Left: 1, Right: 2 };
export const ConfigurationTarget = { Global: 1 };
export const QuickPickItemKind = { Separator: -1, Default: 0 };
