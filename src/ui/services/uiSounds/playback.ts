import { type UiSound, type UiSoundEvent, type UiSoundPreferences } from './preferences.ts';
import { createVoiceCommandCuePlayer } from './voiceCommandCue.ts';

const urls: Record<UiSound, URL> = {
  send: new URL('./send.wav', import.meta.url),
  receive: new URL('./receive.wav', import.meta.url),
  'request-answer': new URL('./request-answer.wav', import.meta.url),
  'action-card': new URL('./action-card.wav', import.meta.url),
};

export const ARRIVAL_WINDOW_MS = 450;
const SEEN_LIMIT = 2048;

type Cue = { event: UiSoundEvent; id: string };
type Lane = 'sent' | 'arrival' | 'preview';
type Stop = () => void;
type Play = (sound: UiSound, isCurrent: () => boolean) => Promise<Stop | undefined>;

export function createUiSoundPlayer(play: Play, now = () => performance.now()) {
  const seen = new Set<string>();
  const lanes = new Map<Lane, { stop?: Stop }>();
  let lastArrival = -Infinity;
  let callSpeaking = false;

  function stop(lane: Lane) {
    const current = lanes.get(lane);
    lanes.delete(lane);
    current?.stop?.();
  }

  function start(lane: Lane, sound: UiSound) {
    stop(lane);
    const request: { stop?: Stop } = {};
    lanes.set(lane, request);
    const isCurrent = () => lanes.get(lane) === request;
    void play(sound, isCurrent).then(end => {
      if (isCurrent()) request.stop = end;
      else end?.();
    }).catch(() => { /* audio must never affect sends or the event stream */ });
  }

  return {
    cue({ event, id }: Cue, prefs: UiSoundPreferences) {
      const incoming = event !== 'sent';
      // A question may have both a chat and card representation. The input ID
      // is namespaced by the mapper, not by the selected sound.
      if (!id || seen.has(id)) return;
      seen.add(id);
      if (seen.size > SEEN_LIMIT) seen.delete(seen.values().next().value!);

      const choice = prefs.choices[event];
      if (!prefs.enabled || choice === 'none') return;
      if (incoming) {
        const time = now();
        if (callSpeaking || time - lastArrival < ARRIVAL_WINDOW_MS) return;
        lastArrival = time;
      }
      start(incoming ? 'arrival' : 'sent', choice);
    },
    preview(sound: UiSound) { start('preview', sound); },
    setCallSpeaking(speaking: boolean) {
      callSpeaking = speaking;
      if (speaking) stop('arrival');
    },
    stopArrival() { stop('arrival'); },
    stopAutomatic() {
      stop('arrival');
      stop('sent');
    },
    reset() {
      stop('arrival');
      stop('sent');
      stop('preview');
      seen.clear();
      lastArrival = -Infinity;
      callSpeaking = false;
    },
  };
}

let context: AudioContext | undefined;
// Use the gesture-unlocked UI context so the hang-up tone can play after
// the call has closed its own playback and microphone.
export const voiceCommandCuePlayer = createVoiceCommandCuePlayer(() => context);
const decoded = new Map<UiSound, Promise<AudioBuffer>>();

export function uiSoundUnlocked(): boolean {
  return context?.state === 'running';
}

async function play(sound: UiSound, isCurrent: () => boolean): Promise<Stop | undefined> {
  const audio = context;
  if (!audio || audio.state !== 'running') return;
  let buffer = decoded.get(sound);
  if (!buffer) {
    buffer = fetch(urls[sound]).then(response => {
      if (!response.ok) throw new Error('Sound unavailable');
      return response.arrayBuffer();
    }).then(bytes => audio.decodeAudioData(bytes)).catch(error => {
      decoded.delete(sound);
      throw error;
    });
    decoded.set(sound, buffer);
  }
  const data = await buffer;
  if (!isCurrent() || audio.state !== 'running') return;
  const source = audio.createBufferSource();
  source.buffer = data;
  source.connect(audio.destination);
  source.onended = () => source.disconnect();
  source.start();
  return () => {
    try { source.stop(); } catch { /* already ended */ }
    source.disconnect();
  };
}

function unlock() {
  try {
    context ??= new AudioContext();
    // Call resume synchronously inside a real input gesture. A browser may
    // suspend a previously unlocked context, so keep listening for gestures.
    return context.state === 'running' ? Promise.resolve() : context.resume();
  } catch {
    return Promise.resolve();
  }
}

export function installUiSoundUnlock(target: Document) {
  const onGesture = (event: Event) => {
    if (event.isTrusted) void unlock().catch(() => { /* blocked by browser */ });
  };
  target.addEventListener('pointerup', onGesture, true);
  target.addEventListener('keydown', onGesture, true);
}

export const uiSoundPlayer = createUiSoundPlayer(play);

export function previewVoiceCommandCue(preferences: () => UiSoundPreferences) {
  void unlock().then(() => voiceCommandCuePlayer.play('unmute', preferences()))
    .catch(() => { /* blocked by browser */ });
}

export function previewUiSound(sound: UiSound) {
  void unlock().then(() => uiSoundPlayer.preview(sound)).catch(() => { /* blocked by browser */ });
}
