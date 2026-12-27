// FTF W04–W07: recovery-key setup UX in Settings › Devices.
//  - "Create recovery key" is the primary action while no key exists;
//  - the status line never says "No recovery key" while words are shown/confirmed;
//  - the Word N confirmation labels have one fixed width (inputs line up);
//  - creating a first key offers "Next: add a bridge";
//  - ?recovery=create (the notice's "Set up now") starts creation at once, never when a key exists;
//  - device rows use plain wording and say why Revoke is unavailable instead of a faded button;
//  - the account fingerprint is explained, not an empty collapsed row.
// Hermetic: jsdom; the vault create/replace calls are injected fakes.
//
// RUN: node --import ./tests/helpers/vaultEndpointHarness.ts --test tests/ui_recovery_key_setup_ux_test.ts

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { JSDOM } from 'jsdom';
import React, { act } from 'react';

// react-dom decides whether the `input` event is supported when it is first evaluated,
// so a DOM must exist before it loads (same harness rule as ui_no_bridge_states_test).
{
  const boot = new JSDOM('<!doctype html><html><body></body></html>');
  Object.assign(globalThis, { window: boot.window, document: boot.window.document });
}
const { createRoot } = await import('react-dom/client');
const { renderToStaticMarkup } = await import('react-dom/server');

const { RecoveryKeySection, recoveryKeyStatusText } = await import('../src/ui/components/settings/RecoveryKeySection.tsx');
const { DevicesList, AccountFingerprintSection, wantsRecoveryKeyCreate } = await import('../src/ui/components/settings/DevicesPanel.tsx');
const { FIRST_DEVICE_LABEL } = await import('../src/ui/utils/devicesPanelModel.ts');
const { recoveryKeyCreateHref } = await import('../src/ui/components/devices/RecoveryKeyRequired.tsx');

function withDom(url = 'https://hub.example.test/') {
  const dom = new JSDOM('<div id="root"></div>', { url });
  const saved = new Map<string, PropertyDescriptor | undefined>();
  for (const [key, value] of Object.entries({
    window: dom.window, document: dom.window.document, HTMLElement: dom.window.HTMLElement, Node: dom.window.Node,
    localStorage: dom.window.localStorage, IS_REACT_ACT_ENVIRONMENT: true,
  })) {
    saved.set(key, Object.getOwnPropertyDescriptor(globalThis, key));
    Object.defineProperty(globalThis, key, { value, writable: true, configurable: true });
  }
  const root = createRoot(dom.window.document.getElementById('root')!);
  const find = (id: string) => dom.window.document.querySelector<HTMLElement>(`[data-debug-id="${id}"]`);
  const type = (el: HTMLElement, value: string) => act(() => {
    Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, 'value')!.set!.call(el, value);
    el.dispatchEvent(new dom.window.Event('input', { bubbles: true }));
  });
  const restore = () => {
    act(() => root.unmount());
    dom.window.close();
    for (const [key, desc] of saved) {
      if (desc) Object.defineProperty(globalThis, key, desc);
      else delete (globalThis as any)[key];
    }
  };
  return { dom, root, find, type, restore };
}

const words = (find: (id: string) => HTMLElement | null) => Array.from({ length: 12 }, (_, i) => find(`settings-recovery-key-word-${i + 1}`)!.textContent!.replace(/^\d+\.\s*/, ''));

test('create end to end: primary action, "Creating…" status, aligned confirmation, wrong words refused, then "Next: add a bridge"', async () => {
  const { root, find, type, restore } = withDom();
  const created: Uint8Array[] = [];
  let changed = 0;
  try {
    act(() => root.render(React.createElement(RecoveryKeySection, {
      hasRecoveryKey: false, onChanged: () => { changed++; },
      createKey: async (entropy: Uint8Array) => { created.push(entropy.slice()); return 'ok'; },
      replaceKey: async () => { throw new Error('replace must not be called'); },
    })));
    const create = find('settings-recovery-key-create-btn')!;
    assert.match(create.className, /bg-accent/, 'Create is the primary action while no key exists');
    assert.match(find('settings-recovery-key-status')!.textContent!, /^No recovery key yet\. You need one before adding a bridge\./);
    assert.doesNotMatch(find('settings-recovery-key-status')!.textContent!, /vault reset/, 'no jargon');

    act(() => create.click());
    assert.ok(find('settings-recovery-key-words'));
    assert.match(find('settings-recovery-key-status')!.textContent!, /^Creating your recovery key/);
    assert.doesNotMatch(find('settings-recovery-key-status')!.textContent!, /No recovery key/);
    const list = words(find);

    act(() => find('settings-recovery-key-written-btn')!.click());
    assert.match(find('settings-recovery-key-status')!.textContent!, /^Creating your recovery key\. Confirm/);
    const labels = [0, 1, 2].map((i) => find(`settings-recovery-key-confirm-label-${i}`)!);
    for (const label of labels) assert.ok(label.classList.contains('w-16') && label.classList.contains('shrink-0'), 'fixed label width');
    const positions = labels.map((l) => Number(l.textContent!.replace('Word ', '')) - 1);

    // Wrong words: refused, nothing created.
    for (let i = 0; i < 3; i++) type(find(`settings-recovery-key-confirm-input-${i}`)!, 'nope');
    await act(async () => { find('settings-recovery-key-confirm-btn')!.click(); });
    assert.match(find('settings-recovery-key-error')!.textContent!, /do not match/);
    assert.equal(created.length, 0);

    for (let i = 0; i < 3; i++) type(find(`settings-recovery-key-confirm-input-${i}`)!, list[positions[i]]);
    await act(async () => { find('settings-recovery-key-confirm-btn')!.click(); });
    assert.equal(created.length, 1);
    assert.equal(created[0].length, 16, '128-bit entropy handed to the vault');
    assert.equal(changed, 1);
    assert.match(find('settings-recovery-key-notice')!.textContent!, /Recovery key created/);
    const next = find('settings-recovery-key-next-bridge')!;
    assert.equal(next.getAttribute('href'), '#/settings/bridges');
    assert.match(next.textContent!, /Next: add a bridge/);
  } finally {
    restore();
  }
});

test('replacing an existing key: secondary action, "Replacing…" status, no bridge hand-off', async () => {
  const { root, find, type, restore } = withDom();
  let replaced = 0;
  try {
    act(() => root.render(React.createElement(RecoveryKeySection, {
      hasRecoveryKey: true, onChanged: () => {},
      createKey: async () => { throw new Error('create must not be called'); },
      replaceKey: async () => { replaced++; return 'ok'; },
    })));
    const btn = find('settings-recovery-key-replace-btn')!;
    assert.doesNotMatch(btn.className, /bg-accent/);
    act(() => btn.click());
    assert.match(find('settings-recovery-key-status')!.textContent!, /^Replacing your recovery key/);
    const list = words(find);
    act(() => find('settings-recovery-key-written-btn')!.click());
    for (let i = 0; i < 3; i++) {
      const p = Number(find(`settings-recovery-key-confirm-label-${i}`)!.textContent!.replace('Word ', '')) - 1;
      type(find(`settings-recovery-key-confirm-input-${i}`)!, list[p]);
    }
    await act(async () => { find('settings-recovery-key-confirm-btn')!.click(); });
    assert.equal(replaced, 1);
    assert.match(find('settings-recovery-key-notice')!.textContent!, /replaced/);
    assert.equal(find('settings-recovery-key-next-bridge'), null);
  } finally {
    restore();
  }
});

test('autoStart ("Set up now") opens the words at once without a key, and never when one exists', () => {
  assert.equal(recoveryKeyCreateHref(), '#/settings/devices?recovery=create');
  const { root, find, dom, restore } = withDom('https://hub.example.test/#/settings/devices?recovery=create');
  try {
    assert.equal(wantsRecoveryKeyCreate(), true);
    dom.window.location.hash = '#/settings/devices';
    assert.equal(wantsRecoveryKeyCreate(), false);
    let acked = 0;
    act(() => root.render(React.createElement(RecoveryKeySection, { hasRecoveryKey: false, onChanged: () => {}, autoStart: true, onAutoStarted: () => { acked++; } })));
    assert.ok(find('settings-recovery-key-words'), 'words shown straight away');
    assert.equal(acked, 1);
    act(() => root.render(React.createElement(RecoveryKeySection, { key: 'with-key', hasRecoveryKey: true, onChanged: () => {}, autoStart: true, onAutoStarted: () => { acked++; } })));
    assert.equal(find('settings-recovery-key-words'), null, 'an existing key is never replaced automatically');
    assert.ok(find('settings-recovery-key-replace-btn'));
    assert.equal(acked, 2, 'the request is still cleared');
  } finally {
    restore();
  }
});

test('status text per step', () => {
  assert.match(recoveryKeyStatusText(false, 'idle'), /^No recovery key yet/);
  for (const step of ['show', 'confirm'] as const) {
    assert.doesNotMatch(recoveryKeyStatusText(false, step), /No recovery key/);
    assert.match(recoveryKeyStatusText(true, step), /^Replacing/);
  }
  assert.match(recoveryKeyStatusText(true, 'idle'), /^A recovery key is set/);
});

const row = (over: Record<string, unknown>) => ({
  deviceId: 'dev_x', kind: 'browser', label: 'Laptop', fingerprint: 'F1', status: 'approved', approvedByLabel: 'Phone',
  lastSeenAt: '', addedAt: '', approvedDeviceLabels: [], leavesSingleApprover: false, retiredHint: false, bridgeId: '',
  isCurrent: false, canRevoke: true, revokeBlockedReason: '', canDeny: false, ...over,
});

test('device rows: plain "first device" wording and a readable reason instead of a faded Revoke', () => {
  const out = renderToStaticMarkup(React.createElement(DevicesList, { rows: [
    row({ deviceId: 'dev_me', isCurrent: true, canRevoke: false, revokeBlockedReason: 'This device', approvedByLabel: FIRST_DEVICE_LABEL }),
    row({ deviceId: 'dev_rk', kind: 'recovery', label: 'Recovery key', approvedByLabel: 'Laptop', canRevoke: false, revokeBlockedReason: 'Only other approver: add another device before revoking your recovery key' }),
    row({ deviceId: 'dev_phone', label: 'Phone' }),
  ] as any }));
  assert.doesNotMatch(out, /account root/);
  assert.match(out, /First device on this account/);
  assert.match(out, /Approved by Laptop/);
  assert.doesNotMatch(out, /settings-device-revoke-btn-dev_rk/, 'no disabled, low-contrast Revoke');
  assert.match(out, /settings-device-revoke-blocked-dev_rk/);
  assert.match(out, /Can(&#x27;|')t revoke\. It is your only other approver: add another device before revoking your recovery key\./);
  assert.match(out, /settings-device-revoke-btn-dev_phone/);
  assert.doesNotMatch(out, /settings-device-revoke-(btn|blocked)-dev_me/, 'the current device has no revoke row at all');
});

test('account fingerprint is shown with an explanation, technical detail tucked away', () => {
  const out = renderToStaticMarkup(React.createElement(AccountFingerprintSection, { fingerprint: 'AAAA-BBBB', directoryVersion: 7, headHash: 'abc123' }));
  assert.match(out, /Account fingerprint/);
  assert.match(out, /When you add a device, it shows this code before it gets your keys/);
  assert.match(out, /AAAA-BBBB/);
  // Tucked behind a collapsed disclosure (the DS Accordion): the header shows, the detail does not.
  assert.match(out, /<button[^>]*aria-expanded="false"[^>]*>.*Technical details/);
  assert.doesNotMatch(out, /abc123/);
});

const exportMod = await import('../src/ui/components/settings/recoveryWordsExport.ts');
const WORDS = ['abandon', 'ability', 'able', 'about', 'above', 'absent', 'absorb', 'abstract', 'absurd', 'abuse', 'access', 'accident'];

test('recovery words text and print page: header plus the 12 numbered words, escaped', () => {
  const text = exportMod.recoveryWordsText(WORDS, new Date('2026-12-16T10:00:00Z'));
  assert.match(text, /^Ninjy recovery key\nCreated 2026-12-16\nAnyone with these 12 words can restore your vault/);
  assert.deepEqual(text.trim().split('\n').slice(-12), WORDS.map((w, i) => `${String(i + 1).padStart(2, ' ')}. ${w}`));
  const html = exportMod.recoveryWordsPrintHtml(['<b>x</b>', ...WORDS.slice(1)]);
  assert.match(html, /<li>&lt;b&gt;x&lt;\/b&gt;<\/li>/);
  assert.equal((html.match(/<li>/g) || []).length, 12);
  assert.doesNotMatch(html, /<script/i);
});

test('Copy, Download and Print on the words step hand the words over and keep no copy', async () => {
  const { root, find, dom, restore } = withDom();
  const copied: string[] = [];
  Object.defineProperty(dom.window.navigator, 'clipboard', { value: { writeText: async (t: string) => { copied.push(t); } }, configurable: true });
  const blobs: any[] = [];
  const clicks: Array<{ href: string; download: string }> = [];
  dom.window.URL.createObjectURL = (b: any) => { blobs.push(b); return 'blob:fixture'; };
  dom.window.URL.revokeObjectURL = () => {};
  dom.window.HTMLAnchorElement.prototype.click = function () { clicks.push({ href: this.href, download: this.download }); };
  try {
    act(() => root.render(React.createElement(RecoveryKeySection, { hasRecoveryKey: false, onChanged: () => {}, createKey: async () => 'ok' })));
    act(() => find('settings-recovery-key-create-btn')!.click());
    const list = words(find);
    assert.match(find('settings-recovery-key-export-caution')!.textContent!, /Any copy can restore your vault/);

    await act(async () => { find('settings-recovery-key-copy-btn')!.click(); });
    assert.equal(copied.length, 1);
    for (const w of list) assert.ok(copied[0].includes(`. ${w}`), w);
    assert.match(find('settings-recovery-key-export-status')!.textContent!, /Copied/);

    await act(async () => { find('settings-recovery-key-download-btn')!.click(); });
    assert.deepEqual(clicks, [{ href: 'blob:fixture', download: 'ninjy-recovery-key.txt' }]);
    const blobText = await new Promise<string>((resolve) => { const reader = new dom.window.FileReader(); reader.onload = () => resolve(String(reader.result)); reader.readAsText(blobs[0]); });
    assert.match(blobText, new RegExp(`12\\. ${list[11]}`));
    assert.equal(dom.window.document.querySelectorAll('a[download]').length, 0, 'the temporary link is removed');
    assert.match(find('settings-recovery-key-export-status')!.textContent!, /Downloaded/);

    // Print: a hidden same-document iframe with only the words; never a popup.
    let opened = 0;
    dom.window.open = () => { opened++; return null; };
    const printed: string[] = [];
    const frame = exportMod.printRecoveryWords(list, dom.window.document, (target) => { printed.push(target.document.body.textContent || ''); });
    assert.equal(opened, 0);
    assert.equal(frame.style.visibility, 'hidden');
    assert.equal(printed.length, 1);
    for (const w of list) assert.ok(printed[0].includes(w), w);
    assert.doesNotMatch(printed[0], /I wrote them down|Cancel/, 'no app UI in the print');
    frame.contentWindow!.dispatchEvent(new dom.window.Event('afterprint'));
    assert.equal(find('settings-recovery-key-print-frame'), null, 'the frame (and the words) leave the page after printing');

    // The flow still continues to confirmation.
    act(() => find('settings-recovery-key-written-btn')!.click());
    assert.ok(find('settings-recovery-key-confirm'));
  } finally {
    restore();
  }
});

test('Copy without a clipboard explains instead of failing silently', async () => {
  await assert.rejects(exportMod.copyRecoveryWords(WORDS, undefined), /Write the words down instead/);
});
