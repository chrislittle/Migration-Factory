/* KERNEL-UPDATE-EDGES-1: the real kernel update rule of help.js
 * (kernelUpdateOutcome, kernelUpdateWords), with the words help.js declares
 * in its TEXT block. The side panel of a machine calls it, so every test that
 * draws the panel hands it these, never a copy of the words.
 */
'use strict';
const path = require('path');
const { pageSource } = require('./_page-source');
const { extract } = require('./_harness');

let cached = null;

/** { kernelUpdateOutcome, kernelUpdateWords, TEXT }, from help.js. */
function kernelUpdateHelp() {
  if (cached) { return cached; }
  const help = pageSource(path.join(__dirname, '..', '..', 'src', 'dashboard', 'help.js'));
  const m = help.match(/\n {2}const TEXT = (\{[\s\S]*?\n {2}\});/);
  if (!m) { throw new Error('TEXT is not declared in help.js'); }
  // kernelUpdateWords reads TEXT by name: it gets the TEXT of help.js in its
  // own scope, so a TEXT that a test puts on the global object is not read.
  const bodies = ['kernelUpdateOutcome', 'kernelUpdateWords'].map(n => extract('help.js', n)).join('\n');
  // eslint-disable-next-line no-eval
  cached = eval(`(function () { const TEXT = (${m[1]}); ${bodies}\nreturn { kernelUpdateOutcome, kernelUpdateWords, TEXT }; })()`);
  return cached;
}

module.exports = { kernelUpdateHelp };
