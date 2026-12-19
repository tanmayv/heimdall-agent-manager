import { useEffect, useId, useRef, useState } from 'react';
import { Text, Toggle } from '@ui';
import type { VoiceProfile, VoiceSpeakerLock } from '../../../api/voice';
import { openCapture, type Capture } from '../../../services/voice/browserAudio';
import { embedSpeaker, enrollSpeaker, speakerCosine } from '../../../services/voice/speakerEmbedding';
import {
  SPEAKER_ENROLL_MIN_SECONDS, SPEAKER_MIN_SECONDS, SPEAKER_THRESHOLD, SPEAKER_WINDOW_SECONDS,
} from '../../../services/voice/speakerModelConfig';
import { VAD_SAMPLE_RATE } from '../../../services/voice/vadSettings';
import { VoiceButton, VoiceDisclosure, VoiceField, VoiceIssue } from './VoiceFields';

const RECORD_SECONDS = 30;
const TEST_LINE = 'Heimdall, check my voice. Four, seven, and twelve.';
const ENROLL_SCRIPT = 'Today I am checking my microphone and getting ready to start a conversation. '
  + 'I can hear the rain outside, and there is a warm cup of tea beside my notebook. '
  + 'I will read these numbers at my normal pace: 4, 7, 12, 25, 38, 64, 100, and 2026. '
  + 'Now I will finish by saying what I plan to do next.';
const bar = 'block h-2 w-full appearance-none overflow-hidden rounded-full bg-strong';

type Mode = 'enroll' | 'test';
type Stage = 'opening' | 'recording' | 'processing';
type Session = {
  mode: Mode;
  abort: AbortController;
  context?: AudioContext;
  capture?: Capture;
  deadline?: ReturnType<typeof setTimeout>;
  samples?: Float32Array;
  length: number;
  nextUpdate: number;
};

function closeMicrophone(session: Session) {
  clearTimeout(session.deadline);
  session.capture?.close();
  session.capture = undefined;
  session.abort.abort();
  if (session.context) void session.context.close().catch(() => {});
  session.context = undefined;
}

export function SpeakerLockSettings({ value, vad, onChange, onActivity }: {
  value?: VoiceSpeakerLock;
  vad: VoiceProfile['vad'];
  onChange: (value: VoiceSpeakerLock) => void;
  onActivity: (busy: boolean) => void;
}) {
  const heading = useId();
  const progressLabel = useId();
  const micLabel = useId();
  const lock = value ?? { enabled: false, threshold: SPEAKER_THRESHOLD };
  const embedding = lock.embedding;
  const enrolled = Boolean(embedding?.length);
  const sessionRef = useRef<Session | undefined>(undefined);
  const [step, setStep] = useState<Mode>();
  const [stage, setStage] = useState<Stage>();
  const [progress, setProgress] = useState({ seconds: 0, level: 0 });
  const [score, setScore] = useState<number>();
  const [issue, setIssue] = useState('');
  const limit = step === 'test' ? SPEAKER_WINDOW_SECONDS : RECORD_SECONDS;

  useEffect(() => () => {
    const session = sessionRef.current;
    sessionRef.current = undefined;
    if (session) {
      session.samples = undefined;
      closeMicrophone(session);
    }
  }, []);

  function endSession(session: Session, error = '') {
    if (sessionRef.current !== session) return;
    sessionRef.current = undefined;
    session.samples = undefined;
    closeMicrophone(session);
    setStage(undefined);
    setIssue(error);
    onActivity(false);
  }

  async function finish(session: Session) {
    if (sessionRef.current !== session || !session.samples) return;
    const samples = session.samples.subarray(0, session.length);
    session.samples = undefined;
    closeMicrophone(session);
    const seconds = samples.length / VAD_SAMPLE_RATE;
    setProgress({ seconds, level: 0 });
    if (seconds < (session.mode === 'enroll' ? SPEAKER_ENROLL_MIN_SECONDS : SPEAKER_MIN_SECONDS)) {
      endSession(session, session.mode === 'enroll'
        ? 'Record at least 25 seconds to enroll. Try recording again.'
        : 'The test recording was too short. Read the line again.');
      return;
    }
    setStage('processing');
    try {
      if (session.mode === 'enroll') {
        const enrollment = await enrollSpeaker(samples, VAD_SAMPLE_RATE);
        if (sessionRef.current !== session) return;
        onChange({ enabled: lock.enabled, threshold: lock.threshold, ...enrollment, enrolled_at: new Date().toISOString() });
        setStep(undefined);
      } else if (embedding?.length) {
        const result = await embedSpeaker(samples, VAD_SAMPLE_RATE);
        if (sessionRef.current !== session) return;
        setScore(speakerCosine(embedding, result.embedding));
      }
      endSession(session);
    } catch (error) {
      endSession(session, error instanceof Error ? error.message : 'Could not process your recording. Try again.');
    }
  }

  async function record(mode: Mode) {
    if (sessionRef.current) return;
    const seconds = mode === 'enroll' ? RECORD_SECONDS : SPEAKER_WINDOW_SECONDS;
    const session: Session = {
      mode, abort: new AbortController(), samples: new Float32Array(seconds * VAD_SAMPLE_RATE), length: 0, nextUpdate: 0,
    };
    sessionRef.current = session;
    onActivity(true);
    setIssue('');
    setScore(undefined);
    setProgress({ seconds: 0, level: 0 });
    setStage('opening');
    session.deadline = setTimeout(() => endSession(session, 'Microphone capture timed out. Try again.'), (seconds + 20) * 1000);
    try {
      // Resume from the Record gesture, before permission or model setup awaits.
      const context = session.context = new AudioContext();
      void context.resume().catch(() => {
        if (!session.abort.signal.aborted) endSession(session, 'Could not start microphone audio. Try again.');
      });
      const capture = await openCapture({
        frame(frame) {
          const samples = session.samples;
          if (sessionRef.current !== session || !samples || !frame.length) return;
          const count = Math.min(frame.length, samples.length - session.length);
          samples.set(frame.subarray(0, count), session.length);
          session.length += count;
          if (session.length === samples.length) {
            void finish(session);
          } else if (session.length >= session.nextUpdate) {
            session.nextUpdate = session.length + VAD_SAMPLE_RATE / 10;
            let squares = 0;
            for (const sample of frame) squares += sample * sample;
            setProgress({ seconds: session.length / VAD_SAMPLE_RATE, level: Math.min(1, Math.sqrt(squares / frame.length) * 4) });
          }
        },
        start() {},
        end() {},
        lost: () => endSession(session, 'The microphone disconnected. Try recording again.'),
      }, vad, session.abort.signal, context);
      if (sessionRef.current !== session || session.abort.signal.aborted) capture.close();
      else {
        session.capture = capture;
        setStage('recording');
      }
    } catch {
      if (!session.abort.signal.aborted) endSession(session, 'Could not open the microphone. Check your microphone permissions and try again.');
    }
  }

  function select(next?: Mode) {
    setStep(next);
    setIssue('');
    setScore(undefined);
    setProgress({ seconds: 0, level: 0 });
  }

  // The call strip's Re-enroll link (#/settings/voice?section=speaker-lock) lands here.
  const sectionRef = useRef<HTMLElement>(null);
  useEffect(() => {
    if (/[?&]section=speaker-lock(?:&|$)/.test(window.location.hash)) {
      sectionRef.current?.scrollIntoView({ block: 'start' });
    }
  }, []);

  const date = lock.enrolled_at ? new Date(lock.enrolled_at) : undefined;
  return <section ref={sectionRef} aria-labelledby={heading} className="min-w-0 scroll-mt-4 space-y-3 border-t border-subtle pt-3" data-debug-id="speaker-lock">
    <div className="flex items-start justify-between gap-3">
      <div className="min-w-0 space-y-1">
        <Text as="h4" role="title" id={heading}>Speaker lock</Text>
        <Text role="body-sm" tone="muted">When on, voice calls accept only speech that matches your enrollment.</Text>
      </div>
      <Toggle mobileTouchTarget checked={enrolled && lock.enabled} disabled={!enrolled || Boolean(stage)}
        aria-labelledby={heading} onChange={enabled => onChange({ ...lock, enabled })} data-debug-id="speaker-lock-toggle" />
    </div>
    <p role="status" className="break-words text-body-sm text-primary" data-debug-id="speaker-lock-status">
      {enrolled ? <>Enrolled{date && Number.isFinite(date.getTime()) &&
        <> on <time dateTime={lock.enrolled_at}>{date.toLocaleDateString()}</time></>}
        {lock.seconds !== undefined && ' (' + Number(lock.seconds.toFixed(1)) + ' s)'}.</> : 'Not enrolled.'}
    </p>
    <Text role="body-sm" tone="muted">Audio stays in this browser. Save profile to apply changes to your speaker lock.</Text>
    {!step && <div className="flex flex-wrap gap-2">
      <VoiceButton size="sm" onClick={() => select('enroll')} data-debug-id="speaker-lock-enroll">{enrolled ? 'Re-record' : 'Enroll'}</VoiceButton>
      {enrolled && <>
        <VoiceButton size="sm" onClick={() => select('test')} data-debug-id="speaker-lock-test">Test my voice</VoiceButton>
        <VoiceButton size="sm" variant="ghost" onClick={() => {
          onChange({ enabled: false, threshold: lock.threshold });
          select();
        }} data-debug-id="speaker-lock-delete">Delete enrollment</VoiceButton>
      </>}
    </div>}
    {step && <div className="min-w-0 space-y-3 rounded-[var(--radius-lg)] border border-subtle p-3" data-debug-id="speaker-lock-recorder">
      <Text as="h5" role="label">{step === 'enroll' ? 'Enrollment script' : 'Test phrase'}</Text>
      <Text role="body-sm" tone="muted">{step === 'enroll'
        ? 'Read aloud at your normal pace. Keep speaking until 30 seconds have elapsed.'
        : 'Read this line aloud to check whether your voice meets the current threshold.'}</Text>
      <Text role="body">{step === 'enroll' ? ENROLL_SCRIPT : TEST_LINE}</Text>
      <div className="space-y-1">
        <Text as="span" id={progressLabel} role="label">Recording progress</Text>
        <progress className={bar + ' [&::-webkit-progress-bar]:bg-strong [&::-webkit-progress-value]:bg-accent [&::-moz-progress-bar]:bg-accent'}
          aria-labelledby={progressLabel} max={limit} value={progress.seconds} />
        <Text role="caption" tone="muted">{Math.floor(progress.seconds)} / {limit} s</Text>
      </div>
      <div className="space-y-1">
        <Text as="span" id={micLabel} role="label">Mic level</Text>
        <meter className={bar + ' [&::-webkit-meter-bar]:border-0 [&::-webkit-meter-bar]:bg-strong [&::-webkit-meter-optimum-value]:bg-accent [&::-moz-meter-bar]:bg-accent'}
          aria-labelledby={micLabel} min={0} max={1} value={progress.level} />
      </div>
      {stage === 'opening' && <p role="status" className="text-body-sm text-muted">Opening microphone…</p>}
      {stage === 'processing' && <p role="status" className="text-body-sm text-muted">Analyzing recording…</p>}
      {score !== undefined && <p role="status" className="text-body-sm text-primary" data-debug-id="speaker-lock-score">
        {score >= lock.threshold ? 'Match' : 'No match'}.
        {' Score ' + score.toFixed(3) + ' against a threshold of ' + lock.threshold.toFixed(3) + '.'}
      </p>}
      {issue && <VoiceIssue>{issue}</VoiceIssue>}
      <div className="flex flex-wrap gap-2">
        {!stage && <VoiceButton size="sm" onClick={() => { void record(step); }} data-debug-id="speaker-lock-record">
          {progress.seconds > 0 ? 'Record again' : 'Record'}
        </VoiceButton>}
        {stage === 'recording' && <VoiceButton size="sm" onClick={() => {
          if (sessionRef.current) void finish(sessionRef.current);
        }} data-debug-id="speaker-lock-stop">Stop</VoiceButton>}
        <VoiceButton size="sm" variant="ghost" onClick={() => {
          if (sessionRef.current) endSession(sessionRef.current);
          select();
        }}>{stage ? 'Cancel' : 'Close'}</VoiceButton>
      </div>
    </div>}
    <details className="group/voice space-y-2">
      <VoiceDisclosure data-debug-id="speaker-lock-advanced">Advanced speaker lock settings</VoiceDisclosure>
      <VoiceField label="Match threshold">
        <input type="range" className="block w-full accent-accent" min={0.01} max={1} step={0.01}
          value={lock.threshold} disabled={Boolean(stage)} onChange={e => onChange({ ...lock, threshold: e.target.valueAsNumber })}
          data-debug-id="speaker-lock-threshold" />
      </VoiceField>
      <Text role="body-sm" tone="muted">{lock.threshold.toFixed(2)}. A higher threshold requires a closer match.</Text>
    </details>
  </section>;
}
