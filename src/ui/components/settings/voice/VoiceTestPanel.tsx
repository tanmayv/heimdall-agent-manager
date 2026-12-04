import { useEffect, useRef, useState } from 'react';
import { Panel, Text, Textarea } from '@ui';
import { apiErrorText } from '../../../api/cookieFetch';
import { elevenLabsErrorText } from '../../../services/voice/providerError';
import { voiceApi, type VoiceProfile, type VoiceProvider, type VoiceTestResult } from '../../../api/voice';
import { VoiceButton, VoiceField, VoiceIssue, VoiceSelect, voiceGrid } from './VoiceFields';
import { bytesToBase64, getVoiceSample, linear16VoiceTest, recordVoiceTest, testAudioBlob } from './voiceTestAudio';

function choice(id: string, preferred: string, providers: VoiceProvider[]) {
  return [id, preferred].find(candidate => providers.some(provider => provider.id === candidate)) ?? providers[0]?.id ?? '';
}

function checkResult(result: VoiceTestResult) {
  if (!result.ok) {
    const messages: Record<string, string> = {
      voice_credentials_missing: 'A secret header value is missing.',
      voice_credentials_unavailable: 'The execution bridge could not unlock the provider credentials.',
      voice_provider_http_error: 'The provider returned an HTTP error.',
      voice_unsupported_protocol: 'This protocol does not support that test yet.',
      voice_invalid_model_listing: 'The provider did not return a model list.',
    };
    throw new Error(elevenLabsErrorText(result.error) ?? (messages[result.error] || result.error || 'The provider test failed.'));
  }
  return result;
}

export function VoiceTestPanel({ providers, profile, onProbe }: {
  providers: VoiceProvider[]; profile: VoiceProfile; onProbe: () => void;
}) {
  const [connection, setConnection] = useState('');
  const [sttProvider, setSttProvider] = useState('');
  const [ttsProvider, setTtsProvider] = useState('');
  const [text, setText] = useState('Hello, this is a Heimdall voice test.');
  const [clip, setClip] = useState<Uint8Array | null>(null);
  const [clipLabel, setClipLabel] = useState('');
  const [capturing, setCapturing] = useState<'permission' | 'recording'>();
  const [busy, setBusy] = useState('');
  const [issue, setIssue] = useState('');
  const [status, setStatus] = useState('');
  const [transcript, setTranscript] = useState<{ text: string; language: string }>();
  const [blob, setBlob] = useState<Blob>();
  const [audioUrl, setAudioUrl] = useState('');
  const abortRef = useRef<AbortController | null>(null);
  const stopRef = useRef<(() => void) | null>(null);
  const mounted = useRef(false);

  useEffect(() => {
    mounted.current = true;
    return () => { mounted.current = false; abortRef.current?.abort(); };
  }, []);
  useEffect(() => {
    if (!blob) { setAudioUrl(''); return; }
    const url = URL.createObjectURL(blob);
    setAudioUrl(url);
    return () => URL.revokeObjectURL(url);
  }, [blob]);

  const stt = providers.filter(provider => provider.config.kind === 'stt');
  const tts = providers.filter(provider => provider.config.kind === 'tts');
  const connectionId = choice(connection, profile.stt_provider_id, providers);
  const sttId = choice(sttProvider, profile.stt_provider_id, stt);
  const ttsId = choice(ttsProvider, profile.tts_provider_id, tts);
  const blocked = Boolean(busy || capturing);

  async function record() {
    const abort = new AbortController();
    abortRef.current = abort;
    setIssue('');
    setStatus('');
    setCapturing('permission');
    try {
      const audio = await recordVoiceTest(abort.signal, stop => { stopRef.current = stop; setCapturing('recording'); });
      if (!abort.signal.aborted) { setClip(audio); setClipLabel('Recorded clip'); }
    } catch (error) {
      if (!abort.signal.aborted) setIssue(apiErrorText(error, 'Microphone recording failed.'));
    } finally {
      if (abortRef.current === abort) {
        abortRef.current = null;
        stopRef.current = null;
        setCapturing(undefined);
      }
    }
  }

  function stopRecording() {
    if (stopRef.current) stopRef.current();
    else {
      abortRef.current?.abort();
      abortRef.current = null;
      setCapturing(undefined);
    }
  }

  async function run(op: 'health' | 'stt' | 'tts' | 'roundtrip') {
    const abort = new AbortController();
    abortRef.current = abort;
    setBusy(op);
    setIssue('');
    setStatus('');
    setTranscript(undefined);
    setBlob(undefined);
    let probed = false;
    try {
      if (op === 'health') {
        probed = true;
        const health = checkResult(await voiceApi.test(connectionId, { op }));
        if (!abort.signal.aborted) {
          const ms = health.metrics?.elapsed_ms;
          setStatus(ms == null ? 'Connection passed.' : 'Connection passed in ' + Math.round(ms) + ' ms.');
        }
        return;
      }
      let synthesisText = text.trim();
      if (op !== 'tts') {
        let source = clip ?? await getVoiceSample(abort.signal);
        const protocol = stt.find(provider => provider.id === sttId)?.config.protocol;
        if (protocol === 'deepgram-live' || protocol === 'elevenlabs-realtime-stt') {
          source = await linear16VoiceTest(source);
        }
        abort.signal.throwIfAborted();
        probed = true;
        const result = checkResult(await voiceApi.test(sttId, { op: 'stt', audio_b64: bytesToBase64(source) }));
        abort.signal.throwIfAborted();
        setTranscript({ text: result.text, language: result.language });
        if (op === 'stt') { setStatus('Transcription passed.'); return; }
        synthesisText = Array.from(result.text.trim()).slice(0, 300).join('');
        if (!synthesisText) throw new Error('No speech was detected to send to the TTS provider.');
      }
      probed = true;
      const result = checkResult(await voiceApi.test(ttsId, { op: 'tts', text: synthesisText }));
      if (abort.signal.aborted) return;
      setBlob(testAudioBlob(result.audio_b64, result.audio_format, result.sample_rate));
      setStatus(op === 'roundtrip' ? 'Round trip passed. Play the spoken transcript below.' : 'Synthesis passed. Play the result below.');
    } catch (error) {
      if (!abort.signal.aborted) setIssue(apiErrorText(error));
    } finally {
      if (mounted.current && !abort.signal.aborted) {
        setBusy('');
        if (probed) onProbe();
      }
      if (abortRef.current === abort) abortRef.current = null;
    }
  }

  const picker = (label: string, id: string, onChange: (id: string) => void, choices: VoiceProvider[], debugId: string) =>
    <VoiceField label={label}><VoiceSelect value={id} onChange={e => onChange(e.target.value)} data-debug-id={debugId}>
      {!choices.length && <option value="">No providers configured</option>}
      {choices.map(provider => <option key={provider.id} value={provider.id}>{provider.config.name}</option>)}
    </VoiceSelect></VoiceField>;

  return <Panel className="min-w-0 space-y-3" data-debug-id="voice-test-panel">
    <div>
      <Text as="h3" role="heading">Test providers</Text>
      <Text role="body-sm" tone="muted">Tests use saved settings. A round trip transcribes your clip and speaks the transcript.</Text>
    </div>
    <fieldset disabled={blocked} className="min-w-0 space-y-3">
      {picker('Connection provider', connectionId, setConnection, providers, 'voice-test-connection-provider')}
      <VoiceButton size="sm" disabled={!connectionId} loading={busy === 'health'} data-debug-id="voice-test-health" onClick={() => void run('health')}>Check connection</VoiceButton>
      <div className={voiceGrid}>
        {picker('STT provider', sttId, setSttProvider, stt, 'voice-test-stt-provider')}
        {picker('TTS provider', ttsId, setTtsProvider, tts, 'voice-test-tts-provider')}
      </div>
      <VoiceField label="Text to speak"><Textarea width="full" rows={2} value={text}
        onChange={value => setText(Array.from(value).slice(0, 300).join(''))} data-debug-id="voice-test-text" /></VoiceField>
    </fieldset>
    <div className="space-y-2 rounded-[var(--radius-lg)] border border-subtle p-3">
      <Text role="body-sm" tone="muted">{capturing === 'recording' ? 'Recording up to 10 seconds…' :
        capturing === 'permission' ? 'Waiting for microphone permission…' : 'Test clip: ' + (clipLabel || 'Built-in speech sample')}</Text>
      <div className="flex flex-wrap gap-2">
        <VoiceButton size="sm" disabled={!sttId || Boolean(busy)} data-debug-id="voice-test-record"
          onClick={() => capturing ? stopRecording() : void record()}>{capturing === 'permission' ? 'Cancel recording' : capturing ? 'Stop recording' : 'Record (up to 10 s)'}</VoiceButton>
        <VoiceButton size="sm" disabled={blocked || !clip} data-debug-id="voice-test-sample" onClick={() => { setClip(null); setClipLabel(''); }}>Use built-in sample</VoiceButton>
      </div>
    </div>
    <div className="flex flex-wrap gap-2">
      <VoiceButton size="sm" disabled={blocked || !sttId} loading={busy === 'stt'} data-debug-id="voice-test-stt" onClick={() => void run('stt')}>Test STT</VoiceButton>
      <VoiceButton size="sm" disabled={blocked || !ttsId || !text.trim()} loading={busy === 'tts'} data-debug-id="voice-test-tts" onClick={() => void run('tts')}>Test TTS</VoiceButton>
      <VoiceButton size="sm" disabled={blocked || !sttId || !ttsId} loading={busy === 'roundtrip'} data-debug-id="voice-test-roundtrip" onClick={() => void run('roundtrip')}>Round trip</VoiceButton>
    </div>
    {issue && <VoiceIssue>{issue}</VoiceIssue>}
    {status && <p role="status" className="break-words text-body-sm text-primary">{status}</p>}
    {transcript && <div className="min-w-0 break-words rounded-[var(--radius-lg)] bg-surface-raised p-3" data-debug-id="voice-test-transcript">
      <Text role="label">Transcript {transcript.language ? '(' + transcript.language + ')' : ''}</Text>
      <Text role="body-sm">{transcript.text || 'No speech detected.'}</Text>
    </div>}
    {audioUrl && <audio controls src={audioUrl} aria-label="Provider test audio" className="w-full max-w-full" data-debug-id="voice-test-audio" />}
  </Panel>;
}
