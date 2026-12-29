import { useRef, useState } from 'react';
import { flushSync } from 'react-dom';
import { Input, Panel, SectionHeader, Text, Toggle } from '@ui';
import { apiErrorText } from '../../../api/cookieFetch';
import { voiceApi, type VoiceKind, type VoiceProfile, type VoiceProvider } from '../../../api/voice';
import { DEFAULT_BARGE_IN_MS, MAX_BARGE_IN_MS } from '../../../services/voice/vadSettings';
import { SpeakerLockSettings } from './SpeakerLockSettings';
import { VoiceButton, VoiceCheckbox, VoiceField, VoiceIssue, VoiceSection, VoiceSelect, voiceGrid } from './VoiceFields';

const inRange = (value: number | undefined, min: number, max: number) => typeof value === 'number' && Number.isFinite(value) && value >= min && value <= max;

/** Same limits as the inputs in "Voice detection and call behavior". */
function timingValid(profile: VoiceProfile): boolean {
  const { vad } = profile;
  return inRange(vad.threshold, 0, 1) && inRange(vad.min_speech_ms, 0, 5000) && inRange(vad.silence_ms, 1, 10000)
    && inRange(vad.barge_in_ms ?? DEFAULT_BARGE_IN_MS, 1, MAX_BARGE_IN_MS) && inRange(profile.auto_hangup_min, 0, 1440);
}

export function VoiceProfileEditor({ initial, providers, onSave }: {
  initial: VoiceProfile; providers: VoiceProvider[]; onSave: (profile: VoiceProfile) => void;
}) {
  const [profile, setProfile] = useState(initial);
  const [mode, setMode] = useState(initial.language === 'auto' ? 'auto' : 'pinned');
  const [voices, setVoices] = useState(() => Object.entries(initial.voice_by_language)
    .map(([language, voice], id) => ({ id, language, voice })));
  const nextId = useRef(voices.length);
  const [issue, setIssue] = useState('');
  const [busy, setBusy] = useState(false);
  const [speakerBusy, setSpeakerBusy] = useState(false);
  const [saved, setSaved] = useState(false);
  const [timingOpen, setTimingOpen] = useState(false);

  function patch(value: Partial<VoiceProfile>) {
    setProfile(previous => ({ ...previous, ...value }));
    setSaved(false);
  }
  function changeVoice(id: number, value: Partial<{ language: string; voice: string }>) {
    setVoices(previous => previous.map(row => row.id === id ? { ...row, ...value } : row));
    setSaved(false);
  }
  async function save() {
    if (speakerBusy) return;
    setIssue('');
    setSaved(false);
    setBusy(true);
    try {
      const keys = voices.map(({ language }) => language.trim().toLowerCase());
      if (new Set(keys).size !== keys.length) throw new Error('Use one voice per language.');
      const updated = await voiceApi.saveProfile({
        ...profile, interrupt_policy: 'cancel', language: mode === 'auto' ? 'auto' : profile.language.trim(),
        voice_by_language: Object.fromEntries(voices.map(({ voice }, index) => [keys[index], voice.trim()])),
      });
      setProfile(updated);
      onSave(updated);
      setSaved(true);
    } catch (error) {
      setIssue(apiErrorText(error));
    } finally { setBusy(false); }
  }

  const providerPicker = (kind: VoiceKind, label: string) => {
    const key = kind === 'stt' ? 'stt_provider_id' : 'tts_provider_id';
    const eligible = providers.filter(provider => provider.config.kind === kind);
    const selected = profile[key];
    return <VoiceField label={label}><VoiceSelect value={selected} onChange={id => patch({ [key]: id })}
      data-debug-id={'voice-profile-provider-' + kind}>
      <option value="">None configured</option>
      {selected && !eligible.some(provider => provider.id === selected) && <option value={selected}>Unavailable provider (saved)</option>}
      {eligible.map(provider => <option key={provider.id} value={provider.id}>{provider.config.name}</option>)}
    </VoiceSelect></VoiceField>;
  };

  return <Panel className="min-w-0 space-y-3" data-debug-id="voice-profile">
    <SectionHeader title="Voice profile" />
    <form onSubmit={e => { e.preventDefault(); void save(); }} data-debug-id="voice-profile-form">
      <fieldset disabled={busy} className="min-w-0 space-y-4">
        <div className="flex items-start justify-between gap-3 border-b border-subtle pb-3">
          <div>
            <Text id="voice-profile-enable-label" role="label">Enable voice</Text>
            <Text role="body-sm" tone="muted">Use this profile for voice calls and voice notes.</Text>
          </div>
          <Toggle mobileTouchTarget checked={profile.enabled} onChange={enabled => patch({ enabled })} aria-labelledby="voice-profile-enable-label"
            data-debug-id="voice-profile-enable" />
        </div>
        <div className={voiceGrid}>
          {providerPicker('stt', 'Speech-to-text provider')}
          {providerPicker('tts', 'Text-to-speech provider')}
          <VoiceField label="Language"><VoiceSelect value={mode} onChange={value => {
            setMode(value);
            patch({ language: value === 'auto' ? 'auto' : profile.language === 'auto' ? '' : profile.language });
          }} data-debug-id="voice-profile-language-mode">
            <option value="auto">Auto-detect</option><option value="pinned">Pinned language</option>
          </VoiceSelect></VoiceField>
          {mode === 'pinned' && <VoiceField label="Language code"><Input required width="full" value={profile.language}
            placeholder="e.g. en, hi, en-GB" onChange={language => patch({ language })} data-debug-id="voice-profile-language" /></VoiceField>}
        </div>
        <fieldset className="min-w-0 space-y-2">
          <legend className="mb-2"><Text as="span" role="label">Voice per language</Text></legend>
          {voices.map(row => <div key={row.id} className="space-y-2 rounded-[var(--radius-lg)] border border-subtle p-2">
            <div className={voiceGrid}>
              <VoiceField label="Language code"><Input required width="full" value={row.language} placeholder="hi"
                onChange={language => changeVoice(row.id, { language })} data-debug-id={'voice-profile-voice-language-' + row.id} /></VoiceField>
              <VoiceField label="Voice"><Input required width="full" value={row.voice} placeholder="hf_alpha"
                onChange={voice => changeVoice(row.id, { voice })} data-debug-id={'voice-profile-voice-id-' + row.id} /></VoiceField>
            </div>
            <VoiceButton variant="ghost" size="sm" data-debug-id={'voice-profile-voice-remove-' + row.id}
              aria-label={'Remove voice for ' + (row.language || 'language ' + (row.id + 1))}
              onClick={() => { setVoices(previous => previous.filter(item => item.id !== row.id)); setSaved(false); }}>Remove</VoiceButton>
          </div>)}
          <VoiceButton size="sm" disabled={voices.length >= 100} data-debug-id="voice-profile-voice-add" onClick={() => {
            const id = nextId.current++;
            setVoices(previous => [...previous, { id, language: '', voice: '' }]); setSaved(false);
          }}>Add language voice</VoiceButton>
        </fieldset>
        <VoiceSection title="Voice detection and call behavior" debugId="voice-profile-timing-summary"
          open={timingOpen} onOpenChange={setTimingOpen}>
          <div className={voiceGrid}>
            <VoiceField label="Speech detection threshold (0–1)"><Input width="full" type="number" required min={0} max={1} step="any"
              value={String(profile.vad.threshold)} data-debug-id="voice-profile-vad-threshold"
              onChange={value => patch({ vad: { ...profile.vad, threshold: Number(value) } })} /></VoiceField>
            <VoiceField label="Minimum speech (ms)"><Input width="full" type="number" required min={0} max={5000}
              value={String(profile.vad.min_speech_ms)} data-debug-id="voice-profile-vad-minimum"
              onChange={value => patch({ vad: { ...profile.vad, min_speech_ms: Number(value) } })} /></VoiceField>
            <VoiceField label="End-of-speech silence (ms)"><Input width="full" type="number" required min={1} max={10000}
              value={String(profile.vad.silence_ms)} data-debug-id="voice-profile-vad-silence"
              onChange={value => patch({ vad: { ...profile.vad, silence_ms: Number(value) } })} /></VoiceField>
            <VoiceField label="Speech to stop playback (ms)"><Input width="full" type="number" required min={1} max={MAX_BARGE_IN_MS}
              value={String(profile.vad.barge_in_ms ?? DEFAULT_BARGE_IN_MS)} data-debug-id="voice-profile-vad-barge-in"
              onChange={value => patch({ vad: { ...profile.vad, barge_in_ms: Number(value) } })} /></VoiceField>
            <VoiceField label="Auto-hangup (minutes, 0 disables)"><Input width="full" type="number" required min={0} max={1440}
              value={String(profile.auto_hangup_min)} onChange={value => patch({ auto_hangup_min: Number(value) })}
              data-debug-id="voice-profile-auto-hangup" /></VoiceField>
          </div>
          <VoiceCheckbox checked={profile.tool_cue} onChange={tool_cue => patch({ tool_cue })}
            data-debug-id="voice-profile-tool-cue">Play a cue when the agent uses a tool</VoiceCheckbox>
        </VoiceSection>
        <SpeakerLockSettings value={profile.speaker_lock} vad={profile.vad} onActivity={setSpeakerBusy}
          onChange={speaker_lock => patch({ speaker_lock })} />
        {issue && <VoiceIssue>{issue}</VoiceIssue>}
        {saved && <div role="status"><Text role="body-sm" tone="muted" className="break-words">Profile saved.</Text></div>}
        <VoiceButton type="submit" variant="primary" loading={busy} disabled={speakerBusy} data-debug-id="voice-profile-save"
          onClick={() => {
            // A closed section is not rendered, so native validation cannot reach its fields: open it first.
            if (!timingOpen && !timingValid(profile)) flushSync(() => setTimingOpen(true));
          }}>Save profile</VoiceButton>
      </fieldset>
    </form>
  </Panel>;
}
