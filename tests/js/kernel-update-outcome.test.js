/* KERNEL-UPDATE-EDGES-1, edge 3: what happened to the kernel update of a
 * Linux machine, as the side panel of the machine and the saved migration
 * record say it.
 *
 * Every rollback writes captured.kernelUpdate.putBackUtc, and a restore from
 * the copy Before the migration puts the old kernel back too, but no page read
 * them: a machine that went back read as if its kernel update stood.
 *
 * RUN, not read: help.js kernelUpdateOutcome and kernelUpdateWords with the
 * cases of tests/fixtures/kernel-update-outcomes.json - the cases the engine
 * (Get-VmfKernelUpdateStanding, Get-VmfKernelUpdateWords) is held to in
 * tests/unit/KernelUpdate.Tests.ps1 - then the panel line of migrations.js and
 * the record of reports.js.
 */
'use strict';
const { pageSource } = require('./_page-source');
const fs = require('fs');
const path = require('path');
const { lift, liftConst, test, eq, ok, run } = require('./_harness');

const REPO = path.join(__dirname, '..', '..');
const FIX = JSON.parse(fs.readFileSync(path.join(REPO, 'tests', 'fixtures', 'kernel-update-outcomes.json'), 'utf8')).cases;

// The words are the ones help.js declares (tests/js/_kernel-update.js takes
// its TEXT block), so a change to a sentence there is the change this test sees.
const HELP = pageSource(path.join(REPO, 'src', 'dashboard', 'help.js'));
const H = require('./_kernel-update').kernelUpdateHelp();


test('RUN: every shared case gives its outcome and its words', () => {
  ok(FIX.length >= 13, 'the fixture loaded');
  for (const c of FIX) {
    const o = H.kernelUpdateOutcome(c.kernelUpdate, c.restore);
    eq(o, c.outcome, c.why);
    eq(H.kernelUpdateWords(o, c.kernelUpdate?.kernelBefore, c.kernelUpdate?.kernelAfter), c.words, c.why);
  }
});

test('RUN: help.js hands both to the pages', () => {
  const exported = HELP.slice(HELP.lastIndexOf('window.VmfHelp'));
  ok(/\bkernelUpdateOutcome\b/.test(exported), 'kernelUpdateOutcome is on VmfHelp');
  ok(/\bkernelUpdateWords\b/.test(exported), 'kernelUpdateWords is on VmfHelp');
});

test('RUN: the side panel line reads the state document of the machine', () => {
  globalThis.VmfHelp = Object.assign(globalThis.VmfHelp ?? {}, H);
  const line = lift('migrations.html', 'kernelUpdateLine');
  const back = FIX.find(c => c.outcome === 'updatedRolledBack');
  const restored = FIX.find(c => c.outcome === 'updatedRestored');
  eq(line({ captured: { kernelUpdate: back.kernelUpdate } }), back.words, 'a machine the rollback put back');
  eq(line({ captured: { kernelUpdate: restored.kernelUpdate }, restore: restored.restore }), restored.words, 'a machine a person restored');
  eq(line({ captured: {} }), '', 'no kernel update, no line');
  eq(line(null), '', 'no state document, no line');
});

test('RUN: the side panel shows the line, escaped, beside the placement line', () => {
  const MIG = pageSource(path.join(REPO, 'src', 'dashboard', 'migrations.html'));
  ok(/const kernelLine = kernel \? `<p class="muted">\$\{esc\(kernel\)\}<\/p>` : '';/.test(MIG), 'the line is escaped');
  ok(/\$\{placementLine\}\s*\$\{kernelLine\}/.test(MIG), 'the panel draws it');
});

test('RUN: the saved migration record says it for each machine', () => {
  globalThis.VmfHelp = Object.assign(globalThis.VmfHelp ?? {}, H, { disclaimerLine: 'The short line.' });
  globalThis.UX = liftConst('reports.html', 'UX');
  globalThis.esc = (v) => String(v ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const recordHtml = lift('reports.html', 'recordHtml');
  const back = FIX.find(c => c.outcome === 'updatedRolledBack');
  const machine = (name, ku) => ({ vmId: `/x/${name}`, name, wave: 'w1', state: 'MIGRATED', outcome: 'migrated',
    before: { size: 'Standard_D2s_v4' }, target: { size: 'Standard_D2s_v6' }, now: { size: 'Standard_D2s_v6', basis: 'the plan target' },
    steps: [], guestScripts: [], putBack: null, activity: [], kernelUpdate: ku });
  const rec = { schemaVersion: 6, runId: 'mig-1', generatedUtc: '2026-12-01T20:00:00Z', generatedBy: 'admin@example.com', reason: 'downloaded',
    keepUntilUtc: '2027-03-01T20:00:00Z', summary: {}, decisions: [], runActivity: [],
    machines: [machine('lin', { outcome: 'updatedRolledBack', kernelBefore: back.kernelUpdate.kernelBefore, kernelAfter: back.kernelUpdate.kernelAfter }),
      machine('win', null)] };
  const html = recordHtml(rec);
  ok(html.includes(esc(back.words)), 'the rolled-back machine says so');
  eq(html.split('That copy has kernel').length - 1, 1, 'a machine with no kernel update has no line');
});

run('kernel update outcome');
