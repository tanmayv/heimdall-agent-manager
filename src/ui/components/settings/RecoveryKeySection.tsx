// Settings → Devices: the opt-in recovery key (plan P4). "Create recovery key" shows
// 12 words ONCE and requires the user to re-enter 3 randomly chosen ones before the
// key is created; "Replace recovery key" creates a new one and then revokes the old.
// `autoStart` (Settings › Devices opened via "Set up now", ?recovery=create) begins
// creation at once. After a first key is created the next step, adding a bridge
// (which needs the key), is offered.

import React, { useEffect, useState } from 'react';
import { Alert, Button, ButtonLink, Icon, Input, Panel, SectionHeader, Text } from '@ui';
import { copyRecoveryWords, downloadRecoveryWords, printRecoveryWords } from './recoveryWordsExport';
import { buildRouteHash } from '../../utils/appLocation';
import { SETTINGS_TAP_TARGET } from './SettingsRow';
import { isAppWrittenError, settingsErrorText } from './settingsErrorText';
import { generate12RecoveryWords, hexToBytes } from '../../utils/vaultCrypto';
import { createRecoveryKey, replaceRecoveryKey } from '../../services/deviceVault';

/** Three distinct word positions (0-based, ascending) to confirm. */
export function pickConfirmPositions(random: () => number = Math.random): number[] {
  const picked = new Set<number>();
  while (picked.size < 3) picked.add(Math.floor(random() * 12) % 12);
  return [...picked].sort((a, b) => a - b);
}

/** Whether the typed words match the written-down words at `positions`. */
export function confirmationMatches(words: string[], positions: number[], typed: string[]): boolean {
  return positions.length === 3 && positions.every((p, i) => String(typed[i] ?? '').trim().toLowerCase() === words[p]);
}

export type Step = { kind: 'idle' } | { kind: 'show'; words: string[]; entropyHex: string } | { kind: 'confirm'; words: string[]; entropyHex: string; positions: number[] };

/** The status line under the heading; never "No recovery key" while one is being created. */
export function recoveryKeyStatusText(hasRecoveryKey: boolean, step: Step['kind']): string {
  if (step === 'show') return hasRecoveryKey ? 'Replacing your recovery key. Write the 12 new words down, then confirm three of them.' : 'Creating your recovery key. Write the 12 words down, then confirm three of them.';
  if (step === 'confirm') return hasRecoveryKey ? 'Replacing your recovery key. Confirm three of the new words.' : 'Creating your recovery key. Confirm three of the words you wrote down.';
  return hasRecoveryKey
    ? 'A recovery key is set. With its 12 words a new browser can restore access if every device is lost.'
    : 'No recovery key yet. You need one before adding a bridge. Without it, losing every signed-in device means starting over, and your past conversations can no longer be read.';
}

export function RecoveryKeySection({ hasRecoveryKey, onChanged, autoStart = false, onAutoStarted, createKey = createRecoveryKey, replaceKey = replaceRecoveryKey }: {
  hasRecoveryKey: boolean;
  onChanged: () => void;
  /** The vault calls (tests inject fakes). */
  createKey?: (entropy: Uint8Array) => Promise<unknown>;
  replaceKey?: (entropy: Uint8Array) => Promise<unknown>;
  /** Start creating right away (only when no key exists); `onAutoStarted` then clears the request. */
  autoStart?: boolean;
  onAutoStarted?: () => void;
}) {
  const [step, setStep] = useState<Step>({ kind: 'idle' });
  const [typed, setTyped] = useState<string[]>(['', '', '']);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const [notice, setNotice] = useState('');
  const [created, setCreated] = useState(false);
  const [exported, setExported] = useState('');
  const runExport = async (label: string, fn: () => unknown) => {
    try {
      await fn();
      setExported(label);
      setError('');
    } catch (err) {
      setExported('');
      setError(settingsErrorText(err, 'Could not export the words. Write them down instead.', isAppWrittenError));
    }
  };

  const start = () => {
    const { words, entropyHex } = generate12RecoveryWords();
    setStep({ kind: 'show', words, entropyHex });
    setTyped(['', '', '']);
    setError('');
    setNotice('');
    setCreated(false);
    setExported('');
  };
  useEffect(() => {
    if (!autoStart) return;
    if (!hasRecoveryKey && step.kind === 'idle') start();
    onAutoStarted?.();
    // Only a new request starts the flow; the step and key state are read at that moment.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [autoStart]);
  const cancel = () => { setStep({ kind: 'idle' }); setTyped(['', '', '']); };

  const finish = async () => {
    if (step.kind !== 'confirm') return;
    if (!confirmationMatches(step.words, step.positions, typed)) {
      setError('Those words do not match. Check what you wrote down.');
      return;
    }
    setBusy(true);
    setError('');
    const entropy = hexToBytes(step.entropyHex);
    try {
      if (hasRecoveryKey) await replaceKey(entropy);
      else await createKey(entropy);
      setNotice(hasRecoveryKey ? 'Recovery key replaced. The old words no longer work.' : 'Recovery key created. Keep the words somewhere safe and offline.');
      setCreated(!hasRecoveryKey);
      setStep({ kind: 'idle' });
      onChanged();
    } catch (err) {
      setError(settingsErrorText(err, hasRecoveryKey
        ? 'Could not replace the recovery key. Check your connection, then try again.'
        : 'Could not create the recovery key. Check your connection, then try again.', isAppWrittenError));
    } finally {
      entropy.fill(0);
      setBusy(false);
      setTyped(['', '', '']);
    }
  };

  return (
    <Panel data-debug-id="settings-recovery-key">
      <SectionHeader
        title="Recovery key"
        description={<span data-debug-id="settings-recovery-key-status">{recoveryKeyStatusText(hasRecoveryKey, step.kind)}</span>}
        actions={step.kind === 'idle' ? (
          <Button size="sm" className={SETTINGS_TAP_TARGET} variant={hasRecoveryKey ? 'secondary' : 'primary'} data-debug-id={hasRecoveryKey ? 'settings-recovery-key-replace-btn' : 'settings-recovery-key-create-btn'} onClick={start}>
            {hasRecoveryKey ? 'Replace recovery key' : 'Create recovery key'}
          </Button>
        ) : undefined}
      />
      {step.kind === 'show' ? (
        <Panel tone="sunken" padding="sm" data-debug-id="settings-recovery-key-words" className="mt-3 flex flex-col gap-3">
          <Text as="p" role="body-sm">Write these 12 words down, in order. They are shown once and never stored; anyone with them can restore your vault.</Text>
          <ol className="grid grid-cols-2 gap-1 sm:grid-cols-3">
            {step.words.map((w, i) => <li key={i} data-debug-id={`settings-recovery-key-word-${i + 1}`}><Text as="code" role="code">{i + 1}. {w}</Text></li>)}
          </ol>
          <div data-debug-id="settings-recovery-key-export" className="flex flex-wrap items-center gap-2">
            <Button size="sm" className={SETTINGS_TAP_TARGET} variant="ghost" leading={<Icon name="copy" size="sm" />} data-debug-id="settings-recovery-key-copy-btn" onClick={() => void runExport('Copied to the clipboard.', () => copyRecoveryWords(step.words))}>Copy</Button>
            <Button size="sm" className={SETTINGS_TAP_TARGET} variant="ghost" leading={<Icon name="download" size="sm" />} data-debug-id="settings-recovery-key-download-btn" onClick={() => void runExport('Downloaded as a text file.', () => downloadRecoveryWords(step.words))}>Download</Button>
            <Button size="sm" className={SETTINGS_TAP_TARGET} variant="ghost" leading={<Icon name="file" size="sm" />} data-debug-id="settings-recovery-key-print-btn" onClick={() => void runExport('Sent to the printer.', () => printRecoveryWords(step.words))}>Print</Button>
            {exported ? <Text as="span" role="caption" tone="muted" aria-live="polite" data-debug-id="settings-recovery-key-export-status">{exported}</Text> : null}
          </div>
          <Text as="p" role="caption" tone="muted" className="m-0" data-debug-id="settings-recovery-key-export-caution">Any copy can restore your vault. Keep it offline: clear the clipboard after pasting, and delete the downloaded file once it is stored somewhere safe.</Text>
          <div className="flex gap-2">
            <Button size="sm" className={SETTINGS_TAP_TARGET} variant="primary" data-debug-id="settings-recovery-key-written-btn" onClick={() => setStep({ kind: 'confirm', words: step.words, entropyHex: step.entropyHex, positions: pickConfirmPositions() })}>I wrote them down</Button>
            <Button size="sm" className={SETTINGS_TAP_TARGET} variant="ghost" data-debug-id="settings-recovery-key-cancel-btn" onClick={cancel}>Cancel</Button>
          </div>
        </Panel>
      ) : null}
      {step.kind === 'confirm' ? (
        <Panel tone="sunken" padding="sm" data-debug-id="settings-recovery-key-confirm" className="mt-3 flex flex-col gap-2">
          <Text as="p" role="body-sm">Enter these words from your list to confirm.</Text>
          {step.positions.map((p, i) => (
            <label key={p} className="flex items-center gap-2">
              <Text as="span" role="label" tone="muted" data-debug-id={`settings-recovery-key-confirm-label-${i}`} className="w-16 shrink-0 tabular-nums">Word {p + 1}</Text>
              <Input id={`settings-recovery-key-confirm-${i}`} data-debug-id={`settings-recovery-key-confirm-input-${i}`} className="min-w-0 max-w-xs flex-1" value={typed[i]} onChange={(v: string) => setTyped((t) => t.map((x, j) => (j === i ? v : x)))} />
            </label>
          ))}
          <div className="flex gap-2">
            <Button size="sm" className={SETTINGS_TAP_TARGET} variant="primary" data-debug-id="settings-recovery-key-confirm-btn" loading={busy} onClick={() => void finish()}>{hasRecoveryKey ? 'Replace recovery key' : 'Create recovery key'}</Button>
            <Button size="sm" className={SETTINGS_TAP_TARGET} variant="ghost" data-debug-id="settings-recovery-key-confirm-cancel-btn" onClick={cancel}>Cancel</Button>
          </div>
        </Panel>
      ) : null}
      {notice ? <div data-debug-id="settings-recovery-key-notice" className="mt-3"><Alert tone="success">
        {notice}
        {created ? <div className="mt-2"><ButtonLink size="sm" className={SETTINGS_TAP_TARGET} variant="primary" href={buildRouteHash('/settings/bridges', '')} data-debug-id="settings-recovery-key-next-bridge">Next: add a bridge</ButtonLink></div> : null}
      </Alert></div> : null}
      {error ? <div data-debug-id="settings-recovery-key-error" className="mt-3"><Alert tone="danger">{error}</Alert></div> : null}
    </Panel>
  );
}
