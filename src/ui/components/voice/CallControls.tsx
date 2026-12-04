import { useEffect, useRef, useState } from 'react';
import { Button, Icon, IconButton, StatusPill, Text } from '@ui';
import { useCallManager, useCallSnapshot } from './CallProvider';
import { useVoiceCallProfile } from '../../api/endpoints/voiceCall';
import { copyTextToClipboard } from '../../utils/artifactAnnotations';
import type { CallTarget, TranscriptCaption } from '../../services/voice/CallManager';

const states = { waking: 'Waking', listening: 'Listening', thinking: 'Thinking', speaking: 'Speaking', paused: 'Paused' };
const muteLabel = 'Mute speech to agent (voice commands stay on)';
const focus = 'focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-focus';
// Keep the desktop control compact and keep the touch target on narrow or touch-only screens.
const callAction = 'window-no-drag shrink-0 max-sm:min-h-11 max-sm:min-w-11 [@media(pointer:coarse)]:min-h-11 [@media(pointer:coarse)]:min-w-11';


export function CallButton({ target, disabledReason }: { target: CallTarget; disabledReason?: string }) {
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
  return <button type="button" aria-label={reason ? 'Call unavailable. ' + reason : 'Call ' + target.name}
    aria-disabled={Boolean(reason)} title={reason || 'Call ' + target.name} data-debug-id="conversation-call-btn"
    className={'window-no-drag inline-flex size-11 shrink-0 items-center justify-center rounded-[var(--radius-md)] text-muted transition-colors md:size-8 ' +
      'aria-disabled:opacity-[.45] aria-[disabled=false]:hover:bg-neutral-soft aria-[disabled=false]:hover:text-primary ' + focus}
    onClick={() => { if (!reason && profile.currentData) void manager.start(target, profile.currentData); }}>
    <Icon name="phone" size="md" />
  </button>;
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

    const draw = () => {
      if (!width || !height) return;
      context.clearRect(0, 0, width, height);
      context.strokeStyle = color;
      context.lineWidth = 2;
      context.beginPath();
      const middle = height / 2;
      if (running && analyser) {
        analyser.getByteTimeDomainData(samples);
        const amplitude = Math.min(middle * 0.9, Math.max(0, middle - context.lineWidth / 2));
        for (let i = 0; i < samples.length; i++) {
          const x = i / (samples.length - 1) * width;
          const y = middle + (samples[i] / 128 - 1) * amplitude;
          if (i === 0) context.moveTo(x, y); else context.lineTo(x, y);
        }
      } else { context.moveTo(0, middle); context.lineTo(width, middle); }
      context.stroke();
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
  return <canvas ref={canvas} className="h-5 w-0 min-w-0 flex-1 text-muted"
    aria-hidden="true" data-debug-id="voice-playback-waveform" />;
}

function SpeechCaption({ caption }: { caption: TranscriptCaption }) {
  const label = caption.state === 'command' ? caption.text : caption.state === 'not-sent' ? 'Not sent: ' + caption.reason :
    caption.state === 'sending' ? 'Sending' : caption.state === 'sent' ? 'Sent' : '';
  return <p className="mt-2 flex min-w-0 flex-wrap gap-x-2 text-body-sm text-muted" data-debug-id="voice-transcript-caption">
    {caption.state !== 'not-sent' && caption.state !== 'command' && <span className="min-w-0 [overflow-wrap:anywhere]">
      <span className="font-medium text-primary">You:</span>{' '}
      <bdi dir="auto">{caption.text}</bdi>
    </span>}
    {label && <span role="status">{label}</span>}
  </p>;
}

function CopyVoiceDiagnostics({ read }: { read: () => string }) {
  const [result, setResult] = useState('');
  const [manual, setManual] = useState('');
  return <div className="mt-1">
    <div className="flex flex-wrap items-center gap-x-2">
      <Button variant="ghost" size="sm" leading="copy" className={callAction}
        data-debug-id="voice-copy-diagnostics" onClick={() => {
          const text = read();
          // Start the clipboard write in the tap handler. Safari drops the
          // transient user gesture if the app awaits before writing.
          void copyTextToClipboard(text).then(() => {
            setManual('');
            setResult('Voice diagnostics copied');
          }, () => {
            setManual(text);
            setResult('Could not copy automatically. Select and copy the diagnostics below.');
          });
        }}>Copy voice diagnostics</Button>
      <span role="status" className="text-caption text-muted">{result}</span>
    </div>
    {manual && <textarea readOnly value={manual} aria-label="Voice diagnostics"
      className="mt-1 w-full rounded-[var(--radius-md)] border border-subtle bg-surface-raised p-2 text-body-sm text-primary"
      onFocus={event => event.currentTarget.select()} />}
  </div>;
}

export function CallStrip({ conversationId }: { conversationId: string }) {
  const manager = useCallManager();
  const { active, error } = useCallSnapshot();
  const here = active?.target.conversationId === conversationId;
  const issue = error?.target.conversationId === conversationId ? error.text : '';
  if (!manager || (!here && !issue)) return null;
  return <section aria-label="Voice call" data-debug-id="conversation-call-strip"
    className="mb-2 min-w-0 rounded-[var(--radius-lg)] border border-subtle bg-surface-raised px-3 py-2">
    {here && <Text as="p" role="caption" className="mb-1 break-words" data-debug-id="voice-call-recipient">
      Call with <bdi>{active.target.name}</bdi>
    </Text>}
    {here && <div className={'flex items-center gap-2' + (active.state === 'paused' ? ' max-[359px]:flex-wrap' : '')}>
      <div className={'flex shrink-0' + (active.state === 'paused' ? ' max-[359px]:basis-full' : '')}>
        <StatusPill tone={active.state === 'paused' ? 'neutral' : 'info'}>
          <Icon name="phone" size="sm" />
          <span data-debug-id="voice-call-phase">{states[active.state]}</span>
        </StatusPill>
      </div>
      {active.state === 'paused' &&
        <IconButton icon="play" label="Resume" variant="solid" size="sm" className={callAction}
          onClick={manager.resumeAudio} data-debug-id="voice-call-resume-btn" />}
      <Waveform analyser={active.analyser} running={active.state === 'speaking'} />
      <div className="flex shrink-0 items-center gap-1">
        <IconButton icon="mic" pressedIcon="mic-off" label={muteLabel} pressed={active.muted}
          size="sm" className={callAction} onClick={manager.toggleMute} data-debug-id="voice-call-mute-btn" />
        <IconButton icon="phone-hangup" label="Hang up" variant="danger" size="sm"
          className={callAction + ' bg-danger-soft'} onClick={manager.hangup} data-debug-id="voice-call-hangup-btn" />
      </div>
    </div>}
    {here && <Text as="p" role="body-sm" tone="muted" className="mt-2 break-words" data-debug-id="voice-call-command-hint">
      Say “Computer mute”, “Computer unmute”, or “Computer end call”.
    </Text>}
    {active?.caption && here && <p role="status" className="mt-2 break-words text-body-sm text-muted" data-debug-id="voice-call-caption">{active.caption}</p>}
    {here && active.transcript && <SpeechCaption caption={active.transcript} />}
    {issue && <div className="flex flex-wrap items-center justify-between gap-2 rounded-[var(--radius-lg)] bg-danger-soft px-3 py-2">
      <p role="alert" className="min-w-0 flex-1 break-words text-body-sm text-danger">{issue}</p>
      {here && error?.retrySpeech && <IconButton icon="refresh" label="Retry message" variant="solid"
        size="sm" className={callAction} onClick={manager.retrySpeech}
        disabled={active.state === 'paused' || active.state === 'waking'}
        data-debug-id="voice-call-retry-message" />}
      <IconButton icon="close" label="Dismiss" size="sm" className={callAction}
        onClick={manager.dismiss} data-debug-id="voice-call-dismiss-error" />
    </div>}
    <CopyVoiceDiagnostics key={conversationId} read={manager.diagnosticsText} />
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
