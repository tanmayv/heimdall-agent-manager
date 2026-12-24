// Build-time check of the sandbox tool catalog (src/bridge/sandbox_tools.json)
// against the image being built: every listed path exists, and every match of
// every glob is listed, so the bridge's masks cover each copy of a tool. A
// base-image bump (say Python 3.14 -> 3.15) fails the build here instead of
// leaving an unmasked interpreter in the box.
//
//   node check-tools.js /etc/heimdall/sandbox-tools.json
'use strict';
const fs = require('fs');
const path = require('path');

const catalog = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
let failed = false;
const fail = (msg) => { console.error('sandbox-tools: ' + msg); failed = true; };

// Only "<dir>/<prefix>*" globs: enough for versioned names, nothing to misread.
function expand(glob) {
  const dir = path.dirname(glob);
  const base = path.basename(glob);
  if (!base.endsWith('*') || base.indexOf('*') !== base.length - 1 || dir.includes('*')) {
    fail(`unsupported glob ${glob}`);
    return [];
  }
  const prefix = base.slice(0, -1);
  let names = [];
  try { names = fs.readdirSync(dir); } catch { return []; }
  return names.filter((n) => n.startsWith(prefix)).map((n) => path.join(dir, n));
}

const names = new Set();
for (const tool of catalog.tools) {
  if (names.has(tool.name)) fail(`duplicate tool ${tool.name}`);
  names.add(tool.name);
  const listed = new Set(tool.paths);
  for (const p of tool.paths) {
    if (p.includes(':') || !p.startsWith('/')) fail(`${tool.name}: path ${p} must be absolute and colon-free`);
    try { fs.lstatSync(p); } catch { fail(`${tool.name}: ${p} is not in the image`); }
  }
  for (const g of tool.globs || []) {
    for (const match of expand(g)) {
      if (!listed.has(match)) fail(`${tool.name}: ${match} matches ${g} but is not listed (it would stay unmasked)`);
    }
  }
}
for (const d of catalog.default) if (!names.has(d)) fail(`default tool ${d} is not in the catalog`);
if (failed) process.exit(1);
console.log(`sandbox-tools: ${names.size} tools checked`);
