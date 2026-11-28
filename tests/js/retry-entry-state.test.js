/* RETRY-STALE-FAILURE-1: where Try this machine again starts the machine
 * again, Verifying only or Checking, decided the same way on the page and in
 * the engine.
 *
 * MOVE-1 of CODE-AUDIT-1: both took the newest failed entry of ANY attempt.
 * A machine whose earlier attempt failed Verifying and rolled back, and whose
 * next attempt stopped untouched, went to Verifying, and the failed Verifying
 * rolled back a machine that never moved. The page said "only its health
 * checks will be repeated". Both are held to tests/fixtures/retry-entry-state.json
 * (the engine in tests/unit/StopReasons.Tests.ps1).
 *
 * RUN, not read: the page's own retryEntryState, askResolve and retryHeld.
 */
'use strict';
const fs = require('fs');
const path = require('path');
const { liftAll, liftConst, test, eq, ok, run } = require('./_harness');

const UX_ACT = liftConst('migrations.html', 'UX_ACT');
const page = liftAll('migrations.html', ['retryEntryState', 'retryFacts', 'askResolve', 'powerOwed', 'retryHeld']);
const CASES = JSON.parse(fs.readFileSync(path.join(__dirname, '..', 'fixtures', 'retry-entry-state.json'), 'utf8')).cases;

function world() {
  const w = { modal: null };
  globalThis.UX_ACT = UX_ACT;
  globalThis.esc = (s) => String(s ?? '').replace(/</g, '&lt;');
  globalThis.ago = () => '1d ago';
  globalThis.noteField = () => ({ id: 'note' });
  globalThis.runSeg = () => 'run-1';
  globalThis.apiFetch = async () => ({});
  globalThis.stopReasons = new Map();
  globalThis.openModal = (m) => { w.modal = m; };
  return w;
}

test('the fixture loaded, with both answers in it', () => {
  ok(CASES.length >= 12, `${CASES.length} cases`);
  ok(CASES.filter(c => c.returnTo === 'VALIDATING').length >= 2, 'Verifying only is in the list');
  ok(CASES.filter(c => c.returnTo === 'PRECHECK').length >= 10, 'Checking is in the list');
});

test('RUN: every shared case gives the entry state the engine gives', () => {
  let asked = 0;
  for (const c of CASES) { eq(page.retryEntryState(c.doc), c.returnTo, c.why); asked++; }
  eq(asked, CASES.length, 'every case was asked');
});

test('RUN: the dialog says the health checks only for Verifying, and the whole move again for Checking', () => {
  for (const c of CASES) {
    const w = world();
    page.askResolve('vm-1', c.doc);
    const d = w.modal.desc;
    if (c.returnTo === 'VALIDATING') {
      ok(d.includes(esc(UX_ACT.resolveRevalidate)), `${c.why}: ${d}`);
    } else {
      ok(!d.includes(esc(UX_ACT.resolveRevalidate)), `${c.why}: the dialog must not say only the health checks: ${d}`);
      ok(d.includes(esc(UX_ACT.resolveDesc)) || d.includes(esc(UX_ACT.resolveVolumesFirst)), `${c.why}: ${d}`);
    }
  }
});

test('RUN: retryHeld judges a stale failed Verifying as the engine does - the changed stop of this attempt holds the retry', () => {
  // Attempt 1 failed Verifying on its new size; attempt 2 stopped with the
  // machine changed in a way the retry cannot mend. The engine goes to
  // Checking and refuses (Test-VmfRetryHeld). The old page read attempt 1 and
  // offered a retry of Verifying.
  const doc = { state: 'FAILED_NEEDS_ATTENTION', history: [
    { tsUtc: '2026-11-20T10:00:00Z', state: 'PRECHECK', outcome: 'ok' },
    { tsUtc: '2026-11-20T11:00:00Z', state: 'FAILED_NEEDS_ATTENTION', outcome: 'fail', reasonCode: 'validationFailedAfterConversion', machineState: 'changed' },
    { tsUtc: '2026-11-21T09:00:00Z', state: 'PRECHECK', outcome: 'ok' },
    { tsUtc: '2026-11-21T09:20:00Z', state: 'FAILED_NEEDS_ATTENTION', outcome: 'ok', reasonCode: 'rollbackDisksBeforeMoveNotMade', machineState: 'changed', powerNotPutBack: 'PowerState/starting' }] };
  eq(page.retryEntryState(doc), 'PRECHECK');
  eq(page.retryHeld(doc), true, 'held, as the engine holds it');
});

function esc(s) { return String(s ?? '').replace(/</g, '&lt;'); }

run('retry-entry-state');
