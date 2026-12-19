import { useEffect, useRef, useState } from 'react';
import { Button, ButtonLink, Icon, IconButton, Menu, Text } from '@ui';
import { useCallManager, useCallSnapshot } from './CallProvider';
import { useVoiceCallProfile } from '../../api/endpoints/voiceCall';
import { copyTextToClipboard } from '../../utils/artifactAnnotations';
import { buildRouteHash } from '../../utils/appLocation';
import type { CallTarget, SpeakerEnrollmentProblem, SpeakerLockNotice, TranscriptCaption } from '../../services/voice/CallManager';

const states = { waking: 'Waking', listening: 'Listening', thinking: 'Thinking', speaking: 'Speaking', paused: 'Paused' };
const muteLabel = 'Mute speech to agent (voice commands stay on)';
const focus = 'focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-focus';
// Keep the desktop control compact and keep the touch target on narrow or touch-only screens.
const callAction = 'window-no-drag shrink-0 max-sm:min-h-11 max-sm:min-w-11 [@media(pointer:coarse)]:min-h-11 [@media(pointer:coarse)]:min-w-11';


/** Whether a call to `target` can start now, why not, and how to start it. */
function useCallAction(target: CallTarget, disabledReason?: string) {
  const manager = useCallManager();
  const { active } = useCallSnapshot();
  const profile = useVoiceCallProfile(undefined, { skip: !manager || Boolean(disabledReason), refetchOnMountOrArgChange: true });
  if (!manager) return null;
  const reason = disabledReason || (active?.target.agentId === target.agentId ? 'Already in a call with ' + target.name + '.' :
    active?.state === 'waking' ? 'Wait for the current call to connect.' : '') ||
    (profile.isFetching ? 'Checking voice settings…' : '') ||
    (profile.isError ? 'Voice settings could not be loaded.' : '') ||
    (!profile.currentData ? 'Set up a voice profile under Voice in Settings.' : !profile.currentData.enabled ? 'Voice is off under Voice in Settings.' :
      !profile.currentData.stt_provider_id || !profile.currentData.tts_provider_id ? 'Choose speech providers under Voice in Settings.' : '');
  const start = () => { if (!reason && profile.currentData) void manager.start(target, profile.currentData); };
  return { reason, start };
}

export function CallButton({ target, disabledReason }: { target: CallTarget; disabledReason?: string }) {
  const call = useCallAction(target, disabledReason);
  if (!call) return null;
  const { reason, start } = call;
  return <button type="button" aria-label={reason ? 'Call unavailable. ' + reason : 'Call ' + target.name}
    aria-disabled={Boolean(reason)} title={reason || 'Call ' + target.name} data-debug-id="conversation-call-btn"
    className={'window-no-drag inline-flex size-11 shrink-0 items-center justify-center rounded-[var(--radius-md)] text-muted transition-colors md:size-8 ' +
      'aria-disabled:opacity-[.45] aria-[disabled=false]:hover:bg-neutral-soft aria-[disabled=false]:hover:text-primary ' + focus}
    onClick={start}>
    <Icon name="phone" size="md" />
  </button>;
}

/** The call action as a row in a menu (the phone header keeps its room for the chain title). */
export function CallMenuItem({ target, disabledReason, onDone }: { target: CallTarget; disabledReason?: string; onDone?: () => void }) {
  const call = useCallAction(target, disabledReason);
  if (!call) return null;
  const { reason, start } = call;
  return <Menu.Item data-debug-id="conversation-call-menu-item" disabled={Boolean(reason)} title={reason || undefined}
    onClick={() => { onDone?.(); start(); }}>
    <Icon name="phone" size={15} />
    <span className="min-w-0">
      <span className="block truncate">{'Call ' + target.name}</span>
      {reason ? <span className="block truncate text-caption text-faint">{reason}</span> : null}
    </span>
  </Menu.Item>;
}

function Waveform({ analyser, running }: { analyser?: AnalyserNode; running: boolean }) {
  const canvas = useRef<HTMLCanvasElement>(null);
  useEffect(() => {
    const node = canvas.current;
    const context = node?.getContext('2d');
    if (!node || !context) return;
    const samples = new Uint8Array(analyser?.fftSize ?? 256);
    const animated = running && Boolean(analyser);
    let width = 0;
    let height = 0;
    let color = '';
    let frame = 0;

    // Bars: the level of each slice of the latest samples; idle shows a dotted baseline.
    const BAR = 2;
    const GAP = 3;
    const draw = () => {
      if (!width || !height) return;
      context.clearRect(0, 0, width, height);
      context.fillStyle = color;
      const middle = height / 2;
      const count = Math.max(1, Math.floor((width + GAP) / (BAR + GAP)));
      if (running && analyser) analyser.getByteTimeDomainData(samples);
      const per = Math.max(1, Math.floor(samples.length / count));
      for (let b = 0; b < count; b++) {
        let level = 0;
        if (running && analyser) {
          for (let i = b * per; i < Math.min(samples.length, (b + 1) * per); i++) level = Math.max(level, Math.abs(samples[i] / 128 - 1));
        }
        const h = level > 0.01 ? Math.max(BAR, Math.min(height, level * height * 1.6)) : BAR;
        const x = b * (BAR + GAP);
        context.beginPath();
        if (typeof context.roundRect === 'function') context.roundRect(x, middle - h / 2, BAR, h, BAR / 2);
        else context.rect(x, middle - h / 2, BAR, h);
        context.fill();
      }
    };
    const resize = () => {
      ({ width, height } = node.getBoundingClientRect());
      const dpr = window.devicePixelRatio;
      const pixelsWide = Math.round(width * dpr);
      const pixelsHigh = Math.round(height * dpr);
      if (node.width !== pixelsWide) node.width = pixelsWide;
      if (node.height !== pixelsHigh) node.height = pixelsHigh;
      if (!pixelsWide || !pixelsHigh) return;
      // Draw in CSS pixels so the stroke and amplitude stay the same on dense displays.
      context.setTransform(pixelsWide / width, 0, 0, pixelsHigh / height, 0, 0);
      color = getComputedStyle(node).color;
      draw();
    };
    const tick = () => {
      draw();
      frame = requestAnimationFrame(tick);
    };
    const observer = new ResizeObserver(resize);
    observer.observe(node);
    window.addEventListener('resize', resize);
    resize();
    if (animated) frame = requestAnimationFrame(tick);
    return () => {
      observer.disconnect();
      window.removeEventListener('resize', resize);
      cancelAnimationFrame(frame);
    };
  }, [analyser, running]);
  return <canvas ref={canvas} className={'h-6 w-full min-w-0 ' + (running ? 'text-info' : 'text-faint')}
    aria-hidden="true" data-debug-id="voice-playback-waveform" />;
}

function SpeechCaption({ caption }: { caption: TranscriptCaption }) {
  const label = caption.state === 'command' ? caption.text : caption.state === 'not-sent' ? 'Not sent: ' + caption.reason :
    caption.state === 'sending' ? 'Sending' : caption.state === 'sent' ? 'Sent' : caption.state === 'held' ? 'Held until you say “over”' : '';
  return <p className="mt-2 flex min-w-0 flex-wrap gap-x-2 text-body-sm text-muted" data-debug-id="voice-transcript-caption">
    {caption.state !== 'not-sent' && caption.state !== 'command' && <span className="min-w-0 [overflow-wrap:anywhere]">
      <span className="font-medium text-primary">You:</span>{' '}
      <bdi dir="auto">{caption.text}</bdi>
    </span>}
    {label && <span role="status">{label}</span>}
  </p>;
}

/** Settings > Voice, scrolled to the Speaker lock section. */
export const SPEAKER_LOCK_SETTINGS_HREF = buildRouteHash('/settings/voice', 'section=speaker-lock');
const speakerProblem: Record<SpeakerEnrollmentProblem, string> = {
  'missing embedding': 'no voice is enrolled',
  'model mismatch': 'it was recorded with a different voice model',
  'dimension mismatch': 'it was recorded with a different voice model',
  'invalid threshold': 'its match threshold is invalid',
};

/** Speaker lock feedback: a rejected utterance, or an enrollment this call cannot use. */
function SpeakerLockCaption({ notice, onTurnOff, onDismiss }: { notice: SpeakerLockNotice; onTurnOff: () => void; onDismiss: () => void }) {
  const unusable = notice.kind === 'unusable';
  const text = unusable
    ? 'Speaker lock is off for this call: ' + speakerProblem[notice.reason] + '. Re-enroll to use it again.'
    : notice.reason === 'below threshold' ? 'Speaker lock didn’t recognise your voice, so that wasn’t sent.'
      : 'Speaker lock couldn’t check your voice, so that wasn’t sent.';
  return <div className="mt-2 flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1" data-debug-id="voice-speaker-lock-notice"
    data-kind={notice.kind}>
    <p role={unusable ? 'alert' : 'status'} className={'min-w-0 flex-1 basis-48 break-words text-body-sm ' + (unusable ? 'text-warning' : 'text-muted')}
      data-debug-id="voice-speaker-lock-text">
      <Icon name="mic" size="sm" className="mr-1 inline-block align-[-2px]" />{text}
    </p>
    <span className="flex shrink-0 flex-wrap items-center gap-1">
      <ButtonLink href={SPEAKER_LOCK_SETTINGS_HREF} size="sm" variant="secondary" className={callAction}
        data-debug-id="voice-speaker-lock-reenroll">Re-enroll</ButtonLink>
      {unusable
        ? <IconButton icon="close" label="Dismiss" size="sm" className={callAction} onClick={onDismiss}
          data-debug-id="voice-speaker-lock-dismiss" />
        : <Button size="sm" variant="ghost" className={callAction} onClick={onTurnOff}
          data-debug-id="voice-speaker-lock-off">Turn off for this call</Button>}
    </span>
  </div>;
}

const HINTS = ['Computer, mute', 'Computer, unmute', 'Computer, end call'];
const WALKIE_HINTS = ['over', 'over and out', 'Computer, mute'];

/**
 * Now and then a voice-command hint takes the waveform's place for a few
 * seconds (a random 7–14 s gap, about 3.5 s on screen), then the waveform returns.
 */
function useCommandHint(enabled: boolean, hints: readonly string[] = HINTS): string {
  const [hint, setHint] = useState('');
  useEffect(() => {
    if (!enabled) { setHint(''); return; }
    let timer: ReturnType<typeof setTimeout>;
    let next = Math.floor(Math.random() * hints.length);
    const schedule = () => {
      timer = setTimeout(() => {
        setHint(hints[next % hints.length]);
        next += 1;
        timer = setTimeout(() => { setHint(''); schedule(); }, 3500);
      }, 7000 + Math.random() * 7000);
    };
    schedule();
    return () => clearTimeout(timer);
  }, [enabled, hints]);
  return hint;
}

function useElapsed(since: number | undefined): string {
  const [now, setNow] = useState(Date.now);
  useEffect(() => {
    if (since === undefined) return;
    const timer = setInterval(() => setNow(Date.now()), 1000);
    return () => clearInterval(timer);
  }, [since]);
  return since === undefined ? '' : formatDuration(now - since);
}

const STATE_DOT: Record<keyof typeof states, string> = {
  waking: 'bg-faint',
  listening: 'bg-success',
  thinking: 'bg-info',
  speaking: 'bg-info',
  paused: 'bg-faint',
};

/**
 * The call above the composer: one row with who and what state, the timer, a
 * waveform (a voice-command hint replaces it now and then), Mute, a menu with
 * Copy voice diagnostics, and End. Captions and errors show under it only when present.
 */
export function CallStrip({ conversationId }: { conversationId: string }) {
  const manager = useCallManager();
  const { active, error } = useCallSnapshot();
  const here = active?.target.conversationId === conversationId;
  const issue = error?.target.conversationId === conversationId ? error.text : '';
  const live = Boolean(here && active && active.state !== 'waking' && active.state !== 'paused');
  const walkie = Boolean(here && active?.walkieTalkie);
  const randomHint = useCommandHint(live && !active?.walkieHint, walkie ? WALKIE_HINTS : HINTS);
  // Held speech after ~10 s of silence: the reminder stays until you speak again.
  const sayOver = Boolean(here && active?.walkieHint);
  const hint = sayOver ? '' : randomHint;
  const showHint = sayOver || Boolean(hint);
  const elapsed = useElapsed(here && active && active.state !== 'waking' ? active.since : undefined);
  const [menuOpen, setMenuOpen] = useState(false);
  const [copyResult, setCopyResult] = useState('');
  const [manual, setManual] = useState('');
  if (!manager || (!here && !issue)) return null;
  const copyDiagnostics = () => {
    const text = manager.diagnosticsText();
    // Start the clipboard write in the tap handler. Safari drops the
    // transient user gesture if the app awaits before writing.
    void copyTextToClipboard(text).then(() => {
      setManual('');
      setCopyResult('Voice diagnostics copied');
    }, () => {
      setManual(text);
      setCopyResult('Could not copy automatically. Select and copy the diagnostics below.');
    });
  };
  const stateText = active ? (active.state === 'waking' ? 'Connecting…' : active.muted && active.state === 'listening' ? 'Muted' : states[active.state]) : '';
  return <section aria-label="Voice call" data-debug-id="conversation-call-strip"
    className="mb-2 min-w-0 rounded-[var(--radius-lg)] border border-subtle bg-surface-raised">
    {here && active && <div className="flex min-h-[52px] min-w-0 items-center gap-3 py-1.5 pl-4 pr-2 max-sm:flex-wrap">
      <span aria-hidden="true" className={'size-2 shrink-0 rounded-full ring-4 ring-neutral-soft ' + STATE_DOT[active.state] + (active.state === 'waking' ? ' motion-safe:animate-pulse' : '')} />
      <span className="flex min-w-0 shrink-0 items-baseline gap-2">
        <span className="max-w-[16ch] truncate text-body-sm font-semibold text-primary" data-debug-id="voice-call-recipient" title={'Call with ' + active.target.name}>
          <span className="sr-only">Call with </span><bdi>{active.target.name}</bdi>
        </span>
        <span className="text-caption text-muted" data-debug-id="voice-call-phase" role="status">{stateText}</span>
        {elapsed && <time className="font-mono text-caption tabular-nums text-faint">{elapsed}</time>}
        {walkie && <span className="text-caption text-faint" data-debug-id="voice-walkie-talkie-badge" title="Say “over” to send, “over and out” to end the call">· Walkie-talkie</span>}
      </span>
      {active.state === 'paused' &&
        <IconButton icon="play" label="Resume" variant="solid" size="sm" className={callAction}
          onClick={manager.resumeAudio} data-debug-id="voice-call-resume-btn" />}
      <div className="relative flex h-7 min-w-[64px] flex-1 items-center">
        <div className={'flex w-full items-center transition-opacity duration-300 ' + (showHint ? 'opacity-0' : 'opacity-100')}>
          <Waveform analyser={active.analyser} running={active.state === 'speaking'} />
        </div>
        <p aria-live="polite" data-debug-id="voice-call-command-hint"
          className={'pointer-events-none absolute inset-0 flex items-center justify-center gap-2 truncate text-caption transition-opacity duration-300 ' + (showHint ? 'opacity-100' : 'opacity-0') + (sayOver ? ' text-accent' : ' text-muted')}>
          {sayOver ? <><Icon name="mic" size="sm" className="shrink-0" /><span className="truncate">Say <span className="font-semibold">“over”</span> to send your message</span></>
            : hint ? <><Icon name="mic" size="sm" className="shrink-0" /><span className="truncate">Try saying <span className="text-primary">“{hint}”</span></span></> : null}
        </p>
      </div>
      <div className="flex shrink-0 items-center gap-1">
        <IconButton icon="mic" pressedIcon="mic-off" label={muteLabel} pressed={active.muted}
          size="sm" className={callAction} onClick={manager.toggleMute} data-debug-id="voice-call-mute-btn" />
        <Menu align="end" side="top" label="Call options" open={menuOpen} onOpenChange={setMenuOpen}
          trigger={<IconButton icon="more-horizontal" label="Call options" size="sm" className={callAction} data-debug-id="voice-call-options-btn" />}>
          <Menu.CheckboxItem checked={walkie} data-debug-id="voice-walkie-talkie-toggle"
            onClick={() => manager.setWalkieTalkie(!walkie)}>
            Walkie-talkie mode
          </Menu.CheckboxItem>
          <Menu.Item data-debug-id="voice-copy-diagnostics" onClick={() => { copyDiagnostics(); setMenuOpen(false); }}>
            <Icon name="copy" size={15} />
            <span>Copy voice diagnostics</span>
          </Menu.Item>
        </Menu>
        <Button variant="danger" size="sm" leading={<Icon name="phone-hangup" size="sm" />} className={callAction}
          onClick={manager.hangup} data-debug-id="voice-call-hangup-btn" aria-label="Hang up">End</Button>
      </div>
    </div>}
    {(active?.caption && here) || (here && active?.transcript) || (here && active?.speakerNotice) || copyResult || manual ? <div className="border-t border-subtle px-4 pb-2">
      {active?.caption && here && <p role="status" className="mt-2 break-words text-body-sm text-muted" data-debug-id="voice-call-caption">{active.caption}</p>}
      {here && active?.transcript && <SpeechCaption caption={active.transcript} />}
      {here && active?.speakerNotice && <SpeakerLockCaption notice={active.speakerNotice}
        onTurnOff={manager.disableSpeakerLock} onDismiss={manager.dismissSpeakerNotice} />}
      {copyResult && <p role="status" className="mt-2 text-caption text-muted">{copyResult}</p>}
      {manual && <textarea readOnly value={manual} aria-label="Voice diagnostics"
        className="mt-1 w-full rounded-[var(--radius-md)] border border-subtle bg-surface p-2 text-body-sm text-primary"
        onFocus={event => event.currentTarget.select()} />}
    </div> : null}
    {issue && <div className="m-2 mt-0 flex flex-wrap items-center justify-between gap-2 rounded-[var(--radius-md)] bg-danger-soft px-3 py-2">
      <p role="alert" className="min-w-0 flex-1 break-words text-body-sm text-danger">{issue}</p>
      {here && error?.retrySpeech && <IconButton icon="refresh" label="Retry message" variant="solid"
        size="sm" className={callAction} onClick={manager.retrySpeech}
        disabled={active?.state === 'paused' || active?.state === 'waking'}
        data-debug-id="voice-call-retry-message" />}
      <IconButton icon="close" label="Dismiss" size="sm" className={callAction}
        onClick={manager.dismiss} data-debug-id="voice-call-dismiss-error" />
    </div>}
  </section>;
}

function formatDuration(milliseconds: number) {
  const s = Math.max(0, Math.floor(milliseconds / 1000));
  const parts = [Math.floor(s / 60) % 60, s % 60].map(n => String(n).padStart(2, '0'));
  if (s >= 3600) parts.unshift(String(Math.floor(s / 3600)));
  return parts.join(':');
}
export function CallIndicator({ compact = false }: { compact?: boolean }) {
  const manager = useCallManager();
  const { active } = useCallSnapshot();
  const [now, setNow] = useState(Date.now);
  const since = active?.since;
  useEffect(() => {
    if (since === undefined) return;
    const tick = () => setNow(Date.now());
    tick();
    const timer = setInterval(tick, 1000);
    return () => clearInterval(timer);
  }, [since]);
  if (!manager || !active) return null;
  return <div data-debug-id="voice-status-indicator" className="flex max-w-full min-w-0 flex-wrap items-center justify-end gap-1 rounded-[var(--radius-md)] bg-surface-raised px-1">
    <a href={active.target.href} data-debug-id="voice-status-return-link"
      className={'window-no-drag inline-flex min-h-11 min-w-0 flex-1 items-center gap-1 rounded-[var(--radius-md)] px-2 text-caption text-primary hover:bg-neutral-soft md:min-h-7 ' + focus}
      title={'Return to ' + active.target.name + ' (' + states[active.state] + ')'}>
      <Icon name="phone" size="sm" className="shrink-0 text-muted" />
      <span className={(compact ? 'max-w-[9ch]' : 'max-w-[15ch]') + ' min-w-0 truncate'}>{active.target.name}</span>
      <time className="shrink-0 tabular-nums text-muted">{formatDuration(now - active.since)}</time>
      <span className={'shrink-0 ' + (active.state === 'paused' ? 'text-muted' : 'text-info')}>{states[active.state]}</span>
    </a>
    <IconButton icon="mic" pressedIcon="mic-off" label={muteLabel} pressed={active.muted}
      size="sm" className={callAction} onClick={manager.toggleMute} data-debug-id="voice-status-mute-btn" />
    <IconButton icon="phone-hangup" label="Hang up" variant="danger" size="sm"
      className={callAction + ' bg-danger-soft'} onClick={manager.hangup} data-debug-id="voice-status-hangup-btn" />
  </div>;
}

export function CallConflictDialog() {
  const manager = useCallManager();
  const { conflict } = useCallSnapshot();
  const profile = useVoiceCallProfile(undefined, { skip: !conflict });
  const dialog = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    const node = dialog.current;
    if (!node) return;
    node.showModal();
    return () => node.close();
  }, [conflict]);
  if (!manager || !conflict) return null;
  const sameAgent = conflict.focus.agent_instance_id === conflict.target.agentId;
  const decide = (choice: 'move' | 'replace') => {
    if (profile.currentData && !profile.isFetching) void manager.start(conflict.target, profile.currentData, choice);
  };
  return <dialog ref={dialog} aria-labelledby="voice-conflict-title" data-debug-id="voice-conflict-dialog"
      onCancel={event => { event.preventDefault(); manager.dismiss(); }}
      aria-describedby="voice-conflict-description"
      className="m-auto w-[calc(100%_-_var(--space-8))] max-w-md rounded-[var(--radius-xl)] border border-subtle bg-surface-raised p-4 text-primary shadow-overlay backdrop:bg-scrim">
    <Text as="h2" role="heading" id="voice-conflict-title">A call is already active</Text>
    <Text as="p" role="body" tone="muted" id="voice-conflict-description" className="mt-2">
      {sameAgent
        ? 'Moving the call here stops its microphone and playback on the other device.'
        : <>Move the call to <bdi>{conflict.target.name}</bdi> to send your speech and hear replies there. The current agent will stop receiving audio from this call.</>}
    </Text>
    <div className="mt-6 flex flex-wrap justify-end gap-2">
      <IconButton autoFocus icon="close" label="Cancel" size="sm" className={callAction}
        onClick={manager.dismiss} data-debug-id="voice-conflict-cancel-btn" />
      {!sameAgent && <IconButton icon="refresh" label="End it and start new" variant="solid" size="sm" className={callAction}
        disabled={!profile.currentData || profile.isFetching}
        onClick={() => decide('replace')} data-debug-id="voice-conflict-replace-btn" />}
      <IconButton icon={sameAgent ? 'device' : 'phone'} label={sameAgent ? 'Move call here' : 'Move call to ' + conflict.target.name}
        variant="primary" size="sm" className={callAction}
        disabled={!profile.currentData || profile.isFetching}
        onClick={() => decide('move')} data-debug-id="voice-conflict-move-btn" />
    </div>
  </dialog>;
}
