/* SCHEDULE-START-SHOWN-1: the Migrations page showed a schedule whose start
 * was on record as still scheduled.
 *
 * SCHEDULE-START-ONCE-1 keeps the start in the schedule document (state
 * 'starting' or 'started') until the service's schedule pass removes it - at
 * once, or on the next pass. The page showed every schedule document as
 * "Scheduled for" with "Cancel the scheduled start", and a cancel then got the
 * service's refusal (409): the wave started, or is starting
 * (Get-VmfScheduleStartRefusal refuses a cancel for 'starting' and 'started').
 *
 * The page now asks the state (schemas/wave-schedule.schema.json): a pending
 * schedule - or one written before the state field - shows "Scheduled for"
 * and the cancel; a start on record shows that the wave is starting, with no
 * cancel.
 *
 * RUN, not read: the page's own function.
 */
'use strict';
const { liftAll, liftConst, test, eq, ok, run } = require('./_harness');

globalThis.UX_ACT = liftConst('migrations.html', 'UX_ACT');
globalThis.esc = (s) => String(s ?? '');
const A = globalThis.UX_ACT;
// MIGRATIONS-WORDS-LAB-1: the card's time comes from scheduleTimeText.
const html = liftAll('migrations.html', ['scheduleTimeText', 'waveScheduleHtml']).waveScheduleHtml;

const base = { schemaVersion: 1, wave: 'w1', runAtUtc: '2026-11-07T02:00:00Z', scheduledUtc: '2026-11-06T20:00:00Z',
  scheduledBy: 'operator@example.com', note: 'change window', windowMinutes: null };
const pending = Object.assign({}, base, { state: 'pending' });
const starting = Object.assign({}, base, { state: 'starting', startId: '0123456789abcdef0123456789abcdef',
  startingUtc: '2026-11-07T02:01:00Z', executions: [], startedUtc: null });
const started = Object.assign({}, starting, { state: 'started', executions: ['vmf-engine-abc12'], startedUtc: '2026-11-07T02:02:00Z' });
const cancelAttr = 'data-cancelsched="w1"';

test('RUN: no schedule shows nothing', () => {
  const r = html('w1', null, true);
  eq(r.chip, '', 'no chip');
  eq(r.cancel, '', 'no cancel');
});

test('RUN: a pending schedule shows Scheduled for, the time and who set it, and the cancel', () => {
  const r = html('w1', pending, true);
  ok(r.chip.includes(A.scheduledFor), `chip says Scheduled for: ${r.chip}`);
  ok(r.chip.includes('operator@example.com'), 'chip names who set it');
  ok(!r.chip.includes(A.scheduleStarting), 'a pending schedule does not say the wave is starting');
  ok(r.cancel.includes(cancelAttr), `cancel offered: ${r.cancel}`);
  ok(r.cancel.includes(A.cancelSchedule), 'the cancel has its words');
});

test('RUN: a schedule written before the state field is pending - the service lets a cancel through', () => {
  const r = html('w1', base, true);
  ok(r.chip.includes(A.scheduledFor), 'chip says Scheduled for');
  ok(r.cancel.includes(cancelAttr), 'cancel offered');
});

test('RUN: a starting schedule says the wave is starting, and offers no cancel the service refuses', () => {
  const r = html('w1', starting, true);
  ok(r.chip.includes(A.scheduleStarting), `chip says the wave is starting: ${r.chip}`);
  ok(!r.chip.startsWith(`<span class="pill warn" title="change window">${A.scheduledFor}`), 'not shown as a schedule that waits');
  eq(r.cancel, '', 'no cancel while a start is on record');
});

test('RUN: a started schedule says the wave is starting, and offers no cancel', () => {
  const r = html('w1', started, true);
  ok(r.chip.includes(A.scheduleStarting), `chip says the wave is starting: ${r.chip}`);
  eq(r.cancel, '', 'no cancel while a start is on record');
});

// SCHEDULE-STARTING-STUCK-1: a start record a check stopped is put back to
// pending by the service (Reset-VmfScheduleStartRecord). The fixture is that
// document, held to the service's write by WaveScheduleContract.Tests.ps1.
test('RUN: a schedule the service put back after a check stopped its start shows the cancel again', () => {
  const putBack = JSON.parse(require('fs').readFileSync(require('path').join(__dirname, '..', 'fixtures', 'wave-schedule-put-back.json'), 'utf8'));
  const r = html('w1', putBack, true);
  ok(r.chip.includes(A.scheduledFor), `chip says Scheduled for: ${r.chip}`);
  ok(!r.chip.includes(A.scheduleStarting), 'it does not say the wave is starting');
  ok(r.cancel.includes(cancelAttr), `cancel offered: ${r.cancel}`);
});

test('RUN: a person who cannot operate sees the schedule and no cancel', () => {
  const r = html('w1', pending, false);
  ok(r.chip.includes(A.scheduledFor), 'chip shown');
  eq(r.cancel, '', 'no cancel without the operator role');
});

test('the starting words are a sentence of their own, in the product\'s words for a wave that is starting', () => {
  eq(A.scheduleStarting, 'The wave is starting.', 'the words the page already uses after Start (doneWave)');
  ok(A.doneWave.startsWith(A.scheduleStarting), 'one phrase for one thing');
});

/* SCHEDULE-WINDOW-LATE-START-1: a pending schedule whose time window ended
 * does not start by itself (Test-VmfWaveWindow reads the clock). The card
 * says so, with the way to start it, beside Scheduled for. The page knows the
 * start time and the window, so it can tell the end of the window; it cannot
 * tell the estimate, so it says nothing more.
 * Review (FIX FIRST): the way to start it depends on the plan. When a
 * signed-off plan starts the wave by itself (covered), Cancel the scheduled
 * start removes what the plan waits for, and the plan starts the wave in
 * about 5 minutes with no window - so the card offers only Set a new start
 * time. Cancel then Start this wave is offered only when no plan covers it. */
const windowed = Object.assign({}, pending, { windowMinutes: 60 });
const endMs = Date.parse('2026-11-07T03:00:00Z');
const startMs = Date.parse(windowed.runAtUtc);
const endedText = A.scheduleWindowEnded.replace('{time}', new Date(endMs).toLocaleString());
const newTimeAttr = 'data-newsched="w1"';

test('RUN: a wave no signed-off plan covers: the window ended, Set a new start time, or Cancel then Start this wave', () => {
  const r = html('w1', windowed, true, false, false, endMs + 60000);
  ok(r.chip.includes(endedText), `chip says the window ended: ${r.chip}`);
  ok(r.chip.includes(A.scheduleWindowEndedNow), 'and the way to start it now');
  ok(r.chip.includes(A.scheduledFor), 'it still shows when it was scheduled for');
  ok(r.newTime.includes(newTimeAttr) && r.newTime.includes(A.newStartTime), `a new start time is offered: ${r.newTime}`);
  ok(r.cancel.includes(cancelAttr), 'the cancel is there');
});

test('RUN: a later wave of a signed-off plan: the words never send the operator to Cancel, and a new time is offered', () => {
  const r = html('w1', windowed, true, false, true, endMs + 60000);
  ok(r.chip.includes(endedText), `chip says the window ended: ${r.chip}`);
  ok(!r.chip.includes(A.cancelSchedule), 'no advice to cancel: the plan would start the wave with no window');
  ok(!r.chip.includes(A.scheduleWindowEndedNow), 'no start now');
  ok(r.newTime.includes(newTimeAttr), 'Set a new start time');
});

test('RUN: at the end of the window exactly, the window ended', () => {
  ok(html('w1', windowed, true, false, true, endMs).chip.includes(endedText), 'ended at its end');
});

test('RUN: inside the window, and with no window, the card does not say the window ended', () => {
  ok(!html('w1', windowed, true, false, false, endMs - 60000).chip.includes(endedText), 'one minute before the end');
  ok(!html('w1', pending, true, false, false, endMs + 36e5).chip.includes(endedText), 'no window, no end');
  ok(!html('w1', Object.assign({}, starting, { windowMinutes: 60 }), true, false, false, endMs + 60000).chip.includes(endedText), 'a start on record is not a schedule that waits');
});

test('RUN: Set a new start time only for a due schedule with a window, that waits, for an operator', () => {
  eq(html('w1', windowed, true, false, false, startMs - 60000).newTime, '', 'before its time, nothing is held');
  ok(html('w1', windowed, true, false, false, startMs).newTime.includes(newTimeAttr), 'at its time, the service may hold it for the time left');
  eq(html('w1', pending, true, false, false, endMs + 36e5).newTime, '', 'no window: the service does not hold it for time');
  eq(html('w1', Object.assign({}, started, { windowMinutes: 60 }), true, false, false, endMs + 60000).newTime, '', 'a start on record: the service refuses a new time');
  eq(html('w1', windowed, false, false, false, endMs + 60000).newTime, '', 'no operator role');
  eq(html('w1', windowed, true, true, false, endMs + 60000).newTime, '', 'a stopped migration');
});

test('the window words name the buttons the card shows', () => {
  ok(A.scheduleWindowEnded.includes(A.newStartTime), 'Set a new start time');
  ok(A.scheduleWindowEndedNow.includes(A.cancelSchedule), 'Cancel the scheduled start');
  ok(A.scheduleWindowEndedNow.includes(A.startWave), 'Start this wave');
});

test('the wave card gives the page its plan rule (planStartsWave) as covered, and offers the new time', () => {
  const PAGE = require('fs').readFileSync(require('path').join(__dirname, '..', '..', 'src', 'dashboard', 'migrations.js'), 'utf8');
  ok(PAGE.includes('waveScheduleHtml(wave, sched, canOperate(), Boolean(runStop),\n      planStartsWave(planSignoff, planSignoffCurrent, appr) && !isUnplannedWave(wave))'), 'covered is the rule the plan timer uses');
  ok(PAGE.includes("el.querySelectorAll('[data-newsched]').forEach(b => b.addEventListener('click', () => askNewStartTime(b.dataset.newsched)));"), 'the button opens the dialog');
});
// AGENTS.md section 1, item 8: the page's planStartsWave and the service's
// Test-VmfPlanStartsWaveUnscheduled are held to one list of cases.
test('RUN: planStartsWave gives each case of tests/fixtures/plan-starts-wave.json', () => {
  const planStartsWave = liftAll('migrations.html', ['planStartsWave']).planStartsWave;
  const fx = JSON.parse(require('fs').readFileSync(require('path').join(__dirname, '..', 'fixtures', 'plan-starts-wave.json'), 'utf8'));
  ok(fx.cases.length > 0, 'cases');
  let asked = 0;
  for (const c of fx.cases) {
    eq(planStartsWave(c.signedOff ? { planHash: 'x' } : null, c.exactPlan, c.waveApprovalCurrent ? { wave: 'w1' } : undefined), c.startsWave, c.name);
    asked += 1;
  }
  eq(asked, fx.cases.length, 'every case asked');
});
run('schedule-start-shown');
