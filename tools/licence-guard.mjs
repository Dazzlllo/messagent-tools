#!/usr/bin/env node
// SPDX-License-Identifier: AGPL-3.0-only
/**
 * Licence evidence check for messagent-tools.
 *
 * The repository must carry the full AGPLv3 text, a NOTICE that names the project licence and the
 * upstream components, the licence matrix, the upstream licence texts and the SPDX identifier on
 * every project source file.
 *
 * usage: node tools/licence-guard.mjs
 */
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const errors = [];

function read(rel) {
  return fs.readFileSync(path.join(ROOT, rel), 'utf8');
}

function requireFile(rel, marker, description) {
  const file = path.join(ROOT, rel);
  if (!fs.existsSync(file)) {
    errors.push(`${rel} is missing — ${description}`);
    return;
  }
  const text = fs.readFileSync(file, 'utf8');
  if (text.length < 40) {
    errors.push(`${rel} looks incomplete — ${description}`);
    return;
  }
  if (marker && !marker.test(text)) {
    errors.push(`${rel} does not contain the expected ${description}`);
  }
}

function checkOwnLicence() {
  requireFile('LICENSE', /GNU AFFERO GENERAL PUBLIC LICENSE/i, 'AGPLv3 licence text');
  requireFile('LICENSE', /Version 3/, 'AGPLv3 version line');
  requireFile('LICENSE', /END OF TERMS AND CONDITIONS/, 'full AGPLv3 terms');
  requireFile('NOTICE', /AGPL-3\.0-only/, 'project licence identifier');
  requireFile('NOTICE', /opencode/i, 'opencode component');
  requireFile('NOTICE', /Bun/, 'Bun component');
  requireFile('NOTICE', /ripgrep/i, 'ripgrep component');
  requireFile('NOTICE', /Node\.js/i, 'Node.js component');
  requireFile('NOTICE', /Arch Linux ARM/i, 'Arch Linux ARM component');
  requireFile('docs/LICENSE-MATRIX.md', /opencode/i, 'opencode row');
  requireFile('docs/LICENSE-MATRIX.md', /Bun/, 'Bun row');
  requireFile('docs/LICENSE-MATRIX.md', /ripgrep/i, 'ripgrep row');
  requireFile('docs/LICENSE-MATRIX.md', /Node\.js/i, 'Node.js row');
  requireFile('docs/LICENSE-MATRIX.md', /Arch Linux ARM/i, 'Arch Linux ARM row');
  requireFile('README.md', /NOTICE/, 'NOTICE reference');
  requireFile('README.md', /LICENSE-MATRIX\.md/, 'licence matrix reference');
  requireFile('README.md', /third-party\//, 'third-party licence reference');
}

function checkThirdPartyTexts() {
  requireFile('third-party/README.md', /Arch Linux ARM/i, 'Arch Linux ARM note');
  requireFile('third-party/opencode/LICENSE', /MIT License/, 'opencode MIT licence');
  requireFile('third-party/bun/LICENSE.md', /Bun itself is MIT-licensed/, 'Bun licence');
  requireFile('third-party/bun/LICENSE.md', /JavaScriptCore/, 'Bun JavaScriptCore notice');
  requireFile('third-party/bun/LICENSE.md', /LGPL-2/, 'Bun LGPL-2 notice');
  requireFile('third-party/ripgrep/UNLICENSE', /public domain/i, 'ripgrep Unlicense');
  requireFile('third-party/ripgrep/LICENSE-MIT', /MIT License/, 'ripgrep MIT licence');
  requireFile('third-party/node/LICENSE', /Node\.js is licensed for use/i, 'Node.js licence');
}

function isProjectSource(file) {
  return ['.sh', '.py', '.mjs', '.ts', '.yml', '.yaml'].includes(path.extname(file));
}

function checkSourceHeaders() {
  const ignored = new Set(['.git', '.cache', 'node_modules', 'dist', 'third-party']);
  const files = [];
  const walk = (directory) => {
    for (const entry of fs.readdirSync(directory, { withFileTypes: true })) {
      if (entry.isDirectory()) {
        if (!ignored.has(entry.name)) walk(path.join(directory, entry.name));
        continue;
      }
      if (isProjectSource(entry.name)) files.push(path.join(directory, entry.name));
    }
  };
  walk(ROOT);
  if (files.length === 0) errors.push('no project source files found for SPDX checks');
  for (const file of files) {
    const text = fs.readFileSync(file, 'utf8');
    if (!text.includes('SPDX-License-Identifier: AGPL-3.0-only')) {
      errors.push(`${path.relative(ROOT, file)} has no AGPL-3.0-only SPDX identifier`);
    }
  }
}

checkOwnLicence();
checkThirdPartyTexts();
checkSourceHeaders();

console.log(`Licence check (AGPL-3.0-only + upstream notices): ${errors.length} issue(s)`);
for (const error of errors) console.log('  ' + error);
console.log(errors.length === 0
  ? '\nPASS — licence, NOTICE, component matrix, upstream texts and source headers are present'
  : '\nFAIL — fix the licence evidence before building');
process.exit(errors.length === 0 ? 0 : 1);
