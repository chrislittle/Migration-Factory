/* OVERVIEW-TILE-COLOR-1, 2026-12-12. A count of 0 is not red.
 *
 * WHAT WAS WRONG. On the Overview of an install with nothing waiting, the
 * "Waiting for a person" box showed a red 0 with a red border. Red reads as
 * "act now" when nothing waits. The page gave the box the tone 'bad' (and
 * "Waiting for approval" the tone 'warn') whatever its count, the shared
 * list wrote that tone on the box for any count, and the stylesheet drew the
 * border of the selected box in the box's tone - and the first box is
 * selected when no box has a row.
 *
 * THE RULE. A box's colour describes its rows: red or orange only when the
 * count is above 0, never while the count is not known (the page reads, or
 * the read failed), and a 0 looks like every other box. The border of the
 * selected box is the one selection colour every box uses, never red. On the
 * Overview, a migration whose count is not known is listed under "Waiting
 * for a person" with its own muted "Not known", and alone it does not make
 * the box red. On a migration's page, the Wave safety brake that is Normal
 * has the neutral icon, and "Waiting on people" at 0 keeps its neutral look.
 *
 * WHAT IS TESTED. The real functions, lifted and run: the shared tile markup
 * (help.js listTilesHtml) for 0, for more than 0, and while the count is not
 * known; the Overview's tiles (index.js overviewTiles); the Reports page's
 * tiles drawn through the shared markup; the migration page's cards
 * (migrations.js renderKpis); and the stylesheet's selected-box rule.
 */
'use strict';
const fs = require('fs');
const path = require('path');
const { pageSource } = require('./_page-source');
const { lift, liftAll, liftConst, test, eq, ok, run } = require('./_harness');

const DASH = path.join(__dirname, '..', '..', 'src', 'dashboard');
const HELP = pageSource(path.join(DASH, 'help.js'));

// eslint-disable-next-line no-eval
globalThis.TEXT = eval('(' + HELP.match(/\n {2}const TEXT = (\{[\s\S]*?\n {2}\});/)[1] + ')');
globalThis.esc = (v) => String(v ?? '').replace(/[&<>"']/g,
  c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
// eslint-disable-next-line no-eval
globalThis.LIST_TONES = eval((HELP.match(/const LIST_TONES = (\[[^\]]*\]);/) || [])[1]);

const H = liftAll('help.js', ['listTone', 'listTilesHtml']);

const rows = (n) => Array.from({ length: n }, (_, i) => ({ id: `p/m-${i}`, name: `M ${i}` }));
/** The class list of the box with this key, as the shared markup writes it. */
function boxClass(html, key) {
  const m = html.match(new RegExp(`<button type="button" class="([^"]*)" data-tile="${key}"`));
  ok(m, `the box ${key} was drawn: ${html}`);
  return m[1].split(/\s+/);
}
const tones = (cls) => cls.filter(c => /^t-/.test(c));

/* ---- 1. the shared tile markup ----------------------------------------- */

test('shared box: a red or an orange box with 0 rows has no tone, and looks like the others', () => {
  const html = H.listTilesHtml([{ key: 'a', label: 'A', tone: 'bad', rows: [] },
                                { key: 'b', label: 'B', tone: 'warn', rows: [] },
                                { key: 'c', label: 'C', rows: [] }], 'a');
  eq(tones(boxClass(html, 'a')), [], 'red 0');
  eq(tones(boxClass(html, 'b')), [], 'orange 0');
  eq(boxClass(html, 'a'), boxClass(html, 'c'), 'the same classes as a box with no tone');
});

test('shared box: a green box with 0 rows has no tone either', () => {
  const html = H.listTilesHtml([{ key: 'g', label: 'Done', tone: 'good', rows: [] }], 'g');
  eq(tones(boxClass(html, 'g')), []);
});

test('shared box: a box with rows keeps its tone', () => {
  const html = H.listTilesHtml([{ key: 'a', label: 'A', tone: 'bad', rows: rows(1) },
                                { key: 'b', label: 'B', tone: 'warn', rows: rows(2) },
                                { key: 'g', label: 'G', tone: 'good', rows: rows(3) }], 'a');
  eq(tones(boxClass(html, 'a')), ['t-bad']);
  eq(tones(boxClass(html, 'b')), ['t-warn']);
  eq(tones(boxClass(html, 'g')), ['t-good']);
});

test('shared box: while the page reads, or after a read that failed, no box has a tone', () => {
  for (const state of ['reading', 'failed']) {
    const html = H.listTilesHtml([{ key: 'a', label: 'A', tone: 'bad', rows: rows(2) },
                                  { key: 'g', label: 'G', tone: 'good', rows: rows(1) }], 'a', state);
    eq(tones(boxClass(html, 'a')), [], `red, ${state}`);
    eq(tones(boxClass(html, 'g')), [], `green, ${state}`);
    ok(html.includes('vmf-waiting'), `the words in place of the count, ${state}`);
  }
});

/* ---- 2. the stylesheet: the selected box ------------------------------- */

/** Every rule of app.css, without its comments, as [selector, body]. */
function cssRules() {
  const css = fs.readFileSync(path.join(DASH, 'app.css'), 'utf8').replace(/\/\*[\s\S]*?\*\//g, '');
  return [...css.matchAll(/([^{}]+)\{([^{}]*)\}/g)].map(m => [m[1].trim(), m[2]]);
}

test('stylesheet: the border of the selected box is the one selection colour, never a tone', () => {
  const pressed = cssRules().filter(([sel]) => /vmf-tile/.test(sel) && /aria-pressed="true"/.test(sel));
  ok(pressed.length >= 1, 'the selected-box rule was found');
  for (const [sel, body] of pressed) {
    const m = body.match(/border-color\s*:\s*([^;]+)/);
    if (m) { eq(m[1].trim(), 'var(--brand)', `the border of ${sel}`); }
    ok(!/vmf-tile\.t-/.test(sel), `no tone has its own selected rule: ${sel}`);
  }
});

/* ---- 3. the Overview --------------------------------------------------- */

const OV = (() => {
  globalThis.PROBLEM_STATES = eval((HELP.match(/const PROBLEM_STATES = (\[[^\]]*\]);/) || [])[1]); // eslint-disable-line no-eval
  globalThis.RUN_ACTIVE_MS = Number((HELP.match(/const RUN_ACTIVE_MS = (\d+);/) || [])[1]);
  globalThis.RUN_GATE_WAITS = eval((HELP.match(/const RUN_GATE_WAITS = (\[[^\]]*\]);/) || [])[1]); // eslint-disable-line no-eval
  globalThis.RUN_GATE_TAG = eval(`(${(HELP.match(/const RUN_GATE_TAG = (\{[^}]*\});/) || [])[1]})`); // eslint-disable-line no-eval
  const LOOSE = (HELP.match(/const LIST_LOOSE = '([^']*)';/) || [])[1];
  const shared = liftAll('help.js', ['runSummaryOf', 'runWaitingCount', 'runGateTag', 'runGroup', 'runTitle']);
  const help = Object.assign({}, shared, { LIST_LOOSE: LOOSE });
  const ux = liftConst('index.html', 'UX');
  // Each page part sets the globals of ITS page before it runs: the parts below lift other pages.
  const use = () => { globalThis.VmfHelp = help; globalThis.UX = ux; };
  use();
  return { use, ux, facts: lift('index.html', 'migrationFacts'),
           page: liftAll('index.html', ['overviewTiles', 'projectChoices', 'migrationRow', 'stoppedWaves']) };
})();

const iso = (minAgo) => new Date(Date.now() - minAgo * 60000).toISOString();
function doc(summary) {
  return { schemaVersion: 7, runId: 'm', wave: 'w1', updatedUtc: iso(60), stateCounts: {}, running: [],
    summary: Object.assign({ writtenUtc: iso(60), reason: 'waveEnded', halted: false, machines: 4, waitsOnPerson: 0, waves: [],
                             stateCounts: { MIGRATED: 4 }, next: { wave: null, waitsFor: 'none' } }, summary) };
}
const mig = (id, st) => { OV.use(); return Object.assign({ id, kind: 'migration', projectId: 'p', created: '2026-09-01T10:00:00Z', when: iso(30) },
                                      OV.facts(st, 'running')); };
const WAITS = doc({ waitsOnPerson: 2, stateCounts: { MIGRATED: 2, NEEDS_DECISION: 2 },
                    waves: [{ wave: 'wave-1', machines: 4, stateCounts: { NEEDS_DECISION: 2 }, waitsOnPerson: 2 }],
                    next: { wave: null, waitsFor: 'decision' } });
const APPROVE = doc({ stateCounts: { PLANNED: 6 }, machines: 6, next: { wave: 'wave-1', waitsFor: 'approval' } });
// A status whose summary this page cannot read: the count is not known.
const UNREAD = { schemaVersion: 7, wave: 'w1', updatedUtc: iso(60), stateCounts: { NEEDS_DECISION: 3 } };
const state = (...runs) => ({ projects: [{ id: 'p', name: 'P' }], loose: [], runs });
const ovTile = (st, key) => { OV.use(); return OV.page.overviewTiles(st).find(t => t.key === key); };
/** The box as the shared markup draws it, from the page's own tiles. */
const ovBox = (st, key) => { OV.use(); return boxClass(H.listTilesHtml(OV.page.overviewTiles(st), 'person'), key); };

test('Overview: nothing waits - Waiting for a person and Waiting for approval are not red and not orange', () => {
  const st = state(mig('p/m-done', doc({})));
  eq(ovTile(st, 'person').rows.length, 0);
  eq(ovTile(st, 'approval').rows.length, 0);
  ok(!['bad', 'warn'].includes(ovTile(st, 'person').tone), 'the page gives no red tone to 0: ' + ovTile(st, 'person').tone);
  ok(!['bad', 'warn'].includes(ovTile(st, 'approval').tone), 'the page gives no orange tone to 0: ' + ovTile(st, 'approval').tone);
  eq(tones(ovBox(st, 'person')), [], 'the drawn box');
  eq(tones(ovBox(st, 'approval')), [], 'the drawn box');
});

test('Overview: a machine waits - Waiting for a person is red; a wave waits for approval - orange', () => {
  const st = state(mig('p/m-waits', WAITS), mig('p/m-approve', APPROVE));
  eq(ovTile(st, 'person').tone, 'bad');
  eq(ovTile(st, 'approval').tone, 'warn');
  eq(tones(ovBox(st, 'person')), ['t-bad']);
  eq(tones(ovBox(st, 'approval')), ['t-warn']);
});

test('Overview: a count that is not known is listed, says Not known, and alone does not make the box red', () => {
  const st = state(mig('p/m-unread', UNREAD));
  const t = ovTile(st, 'person');
  eq(t.rows.length, 1, 'listed, never dropped as if it were 0');
  eq(t.rows[0].machines, { text: OV.ux.attentionUnknown, tone: 'muted' }, 'its own muted look');
  ok(t.tone !== 'bad', 'not red: ' + t.tone);
  eq(tones(ovBox(st, 'person')), [], 'the drawn box');
});

test('Overview: a known count beside a count that is not known keeps the box red', () => {
  const st = state(mig('p/m-unread', UNREAD), mig('p/m-waits', WAITS));
  eq(ovTile(st, 'person').tone, 'bad');
});

/* ---- 4. Reports: Needs attention now and Done --------------------------- */

const RP = (() => {
  const ux = liftConst('reports.html', 'UX');
  globalThis.UX = ux;
  return { ux, fns: liftAll('reports.html', ['runTiles', 'runRow', 'outcomeTag', 'outcomeState']) };
})();

test('Reports: Needs attention now and Done at 0 have no tone', () => {
  let tiles;
  globalThis.UX = RP.ux;
  try { tiles = RP.fns.runTiles([]); } catch (e) { ok(false, 'runTiles([]) threw: ' + e.message); }
  const html = H.listTilesHtml(tiles, 'all');
  eq(tones(boxClass(html, 'attention')), [], 'Needs attention now at 0');
  eq(tones(boxClass(html, 'done')), [], 'Done at 0');
});

/* ---- 5. a migration's own page ----------------------------------------- */

const MG = (() => {
  const kpis = liftAll('migrations.html', ['machinesInRun', 'renderKpis']);
  const PAGE_SRC = pageSource(path.join(DASH, 'migrations.html'));
  // eslint-disable-next-line no-eval
  globalThis.WORKING_STATES = eval(HELP.match(/const WORKING_STATES = (\[[^\]]+\]);/)[1]);
  kpis.help = { machineOutcome: lift('help.js', 'machineOutcome'), outcomeWaitsOnPerson: lift('help.js', 'outcomeWaitsOnPerson'),
                outsideRun: lift('help.js', 'outsideRun') };
  const machineStatus = require('./_status').statusRule();
  globalThis.RUNNING_STATUS = liftConst('migrations.html', 'RUNNING_STATUS');
  globalThis.WAITING_STATUS = liftConst('migrations.html', 'WAITING_STATUS');
  globalThis.statusCounts = lift('migrations.html', 'statusCounts');
  globalThis.machineStatusOf = (id, d) => machineStatus(d, {});
  globalThis.waitsOnPerson = lift('migrations.html', 'waitsOnPerson');
  globalThis.UX_MISC = liftConst('migrations.html', 'UX_MISC');
  globalThis.UX_ACT = liftConst('migrations.html', 'UX_ACT');
  const m = PAGE_SRC.match(/const isPutBack = ([^;]+);/);
  if (!m) { throw new Error('could not read isPutBack from the page'); }
  globalThis.isPutBack = eval('(' + m[1] + ')'); // eslint-disable-line no-eval
  return kpis;
})();

function paintKpis(vms, halted, stop) {
  const el = { innerHTML: '' };
  globalThis.VmfHelp = MG.help;
  globalThis.$ = (sel) => (sel === '#kpis' ? el : null);
  globalThis.PROBLEM_STATES = ['NEEDS_DECISION', 'FAILED_NEEDS_ATTENTION'];
  globalThis.TERMINAL_STATES = ['MIGRATED', 'SKIPPED', 'FAILED_ROLLED_BACK'];
  globalThis.canOperate = () => false;
  globalThis.runIsWorking = () => false;
  globalThis.renderRunActions = () => {};
  globalThis.planDoc = { entries: vms.map(v => ({ vmId: v.vmId, wave: 'wave-1' })) };
  MG.renderKpis(vms, halted, stop);
  return el.innerHTML;
}
/** The class list of the card whose label is this text. */
function cardClass(html, label) {
  const m = html.match(new RegExp(`<div class="kpi ([^"]*)"><div class="ic">[^<]*</div><div class="label">${label}</div>`));
  ok(m, `the card ${label} was drawn: ${html}`);
  return m[1].split(/\s+/);
}
const FIXED = ['alert', 'b4', 'b6'];   // the cards with a red or an orange look
const vm = (id, st) => ({ vmId: `/subscriptions/s/resourceGroups/g/providers/Microsoft.Compute/virtualMachines/${id}`, state: st });

test('Migration page: Waiting on people at 0 has the neutral look; above 0 it is red', () => {
  const zero = cardClass(paintKpis([vm('a', 'MIGRATED')], false), 'Waiting on people');
  ok(!zero.some(c => FIXED.includes(c)), 'neutral at 0: ' + zero.join(' '));
  const some = cardClass(paintKpis([vm('a', 'NEEDS_DECISION')], false), 'Waiting on people');
  ok(some.includes('alert'), 'red above 0: ' + some.join(' '));
});

test('Migration page: the Wave safety brake that is Normal has the neutral look; Paused is red', () => {
  const normal = cardClass(paintKpis([vm('a', 'MIGRATED')], false), 'Wave safety brake');
  ok(!normal.some(c => FIXED.includes(c)), 'Normal is neutral: ' + normal.join(' '));
  const paused = cardClass(paintKpis([vm('a', 'MIGRATED')], true), 'Wave safety brake');
  ok(paused.includes('alert'), 'Paused is red: ' + paused.join(' '));
});

run('overview tile color');
