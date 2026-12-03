import { useLayoutEffect, useRef, useState } from 'react';
import { apiErrorText } from '../../api/cookieFetch';
import { voiceApi } from '../../api/voice';
import { elevenLabsErrorText } from '../../services/voice/providerError';
import { openPlayback, type CallPlayback } from '../../services/voice/browserAudio';
import { AUDIO_RATE } from '../../services/voice/pcm';
import { getExpectedUserGeneration } from '../../utils/expectedUser';
import { containsVaultArmored, decryptVaultLabel, getActiveVaultKey, VAULT_MASK_PLACEHOLDER } from '../../utils/vaultContent';
import type { VaultKeyring } from '../../utils/vaultCrypto';
import type { ChatMessage } from './types';

type PlaybackMessage = Pick<ChatMessage, 'key' | 'body'>;
type Run = { message: PlaybackMessage; stop: (issue?: string) => void };
let foreground: Run | undefined; // Only one transcript speaks, including across tiled panes.
const CHUNK_BYTES = 14 * AUDIO_RATE * 2; // Leave room for the browser queue's scheduling lead.

export function canReadMessage(message: ChatMessage, key: VaultKeyring | null) {
  const type = message.messageType;
  return !message.isUser && (!type || type === 'text' || type === 'action' || type === 'multi_question') &&
    Boolean(message.body.trim()) && (Boolean(key) || !containsVaultArmored(message.body));
}

function drained(playback: CallPlayback, signal: AbortSignal) {
  return new Promise<void>((resolve, reject) => {
    const abort = () => reject(signal.reason);
    signal.addEventListener('abort', abort, { once: true });
    playback.afterQueued(() => {
      signal.removeEventListener('abort', abort);
      resolve();
    });
  });
}

export function useMessagePlayback(providerId: string, conversation: string, key: VaultKeyring | null, messages: ChatMessage[]) {
  const [playing, setPlaying] = useState<string>();
  const [issue, setIssue] = useState<{ key: string; text: string }>();
  const current = useRef<Run | undefined>(undefined);

  useLayoutEffect(() => {
    setIssue(undefined);
    setPlaying(undefined);
    return () => {
      const run = current.current;
      current.current = undefined;
      run?.stop();
    };
  }, [conversation, key, providerId]);
  useLayoutEffect(() => {
    const message = current.current?.message;
    if (message && !messages.some(row => row.key === message.key && row.body === message.body)) current.current?.stop();
  }, [messages]);

  function toggle(message: PlaybackMessage) {
    if (!providerId) return;
    if (current.current?.message.key === message.key) {
      current.current.stop();
      return;
    }
    foreground?.stop();
    setIssue(undefined);
    const abort = new AbortController();
    const { signal } = abort;
    let playback: CallPlayback | undefined;
    const onPageHide = () => run.stop();
    const run: Run = { message, stop(error) {
      if (signal.aborted) return;
      abort.abort();
      window.removeEventListener('pagehide', onPageHide);
      playback?.close();
      if (foreground === run) foreground = undefined;
      if (current.current === run) {
        current.current = undefined;
        setPlaying(undefined);
        if (error) setIssue({ key: message.key, text: error });
      }
    } };
    window.addEventListener('pagehide', onPageHide);
    foreground = current.current = run;
    setPlaying(message.key);
    const generation = getExpectedUserGeneration();
    const check = () => {
      signal.throwIfAborted();
      if (getExpectedUserGeneration() !== generation || (key && getActiveVaultKey() !== key)) {
        throw new Error('Account or vault changed.');
      }
    };
    void (async () => {
      try {
        // Open the output route in the original click stack for mobile autoplay.
        playback = openPlayback(() => {});
        const text = await decryptVaultLabel(message.body, key);
        check();
        if (containsVaultArmored(text) || text.includes(VAULT_MASK_PLACEHOLDER)) throw new Error('Message could not be unlocked.');
        const fetchClip = (offset: number) => voiceApi.playback(providerId, text, offset, signal);
        let clip = await fetchClip(0);
        let offset = 0;
        for (;;) {
          check();
          if (!clip.audio_b64 && offset === 0) {
            run.stop('This message has no speakable text.');
            return;
          }
          const raw = atob(clip.audio_b64);
          const pcm = new Uint8Array(raw.length);
          for (let i = 0; i < raw.length; i++) pcm[i] = raw.charCodeAt(i);
          if (!pcm.length || pcm.length % 2) throw new Error('Invalid speech audio.');
          const next = clip.next_offset;
          if (!Number.isSafeInteger(next) || (next !== 0 && next <= offset)) throw new Error('Invalid speech continuation.');
          const output = playback;
          const ended = (async () => {
            for (let i = 0; i < pcm.length; i += CHUNK_BYTES) {
              check();
              if (!output.push(pcm.subarray(i, i + CHUNK_BYTES))) throw new Error('Speech audio exceeded the playback queue.');
              await drained(output, signal);
            }
          })();
          if (!next) {
            await ended;
            run.stop();
            return;
          }
          // At most one look-ahead synthesis. Queue all pieces from this
          // response before advancing to the next text offset.
          [clip] = await Promise.all([fetchClip(next), ended]);
          offset = next;
        }
      } catch (error) {
        run.stop(elevenLabsErrorText(apiErrorText(error)) ?? 'Could not read this message aloud.');
      }
    })();
  }

  return { playing, issue, toggle };
}
