import { useEffect, useRef, useState } from 'react';
import { Icon, IconButton } from '@ui';
import { useCallManager, useCallSnapshot } from './CallProvider';
import { useVoiceCallProfile } from '../../api/endpoints/voiceCall';
import type { CallTarget, TranscriptCaption } from '../../services/voice/CallManager';

const states = { waking: 'Waking', listening: 'Listening', thinking: 'Thinking', speaking: 'Speaking', paused: 'Paused' };
const button = 'window-no-drag rounded-md px-2 py-1 font-medium hover:bg-neutral-soft focus-visible:shadow-focus';
const tap = " min-h-10 shrink-0 sm:min-h-0";
// Keep the desktop control compact and keep the touch target on narrow or touch-only screens.
const callAction = 'window-no-drag shrink-0 max-sm:min-h-11 max-sm:min-w-11 [@media(pointer:coarse)]:min-h-11 [@media(pointer:coarse)]:min-w-11';

export function CallButton({ target, disabledReason }: { target: CallTarget; disabledReason?: string }) {
  const manager = useCallManager();
  const { active } = useCallSnapshot();
  const profile = useVoiceCallProfile(undefined, { skip: !manager || Boolean(disabledReason), refetchOnMountOrArgChange: true });
  if (!manager) return null;
  const reason = disabledReason || (active ? 'Hang up the current call first.' : '') ||
    (profile.isFetching ? 'Checking voice settings…' : '') ||
    (profile.isError ? 'Voice settings could not be loaded.' : '') ||
    (!profile.currentData ? 'Set up a voice profile in Settings → Voice.' : !profile.currentData.enabled ? 'Voice is off in Settings → Voice.' :
      !profile.currentData.stt_provider_id || !profile.currentData.tts_provider_id ? 'Choose speech providers in Settings → Voice.' : '');
  return <button type="button" aria-label={reason ? 'Call unavailable. ' + reason : 'Call ' + target.name}
    aria-disabled={Boolean(reason)} title={reason || 'Call ' + target.name} data-debug-id="conversation-call-btn"
    className={button + tap + ' min-w-10 text-muted aria-disabled:opacity-50'}
    onClick={() => { if (!reason && profile.currentData) void manager.start(target, profile.currentData); }}>
    <Icon name="phone" size={15} />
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
  return <canvas ref={canvas} width={168} height={30} className="h-[22px] w-0 min-w-0 flex-1 text-accent"
    aria-hidden="true" data-debug-id="voice-playback-waveform" />;
}

function SpeechCaption({ caption }: { caption: TranscriptCaption }) {
  const label = caption.state === 'not-sent' ? 'Not sent: ' + caption.reason :
    caption.state === 'sending' ? 'Sending' : caption.state === 'sent' ? 'Sent' : '';
  return <p className="mt-1 flex min-w-0 flex-wrap gap-x-2 text-muted" data-debug-id="voice-transcript-caption">
    {caption.state !== 'not-sent' && <span className="min-w-0 [overflow-wrap:anywhere]">
      <span className="font-medium text-primary">You:</span>{' '}
      <bdi dir="auto">{caption.text}</bdi>
    </span>}
    {label && <span role="status">{label}</span>}
  </p>;
}

export function CallStrip({ conversationId }: { conversationId: string }) {
  const manager = useCallManager();
  const { active, error } = useCallSnapshot();
  const here = active?.target.conversationId === conversationId;
  const issue = error?.target.conversationId === conversationId ? error.text : '';
  if (!manager || (!here && !issue)) return null;
  return <section aria-label="Voice call" data-debug-id="conversation-call-strip"
    className="mb-1.5 min-w-0 rounded-xl border border-subtle bg-surface-raised px-3 py-2 text-xs">
    {here && <div className="flex items-center gap-2">
      <Icon name="phone" size={15} className="shrink-0 text-accent" />
      <span className="shrink-0 font-medium text-primary" data-debug-id="voice-call-phase">{states[active.state]}</span>
      {active.state === 'paused' &&
        <IconButton icon="play" label="Resume" size="sm" className={callAction}
          onClick={manager.resumeAudio} data-debug-id="voice-call-resume-btn" />}
      <Waveform analyser={active.analyser} running={active.state === 'speaking'} />
      <div className="flex shrink-0 items-center gap-1">
        <IconButton icon="mic" pressedIcon="mic-off" label="Mute microphone" pressed={active.muted}
          size="sm" className={callAction} onClick={manager.toggleMute} data-debug-id="voice-call-mute-btn" />
        <IconButton icon="phone-hangup" label="Hang up" variant="danger" size="sm"
          className={callAction + ' bg-danger-soft'} onClick={manager.hangup} data-debug-id="voice-call-hangup-btn" />
      </div>
    </div>}
    {active?.caption && here && <p role="status" className="mt-1 break-words text-muted" data-debug-id="voice-call-caption">{active.caption}</p>}
    {here && active.transcript && <SpeechCaption caption={active.transcript} />}
    {issue && <p role="alert" className="mt-1 text-danger">{issue}{' '}
      {here && error?.retrySpeech && <IconButton icon="refresh" label="Retry message" size="sm"
        className={callAction + ' align-middle'} onClick={manager.retrySpeech}
        disabled={active.state === 'paused' || active.state === 'waking'}
        data-debug-id="voice-call-retry-message" />}{' '}
      <IconButton icon="close" label="Dismiss" size="sm" className={callAction + ' align-middle'}
        onClick={manager.dismiss} data-debug-id="voice-call-dismiss-error" /></p>}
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
  return <div data-debug-id="voice-status-indicator" className="flex min-w-0 items-center rounded-md gap-1 bg-accent/10 text-[11px] text-primary">
    <a href={active.target.href} className={button + ' inline-flex min-h-10 min-w-0 items-center gap-1 sm:min-h-0 sm:gap-1.5'} data-debug-id="voice-status-return-link"
      title={'Return to ' + active.target.name + ' · ' + states[active.state]}>
      <Icon name="phone" size={13} className="shrink-0 text-accent" />
      <span className={(compact ? 'max-w-[7ch]' : 'max-w-[15ch]') + ' truncate font-semibold'}>{active.target.name}</span>
      <time className="tabular-nums">{formatDuration(now - active.since)}</time>
      <span className="truncate text-muted">{states[active.state]}</span>
    </a>
    <IconButton icon="mic" pressedIcon="mic-off" label="Mute microphone" pressed={active.muted}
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
      className="m-auto w-[min(92vw,460px)] rounded-xl border border-subtle bg-surface-raised p-4 text-primary shadow-xl backdrop:bg-black/50">
    <h2 id="voice-conflict-title" className="text-base font-semibold">A call is already active</h2>
    <p className="my-3 text-sm text-muted">Moving the call here stops its microphone and playback on the other device.</p>
    <div className="flex flex-wrap justify-end gap-1">
      <IconButton autoFocus icon="close" label="Cancel" size="sm" className={callAction}
        onClick={manager.dismiss} data-debug-id="voice-conflict-cancel-btn" />
      {!sameAgent && <IconButton icon="refresh" label="End it and start new" size="sm" className={callAction}
        disabled={!profile.currentData || profile.isFetching}
        onClick={() => decide('replace')} data-debug-id="voice-conflict-replace-btn" />}
      <IconButton icon="device" label="Move call here" variant="primary" size="sm" className={callAction}
        disabled={!profile.currentData || profile.isFetching}
        onClick={() => decide('move')} data-debug-id="voice-conflict-move-btn" />
    </div>
  </dialog>;
}
