import { useEffect, useRef, useState } from 'react';
import { Icon, IconButton } from '@ui';
import { formatAudioTime } from '../../utils/audioArtifact';
import { AudioWaveform } from './AudioWaveform';
import { AudioPlayer } from './AudioPlayer';
import type { PendingAttachment } from './useComposerAttachments';
import { useVoiceRecorder, type VoiceRecorder, type VoiceRecorderEnv } from './useVoiceRecorder';

/**
 * REQ-VOICE-4: the recorder strip above the composer card. Recording shows a timer with
 * Cancel and Stop; a stopped recording previews in the inline player with Discard and Send.
 * Errors (permission denied, no microphone) show inline until dismissed or retried.
 */
export function VoiceRecorderPanel({ recorder, debugPrefix: p, sendDisabled = false, onSend, inlineRecording = false }: {
  recorder: VoiceRecorder;
  isMobile: boolean;
  debugPrefix: string;
  sendDisabled?: boolean;
  onSend: () => void;
  /** The composer shows recording itself (VoiceRecordingControls): no strip while requesting or recording. */
  inlineRecording?: boolean;
}) {
  const { phase, error } = recorder;
  if (phase === 'idle' && !error) return null;
  if (inlineRecording && (phase === 'requesting' || phase === 'recording')) return null;
  return (
    <div data-debug-id={`${p}-voice-recorder`} data-phase={phase}
      className="mb-2 rounded-2xl border border-subtle bg-surface-raised p-2 text-sm text-primary">
      {phase === 'idle' && error ? (
        <div className="flex min-w-0 items-center gap-2">
          <Icon name="alert" size="md" className="shrink-0 text-danger" />
          <span role="alert" data-debug-id={`${p}-voice-error`} className="min-w-0 flex-1 text-danger">{error}</span>
          <IconButton className="shrink-0" icon="close" label="Dismiss recording error" data-debug-id={`${p}-voice-error-dismiss`} onClick={recorder.dismissError} />
        </div>
      ) : phase === 'requesting' ? (
        <div className="flex min-w-0 items-center gap-2">
          <Icon name="mic" size="md" className="shrink-0 text-muted" />
          <span data-debug-id={`${p}-voice-requesting`} role="status" className="min-w-0 flex-1 text-muted">Waiting for microphone access…</span>
          <IconButton className="shrink-0" icon="close" label="Cancel microphone access" data-debug-id={`${p}-voice-cancel`} onClick={recorder.cancel} />
        </div>
      ) : phase === 'recording' ? (

        <div className="flex min-w-0 flex-col gap-2">
          <div className="flex min-w-0 items-center gap-3 rounded-full bg-neutral-soft px-3">
            <span aria-hidden="true" className="h-2 w-2 shrink-0 rounded-full bg-danger" />
            <span data-debug-id={`${p}-voice-timer`} aria-label="Recording elapsed time" className="shrink-0 font-mono tabular-nums">{formatAudioTime(recorder.elapsedMs / 1000)}</span>
            <span className="sr-only" role="status">Recording</span>
            <div data-debug-id={`${p}-voice-waveform`} className="min-w-0 flex-1">
              {recorder.amplitudes.length ? <AudioWaveform live peaks={recorder.amplitudes} /> : <span className="flex h-11 items-center text-caption text-muted">Microphone level unavailable</span>}
            </div>
          </div>
          <div className="flex flex-wrap items-center justify-between gap-2">
            <IconButton className="shrink-0" icon="trash" label="Cancel recording" data-debug-id={`${p}-voice-cancel`} onClick={recorder.cancel} />
            <IconButton className="shrink-0" icon="stop" label="Stop recording" data-debug-id={`${p}-voice-stop`} onClick={recorder.stop} />
          </div>
        </div>
      ) : recorder.recording ? (
        <div className="flex min-w-0 flex-col gap-2">
          <AudioPlayer src={recorder.recording.url} durationHintMs={recorder.recording.durationMs}
            debugId={`${p}-voice-preview`} label="Recording" />
          <div className="flex min-w-0 flex-wrap items-center justify-end gap-2">
            {recorder.limitReached ? <span data-debug-id={`${p}-voice-limit`} className="mr-auto min-w-0 text-caption text-muted">Stopped at the length limit.</span> : null}
            <IconButton className="shrink-0" icon="trash" label="Discard recording" data-debug-id={`${p}-voice-discard`} onClick={recorder.discard} />
            <IconButton className="shrink-0" icon="arrow-up" label="Send recording" variant="primary" data-debug-id={`${p}-voice-send`} disabled={sendDisabled} onClick={onSend} />
          </div>
        </div>
      ) : null}
    </div>
  );
}

const METER_SLOTS = 16;

/**
 * Recording inside the composer: a small live level meter (recent levels as bars, the rest
 * as dots), Cancel and Done. Done stops and attaches the recording to the message.
 */
export function VoiceRecordingControls({ recorder, debugPrefix: p, onDone, isMobile = false }: {
  recorder: VoiceRecorder;
  debugPrefix: string;
  onDone: () => void;
  isMobile?: boolean;
}) {
  const requesting = recorder.phase === 'requesting';
  const levels = recorder.amplitudes.slice(-METER_SLOTS);
  const elapsed = formatAudioTime(recorder.elapsedMs / 1000);
  const btn = `grid ${isMobile ? 'h-10 w-10' : 'h-8 w-8'} shrink-0 place-items-center rounded-[var(--radius-md)] bg-neutral-soft text-primary hover:bg-surface-raised disabled:opacity-40`;
  return (
    <div data-debug-id={`${p}-voice-inline`} data-phase={recorder.phase} className="flex items-center gap-2">
      <span className="sr-only" role="status">{requesting ? 'Waiting for microphone access' : `Recording ${elapsed}`}</span>
      <div data-debug-id={`${p}-voice-meter`} aria-hidden="true" title={requesting ? undefined : elapsed}
        className="mr-1 flex h-5 items-center gap-[3px]">
        {Array.from({ length: METER_SLOTS }, (_, i) => {
          const level = levels[i];
          return level === undefined
            ? <span key={i} className="h-[2px] w-[2px] rounded-full bg-faint" />
            : <span key={i} className="w-[2px] rounded-full bg-muted" style={{ height: `${Math.max(4, Math.min(1, level) * 18)}px` }} />;
        })}
      </div>
      <button type="button" data-debug-id={`${p}-voice-cancel`} aria-label={requesting ? 'Cancel microphone access' : 'Cancel recording'} onClick={recorder.cancel} className={btn}>
        <Icon name="close" size={16} />
      </button>
      <button type="button" data-debug-id={`${p}-voice-done`} aria-label="Finish recording" disabled={requesting} onClick={onDone} className={btn}>
        <Icon name="check" size={16} />
      </button>
    </div>
  );
}

/**
 * Glue between the recorder and a composer's attachment flow: Send uploads the recording as
 * an `audio` artifact through the composer's own `uploadAttachment` and, once that upload
 * (and any other in flight) finishes, submits the message via `onReadyToSend`. If the upload
 * fails the recording stays in the attachment tray with Retry, and nothing is sent.
 */
export function useVoiceMessage({ attachments, uploadAttachment, onReadyToSend, env }: {
  attachments: PendingAttachment[];
  uploadAttachment: (file: File, localId?: string) => Promise<void> | void;
  onReadyToSend: () => void;
  env?: VoiceRecorderEnv;
}) {
  const recorder = useVoiceRecorder({ env });
  const [pendingId, setPendingId] = useState('');
  const sendRef = useRef(onReadyToSend);
  sendRef.current = onReadyToSend;

  useEffect(() => {
    if (!pendingId) return;
    const voice = attachments.find((a) => a.localId === pendingId);
    if (!voice || voice.status === 'error') { setPendingId(''); return; }
    if (voice.status !== 'uploaded' || attachments.some((a) => a.status === 'uploading')) return;
    setPendingId('');
    sendRef.current();
  }, [attachments, pendingId]);

  function send() {
    const file = recorder.take();
    if (!file) return;
    const localId = `voice_${Date.now()}_${Math.random().toString(36).slice(2, 8)}`;
    setPendingId(localId);
    void uploadAttachment(file, localId);
  }

  // Done (inline recording): stop, then attach the recording to the message without sending.
  const [finishing, setFinishing] = useState(false);
  useEffect(() => {
    if (!finishing || recorder.phase !== 'preview') return;
    setFinishing(false);
    const file = recorder.take();
    if (file) void uploadAttachment(file, `voice_${Date.now()}_${Math.random().toString(36).slice(2, 8)}`);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [finishing, recorder.phase]);
  useEffect(() => {
    if (finishing && recorder.phase === 'idle') setFinishing(false);
  }, [finishing, recorder.phase]);

  function finish() {
    if (recorder.phase !== 'recording') return;
    setFinishing(true);
    recorder.stop();
  }

  return {
    recorder,
    send,
    finish,
    /** Done was pressed: the stopped recording is about to attach (no preview strip meanwhile). */
    finishing,
    /** Recording, previewing or uploading-to-send: keeps a morphing composer open. */
    active: recorder.phase !== 'idle' || Boolean(pendingId),
  };
}
