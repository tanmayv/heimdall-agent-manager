import { useRef, useState } from 'react';
import { Button, Input, Panel, Text, Toggle } from '@ui';
import { apiErrorText } from '../../../api/cookieFetch';
import { voiceApi, type VoiceKind, type VoiceProfile, type VoiceProvider } from '../../../api/voice';
import { VoiceField, VoiceIssue, VoiceSelect, voiceGrid } from './VoiceFields';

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
  const [saved, setSaved] = useState(false);

  function patch(value: Partial<VoiceProfile>) {
    setProfile(previous => ({ ...previous, ...value }));
    setSaved(false);
  }
  function changeVoice(id: number, value: Partial<{ language: string; voice: string }>) {
    setVoices(previous => previous.map(row => row.id === id ? { ...row, ...value } : row));
    setSaved(false);
  }
  async function save() {
    setIssue('');
    setSaved(false);
    setBusy(true);
    try {
      const keys = voices.map(({ language }) => language.trim().toLowerCase());
      if (new Set(keys).size !== keys.length) throw new Error('Use one voice per language.');
      const updated = await voiceApi.saveProfile({
        ...profile, language: mode === 'auto' ? 'auto' : profile.language.trim(),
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
    return <VoiceField label={label}><VoiceSelect value={selected} onChange={e => patch({ [key]: e.target.value })}
      data-debug-id={'voice-profile-provider-' + kind}>
      <option value="">None configured</option>
      {selected && !eligible.some(provider => provider.id === selected) && <option value={selected}>Unavailable provider (saved)</option>}
      {eligible.map(provider => <option key={provider.id} value={provider.id}>{provider.config.name}</option>)}
    </VoiceSelect></VoiceField>;
  };

  return <Panel className="min-w-0 space-y-3" data-debug-id="voice-profile">
    <Text as="h3" role="heading">Voice profile</Text>
    <form onSubmit={e => { e.preventDefault(); void save(); }} data-debug-id="voice-profile-form">
      <fieldset disabled={busy} className="min-w-0 space-y-4">
        <div className="flex items-start justify-between gap-3 border-b border-subtle pb-3">
          <div>
            <Text id="voice-profile-enable-label" role="label">Enable voice</Text>
            <Text role="body-sm" tone="muted">Use this profile for voice calls and voice notes.</Text>
          </div>
          <Toggle checked={profile.enabled} onChange={enabled => patch({ enabled })} aria-labelledby="voice-profile-enable-label"
            data-debug-id="voice-profile-enable" />
        </div>
        <div className={voiceGrid}>
          {providerPicker('stt', 'Speech-to-text provider')}
          {providerPicker('tts', 'Text-to-speech provider')}
          <VoiceField label="Language"><VoiceSelect value={mode} onChange={e => {
            const value = e.target.value;
            setMode(value);
            patch({ language: value === 'auto' ? 'auto' : profile.language === 'auto' ? '' : profile.language });
          }} data-debug-id="voice-profile-language-mode">
            <option value="auto">Auto-detect</option><option value="pinned">Pinned language</option>
          </VoiceSelect></VoiceField>
          {mode === 'pinned' && <VoiceField label="Language code"><Input required width="full" value={profile.language}
            placeholder="e.g. en, hi, en-GB" onChange={language => patch({ language })} data-debug-id="voice-profile-language" /></VoiceField>}
        </div>
        <fieldset className="min-w-0 space-y-2">
          <legend className="mb-2 text-sm font-medium text-primary">Voice per language</legend>
          {voices.map(row => <div key={row.id} className="space-y-2 rounded-lg border border-subtle p-2">
            <div className={voiceGrid}>
              <VoiceField label="Language code"><Input required width="full" value={row.language} placeholder="hi"
                onChange={language => changeVoice(row.id, { language })} data-debug-id={'voice-profile-voice-language-' + row.id} /></VoiceField>
              <VoiceField label="Voice"><Input required width="full" value={row.voice} placeholder="hf_alpha"
                onChange={voice => changeVoice(row.id, { voice })} data-debug-id={'voice-profile-voice-id-' + row.id} /></VoiceField>
            </div>
            <Button variant="ghost" size="sm" data-debug-id={'voice-profile-voice-remove-' + row.id}
              aria-label={'Remove voice for ' + (row.language || 'language ' + (row.id + 1))}
              onClick={() => { setVoices(previous => previous.filter(item => item.id !== row.id)); setSaved(false); }}>Remove</Button>
          </div>)}
          <Button size="sm" disabled={voices.length >= 100} data-debug-id="voice-profile-voice-add" onClick={() => {
            const id = nextId.current++;
            setVoices(previous => [...previous, { id, language: '', voice: '' }]); setSaved(false);
          }}>Add language voice</Button>
        </fieldset>
        <details className="space-y-3 border-t border-subtle pt-3">
          <summary className="cursor-pointer text-sm font-medium text-primary" data-debug-id="voice-profile-timing-summary">Voice detection and call behavior</summary>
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
            <VoiceField label="When I speak during a reply">
              <VoiceSelect value={profile.interrupt_policy}
                onChange={e => patch({ interrupt_policy: e.target.value === 'queue' ? 'queue' : 'cancel' })} data-debug-id="voice-profile-interrupt">
                <option value="cancel">Cancel the agent’s reply</option><option value="queue">Queue my speech</option>
              </VoiceSelect>
              <Text as="span" role="body-sm" tone="muted" className="block">Applies to the next call. Queued speech waits for the current reply to finish.</Text>
            </VoiceField>
            <VoiceField label="Auto-hangup (minutes, 0 disables)"><Input width="full" type="number" required min={0} max={1440}
              value={String(profile.auto_hangup_min)} onChange={value => patch({ auto_hangup_min: Number(value) })}
              data-debug-id="voice-profile-auto-hangup" /></VoiceField>
          </div>
          <label className="flex items-center gap-2 text-sm text-primary">
            <input type="checkbox" checked={profile.tool_cue} onChange={e => patch({ tool_cue: e.target.checked })}
              data-debug-id="voice-profile-tool-cue" />
            Play a cue when the agent uses a tool
          </label>
        </details>
        {issue && <VoiceIssue>{issue}</VoiceIssue>}
        {saved && <p role="status" className="text-sm text-muted">Profile saved.</p>}
        <Button type="submit" variant="primary" loading={busy} data-debug-id="voice-profile-save">Save profile</Button>
      </fieldset>
    </form>
  </Panel>;
}
