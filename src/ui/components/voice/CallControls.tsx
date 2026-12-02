import { useEffect, useRef, useState } from 'react';
import { Button, Icon, StatusPill, Text } from '@ui';
import { useCallManager, useCallSnapshot } from './CallProvider';
import { useVoiceCallProfile } from '../../api/endpoints/voiceCall';
import type { CallTarget } from '../../services/voice/CallManager';

const states = { waking: 'Waking', listening: 'Listening', thinking: 'Thinking', speaking: 'Speaking', paused: 'Paused' };
const focus = 'focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-focus';
const action = 'window-no-drag min-h-11 shrink-0 whitespace-nowrap md:min-h-7 ' + focus;


export function CallButton({ target, disabledReason }: { target: CallTarget; disabledReason?: string }) {
  const manager = useCallManager();
  const { active } = useCallSnapshot();
  const profile = useVoiceCallProfile(undefined, { skip: !manager || Boolean(disabledReason), refetchOnMountOrArgChange: true });
  if (!manager) return null;
  const reason = disabledReason || (active ? 'Hang up the current call first.' : '') ||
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
    const context = canvas.current?.getContext('2d');
    if (!context || !canvas.current) return;
    const { width, height } = canvas.current;
    const samples = new Uint8Array(analyser?.fftSize ?? 256);
    const color = getComputedStyle(canvas.current).color;
    let frame = 0;
    const draw = () => {
      context.clearRect(0, 0, width, height);
      context.strokeStyle = color;
      context.lineWidth = 2;
      context.beginPath();
      const middle = height / 2;
      if (running && analyser) {
        analyser.getByteTimeDomainData(samples);
        for (let i = 0; i < samples.length; i++) {
          const x = i / (samples.length - 1) * width;
          const y = middle + (samples[i] / 128 - 1) * middle * 0.9;
          if (i === 0) context.moveTo(x, y); else context.lineTo(x, y);
        }
        frame = requestAnimationFrame(draw);
      } else { context.moveTo(0, middle); context.lineTo(width, middle); }
      context.stroke();
    };
    draw();
    return () => cancelAnimationFrame(frame);
  }, [analyser, running]);
  return <canvas ref={canvas} width={168} height={30} className="h-5 min-w-0 flex-1 text-muted md:max-w-40"
    aria-hidden="true" data-debug-id="voice-playback-waveform" />;
}

export function CallStrip({ conversationId }: { conversationId: string }) {
  const manager = useCallManager();
  const { active, error } = useCallSnapshot();
  const here = active?.target.conversationId === conversationId;
  const issue = error?.target.conversationId === conversationId ? error.text : '';
  if (!manager || (!here && !issue)) return null;
  return <section aria-label="Voice call" data-debug-id="conversation-call-strip"
    className="mb-2 min-w-0 rounded-[var(--radius-lg)] border border-subtle bg-surface-raised px-3 py-2">
    {here && <div className="flex flex-wrap items-center justify-between gap-x-3 gap-y-2">
      <div className="flex min-w-0 flex-1 basis-28 items-center gap-2">
        <StatusPill tone={active.state === 'paused' ? 'neutral' : 'info'} className="shrink-0">
          <Icon name="phone" size="sm" />
          <span data-debug-id="voice-call-phase">{states[active.state]}</span>
        </StatusPill>
        {active.state !== 'paused' && <Waveform analyser={active.analyser} running={active.state === 'speaking'} />}
      </div>
      <div className="ml-auto flex flex-wrap items-center justify-end gap-1">
        {active.state === 'paused' && <Button variant="secondary" size="sm" className={action}
          onClick={manager.resumeAudio} data-debug-id="voice-call-resume-btn">Resume</Button>}
        <Button variant="ghost" size="sm" className={action} aria-pressed={active.muted}
          onClick={manager.toggleMute} data-debug-id="voice-call-mute-btn">{active.muted ? 'Unmute' : 'Mute'}</Button>
        <Button variant="danger" size="sm" className={action}
          onClick={manager.hangup} data-debug-id="voice-call-hangup-btn">Hang up</Button>
      </div>
    </div>}
    {active?.caption && here && <p role="status" className="mt-2 break-words text-body-sm text-muted" data-debug-id="voice-call-caption">{active.caption}</p>}
    {issue && <div className="flex flex-wrap items-center justify-between gap-2 rounded-[var(--radius-lg)] bg-danger-soft px-3 py-2">
      <p role="alert" className="min-w-0 flex-1 break-words text-body-sm text-danger">{issue}</p>
      <Button variant="ghost" size="sm" className={action}
        onClick={manager.dismiss} data-debug-id="voice-call-dismiss-error">Dismiss</Button>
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
    <Button size="sm" variant="ghost" className={action} aria-pressed={active.muted} onClick={manager.toggleMute}
      data-debug-id="voice-status-mute-btn">{active.muted ? 'Unmute' : 'Mute'}</Button>
    <Button size="sm" variant="danger" className={action} onClick={manager.hangup} data-debug-id="voice-status-hangup-btn">Hang up</Button>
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
      Moving the call here stops its microphone and playback on the other device.
    </Text>
    <div className="mt-6 flex flex-wrap justify-end gap-2">
      <Button autoFocus variant="ghost" className={action} onClick={manager.dismiss} data-debug-id="voice-conflict-cancel-btn">Cancel</Button>
      {!sameAgent && <Button variant="secondary" className={action} disabled={!profile.currentData || profile.isFetching}
        onClick={() => decide('replace')} data-debug-id="voice-conflict-replace-btn">End it and start new</Button>}
      <Button variant="primary" className={action} disabled={!profile.currentData || profile.isFetching}
        onClick={() => decide('move')} data-debug-id="voice-conflict-move-btn">Move call here</Button>
    </div>
  </dialog>;
}
