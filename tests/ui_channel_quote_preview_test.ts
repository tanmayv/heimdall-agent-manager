import './helpers/vaultEndpointHarness.ts';
import assert from 'node:assert/strict';
import test from 'node:test';
import { JSDOM } from 'jsdom';
import { configureStore } from '@reduxjs/toolkit';
import { boundChannelQuotePreview } from '../src/ui/components/chat/channelQuote.ts';
import { keyringFromHex } from './helpers/vaultTestKeyring.ts';

test('channel preview keeps short originals and truncates long quotes on a Unicode boundary', () => {
  assert.equal(boundChannelQuotePreview('  Original reply  '), 'Original reply');
  const original = '🙂'.repeat(240);
  assert.equal(boundChannelQuotePreview(original), original);
  assert.equal(boundChannelQuotePreview(original + ' not part of the preview'), original + '…');
});

test('shared chat renders the verified quote, and removes its text when the source becomes unavailable', async () => {
  const dom = new JSDOM('<main></main>', { url: 'https://hub.test/' });
  const priorWindow = Object.getOwnPropertyDescriptor(globalThis, 'window');
  const priorDoc = Object.getOwnPropertyDescriptor(globalThis, 'document');
  const priorAct = Object.getOwnPropertyDescriptor(globalThis, 'IS_REACT_ACT_ENVIRONMENT');
  Object.defineProperty(globalThis, 'window', { value: dom.window, configurable: true });
  Object.defineProperty(globalThis, 'document', { value: dom.window.document, configurable: true });
  Object.defineProperty(globalThis, 'IS_REACT_ACT_ENVIRONMENT', { value: true, configurable: true });
  const { default: React, act } = await import('react');
  const { createRoot } = await import('react-dom/client');
  const { Provider } = await import('react-redux');
  const { ChannelQuotePreview } = await import('../src/ui/components/chat/ChatMessageList.tsx');
  const { encryptVaultText, getActiveVaultKey, setActiveVaultKey } = await import('../src/ui/utils/vaultContent.ts');
  const key = await keyringFromHex('0123456789abcdef'.repeat(4));
  const oldKey = getActiveVaultKey();
  const store = configureStore({ reducer: { vault: (state = { isUnlocked: true }) => state } });
  const pane = dom.window.document.querySelector('main')!;
  const root = createRoot(pane);
  try {
    setActiveVaultKey(key);
    const sealed = await encryptVaultText('Verified original', key);
    await act(async () => {
      root.render(React.createElement(Provider, { store, children: React.createElement(ChannelQuotePreview, {
        quote: { status: 'available', message_id: 'msg_original', sealed_body: sealed },
      }) }));
    });
    // WebCrypto resolves on the native pool. Flush the effect without a sleep.
    for (let i = 0; i < 100 && !pane.textContent?.includes('Verified original'); i++) {
      await act(async () => { await new Promise<void>(resolve => setImmediate(resolve)); });
    }
    assert.equal(pane.querySelector('blockquote')?.getAttribute('data-quoted-message-id'), 'msg_original');
    assert.match(pane.textContent || '', /Verified original/);
    assert.doesNotMatch(pane.textContent || '', /vault:v2:/);
    await act(async () => {
      root.render(React.createElement(Provider, { store, children: React.createElement(ChannelQuotePreview, {
        quote: { status: 'unavailable' },
      }) }));
    });
    assert.equal(pane.textContent, 'Original message unavailable');
    assert.equal(pane.querySelector('blockquote')?.getAttribute('data-quoted-message-id'), null);
  } finally {
    await act(async () => root.unmount());
    setActiveVaultKey(oldKey);
    dom.window.close();
    if (priorWindow) Object.defineProperty(globalThis, 'window', priorWindow);
    else delete (globalThis as any).window;
    if (priorDoc) Object.defineProperty(globalThis, 'document', priorDoc);
    else delete (globalThis as any).document;
    if (priorAct) Object.defineProperty(globalThis, 'IS_REACT_ACT_ENVIRONMENT', priorAct);
    else delete (globalThis as any).IS_REACT_ACT_ENVIRONMENT;
  }
});
