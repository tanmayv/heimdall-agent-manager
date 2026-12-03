type CallCommand = 'mute' | 'unmute' | 'hangup';

const names = new Set(['ninjy', 'ninja', 'ninji', 'ninjie', 'ninjee', 'injy']);
const phrases: ReadonlyArray<readonly [string, CallCommand]> = [
  ['call mute', 'mute'],
  ['call unmute', 'unmute'],
  ['call un mute', 'unmute'],
  ['end call', 'hangup'],
  ['end the call', 'hangup'],
  ['hang up', 'hangup'],
];
const tokens = (text: string) => text.normalize('NFC').toLowerCase().match(/[\p{L}\p{M}\p{N}]+/gu) ?? [];

export function callCommand(text: string): CallCommand | undefined {
  const [name, ...rest] = tokens(text);
  const body = rest.join(' ');
  if (names.has(name)) return phrases.find(([phrase]) => phrase === body)?.[1];
}

// Realtime deltas can stop mid-word. Hold barge-in while the raw hypothesis
// could still be a command, but never act until STT sees the whole utterance.
export function couldBeCallCommand(text: string): boolean {
  const [name, ...rest] = tokens(text);
  if (!name) return false;
  if (!rest.length) return [...names].some(candidate => candidate.startsWith(name));
  const body = rest.join(' ');
  return names.has(name) && phrases.some(([phrase]) => phrase.startsWith(body));
}
