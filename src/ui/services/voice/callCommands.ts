type CallCommand = 'mute' | 'unmute' | 'hangup';

const wakeWord = 'computer';
const phrases: ReadonlyArray<readonly [string, CallCommand]> = [
  ['mute', 'mute'],
  ['newt', 'mute'], // Observed STT substitution, only immediately after the wake word.
  ['call mute', 'mute'],
  ['unmute', 'unmute'],
  ['un mute', 'unmute'],
  ['call unmute', 'unmute'],
  ['call un mute', 'unmute'],
  ['end call', 'hangup'],
  ['end the call', 'hangup'],
  ['hang up', 'hangup'],
];
const tokens = (text: string) => text.normalize('NFC').toLowerCase().match(/[\p{L}\p{M}\p{N}]+/gu) ?? [];

export function callCommand(text: string): CallCommand | undefined {
  const [first, ...rest] = tokens(text);
  const body = rest.join(' ');
  if (first === wakeWord) return phrases.find(([phrase]) => phrase === body)?.[1];
}

// Realtime deltas can stop mid-word. Hold barge-in while the raw hypothesis
// could still be a command, but never act until STT sees the whole utterance.
export function couldBeCallCommand(text: string): boolean {
  const [first, ...rest] = tokens(text);
  if (!first) return false;
  if (!rest.length) return wakeWord.startsWith(first);
  const body = rest.join(' ');
  return first === wakeWord && phrases.some(([phrase]) => phrase.startsWith(body));
}
