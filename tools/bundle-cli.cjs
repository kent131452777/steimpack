'use strict';

const fs = require('node:fs');
const path = require('node:path');

function build(corePath, outputPath) {
  const root = path.resolve(__dirname, '..');
  const read = file => fs.readFileSync(file, 'utf8').replace(/^#![^\r\n]*[\r\n]+/, '');
  const licenses = [
    ['SteimPack', 'LICENSE'],
    ['MoonBit core', 'third_party/moonbit-core/LICENSE'],
    ['MoonBit core notices', 'third_party/moonbit-core/NOTICE'],
  ].map(([name, file]) => `${name}\n\n${read(path.join(root, file)).trimEnd()}`).join('\n\n');
  const core = read(corePath);
  const adapter = read(path.join(root, 'cli/cli.cjs'));
  const source = `#!/usr/bin/env node
/*\n${licenses.replaceAll('*/', '* /')}\n*/
'use strict';

function loadModule(factory) {
  const destination = { exports: {} };
  factory(destination, destination.exports);
  return destination.exports;
}

const core = loadModule(function (module, exports) {
${core}
});
const adapter = loadModule(function (module, exports) {
${adapter}
});

function runCli(argv, io) {
  return adapter.runCli(argv, core, io);
}

module.exports = { runCli };
if (require.main === module) {
  runCli(process.argv.slice(2)).catch(error => {
    process.stderr.write('steimpack: ' + (error?.message || String(error)) + '\\n');
    process.exitCode = 1;
  });
}
`;
  fs.mkdirSync(path.dirname(outputPath), { recursive: true });
  fs.writeFileSync(outputPath, source, { mode: 0o755 });
}

if (process.argv.length !== 4) {
  process.stderr.write('Usage: node tools/bundle-cli.cjs COMPILED_CORE.js OUTPUT.cjs\n');
  process.exitCode = 2;
} else {
  build(process.argv[2], process.argv[3]);
}
