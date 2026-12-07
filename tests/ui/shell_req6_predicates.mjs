// REQ-SHELL-6 predicate truth tables, run as REAL CODE imported from the shipping
// modules (shellModel.ts + ShellOutputStates.tsx), not as regexes over source.
//
// Covers the decisions still made by surfaces that remain after the /shells page
// was removed (interactive terminals, shell picker, preview tabs):
//   AC6   the three output states, keyed on the hub's error CODE
//   §5    the live-preview indicator
//   §8    the bridge-offline session state
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { statusPresentation, supportsLivePreview } from './model.mjs';
import { shellLogFailure } from './states.mjs';

const LIVE = ['starting', 'running'];
const TERMINAL = ['exited', 'killed', 'failed'];
const ALL = [...LIVE, ...TERMINAL];

// A session with sane defaults; every test overrides only what it is about.
const S = (over = {}) => ({
  session_id: 'sh_1',
  bridge_id: 'brg_1',
  project_id: '',
  chain_id: '',
  agent_instance_id: '',
  kind: 'server',
  status: 'running',
  label: '',
  cmd: 'npm run dev',
  cwd: '/tmp',
  pid: 10,
  exit_code: null,
  exit_code_set: false,
  server_port: 0,
  preview_enabled: false,
  finished_at: '',
  started_at: '',
  last_activity_at: '',
  background: false,
  conversation_id: '',
  status_unknown: false,
  bridge_online: true,
  ...over,
});

/* ---------------- §5 live-preview indicator ---------------- */

test('§5: only a server WITH a port advertises live preview', () => {
  for (const status of ALL) {
    assert.equal(supportsLivePreview(S({ kind: 'server', status, server_port: 5173 })), true,
      `server with a port must advertise preview (status=${status})`);
    // A portless server is explicitly VALID in the redesign and must show NO indicator:
    // a preview affordance with nothing to serve is a dead control.
    assert.equal(supportsLivePreview(S({ kind: 'server', status, server_port: 0 })), false,
      `portless server must NOT advertise preview (status=${status})`);
  }
});

test('§5 NEGATIVE: run and shell never advertise live preview, port or not', () => {
  for (const kind of ['run', 'shell']) {
    for (const server_port of [0, 5173]) {
      assert.equal(supportsLivePreview(S({ kind, server_port })), false,
        `${kind} must never advertise preview (port=${server_port})`);
    }
  }
});

/* ---------------- §8 bridge-offline state ---------------- */

test('§8: status_unknown renders as its own state, never as running/failed/killed', () => {
  const p = statusPresentation(S({ status: 'running', status_unknown: true, bridge_online: false }));
  assert.equal(p.unknown, true);
  assert.equal(p.label, 'Status unknown');
  // Must not assert it lives...
  assert.ok(!/^Running$/i.test(p.label), 'must not claim Running');
  // ...and must not assert it died.
  assert.equal(p.tone === 'danger', false, 'danger tone would read as a failure we cannot claim');
  assert.match(p.title, /bridge/i, 'the reason must say WHY the status is unknown');
  assert.match(p.title, /running/i, 'and must still report the last known status');
});

test('§8: an ordinary session reports its status verbatim', () => {
  for (const status of ALL) {
    const p = statusPresentation(S({ status }));
    assert.equal(p.unknown, false);
    assert.equal(p.label.toLowerCase(), status);
  }
});

/* ---------------- AC6 the three output states ---------------- */

test('AC6: the three output states are told apart by CODE, not by emptiness', () => {
  // 1. bridge offline — transient.
  assert.equal(shellLogFailure({ data: { reason: 'bridge_offline', message: 'x' } }).reason, 'bridge_offline');
  // 2. reclaimed — permanent.
  assert.equal(shellLogFailure({ data: { reason: 'gone', message: 'x' } }).reason, 'gone');
  // 3. genuinely empty is a SUCCESS, so there is no failure object at all. This is the
  //    assertion that stops "printed nothing" being rendered as an error.
  assert.equal(shellLogFailure(undefined), undefined);
  assert.equal(shellLogFailure({}), undefined);
  assert.equal(shellLogFailure({ data: { message: 'no reason field' } }), undefined);
});

console.log('REQ-SHELL-6 predicate truth tables: all cases asserted.');
