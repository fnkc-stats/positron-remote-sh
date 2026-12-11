const assert = require('node:assert/strict');
const { realpathSync } = require('node:fs');
const { dirname } = require('node:path');
const vscode = require('vscode');

exports.run = async () => {
  const extension = vscode.extensions.getExtension('fnkc-stats.fnkcsh-projects');
  assert.ok(extension, 'installed FNKC Projects SH extension is available');
  assert.equal(dirname(realpathSync(extension.extensionPath)), realpathSync(process.env.FNKC_SMOKE_EXTENSIONS_DIR));
  assert.equal(extension.packageJSON.version, process.env.FNKC_SMOKE_VERSION, 'installed extension version');
  await extension.activate();
  assert.ok(extension.isActive, 'packaged extension activated');

  const commands = extension.packageJSON.contributes.commands.map(({ command }) => command);
  const registered = new Set(await vscode.commands.getCommands());
  for (const command of commands) assert.ok(registered.has(command), `missing command: ${command}`);
  await vscode.commands.executeCommand('fnkcshProjects.showLog');
  const { version } = extension.packageJSON;
  console.log(`VSIX ${version} activated in VS Code ${vscode.version} with ${commands.length} commands`);
};
