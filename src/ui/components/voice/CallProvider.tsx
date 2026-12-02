import { createContext, useContext, useEffect, useMemo, useSyncExternalStore, type ReactNode } from 'react';
import { useDispatch } from 'react-redux';
import { ApiError, apiUrl, cookieJsonFetch, cookieMutation, errorFromResponse, queryErrorStatus } from '../../api/cookieFetch';
import { chatEndpoints, useFetchConversationMessagesQuery } from '../../api/endpoints/chats';
import { heimdallApi } from '../../api/heimdallApi';
import { authenticatedStreamUrl } from '../../api/userStreamUrl';
import { getExpectedUserGeneration, getExpectedUserId } from '../../utils/expectedUser';
import { prepareChatWriteIntent } from '../../utils/chatWriteIntent';
import { buildConversationHash } from '../../utils/conversationUrl';
import { decryptVaultText, getActiveVaultKey, isVaultArmored } from '../../utils/vaultContent';
import { CallManager, EMPTY_CALL, type CallFocus, type CallSnapshot, type VoiceProfile } from '../../services/voice/CallManager';
import { observeAssistantOutput, durableReplyObservation } from '../../services/voice/assistantObservation';
import { openCapture, openPlayback } from '../../services/voice/browserAudio';
import { encodeOggOpus, supportsOggOpus } from '../../services/voice/oggOpus';

const callApi = heimdallApi.injectEndpoints({
  endpoints: build => ({
    voiceCallProfile: build.query<VoiceProfile | null, void>({
      async queryFn() {
        try { return { data: await cookieJsonFetch('/voice/profile') }; }
        catch (error) {
          if (queryErrorStatus(error) === 404) return { data: null };
          return { error: { status: 'CUSTOM_ERROR', error: 'Could not load your voice profile.' } };
        }
      },
    }),
  }),
});
export const useVoiceCallProfile = callApi.useVoiceCallProfileQuery;

function deviceId() {
  const key = 'heimdall-voice-device';
  try {
    const previous = sessionStorage.getItem(key);
    if (previous) return previous;
    const next = crypto.randomUUID();
    sessionStorage.setItem(key, next);
    return next;
  } catch { return crypto.randomUUID(); }
}
export function voiceSentId(result: any): string {
  return String(result?.message_id || result?.message?.message_id || '');
}
const CallContext = createContext<CallManager | null>(null);
const noSubscribe = () => () => {};
const emptySnapshot = () => EMPTY_CALL;

export function useCallManager() { return useContext(CallContext); }
export function useCallSnapshot(): CallSnapshot {
  const manager = useCallManager();
  return useSyncExternalStore(manager?.subscribe ?? noSubscribe, manager?.snapshot ?? emptySnapshot);
}
function ReplyObserver({ manager, conversationId }: { manager: CallManager; conversationId: string }) {
  const { currentData } = useFetchConversationMessagesQuery({ conversationId });
  useEffect(() => {
    for (const row of [...(currentData?.messages ?? [])].reverse()) {
      const event = durableReplyObservation(conversationId, row);
      if (event) manager.observe(event);
    }
  }, [conversationId, currentData, manager]);
  return null;
}

export function CallProvider({ children, manager: injected }: { children: ReactNode; manager?: CallManager }) {
  const dispatch = useDispatch<any>();
  const manager = useMemo(() => injected ?? new CallManager({
    deviceId: deviceId(),
    async acquire(target, action, expected) {
      const response = await fetch(apiUrl('/voice/sessions'), {
        method: 'POST', credentials: 'include', headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ agent_instance_id: target.agentId, device_id: this.deviceId, action,
          expected_session_id: expected?.session_id, expected_epoch: expected?.epoch }),
      });
      if (!response.ok && response.status !== 409) throw await errorFromResponse(response);
      const json = await response.json();
      const focus = json.data as CallFocus | undefined;
      if (!focus?.session_id || !focus?.agent_instance_id || !focus.device_id ||
          !Number.isSafeInteger(focus.epoch) || focus.epoch < 1 || (response.ok && focus.device_id !== this.deviceId)) {
        throw new Error(json?.error?.message || 'The call could not be selected.');
      }
      return { focus, conflict: response.status === 409 };
    },
    async release(focus) {
      await cookieMutation('/voice/sessions/release', 'POST', {
        session_id: focus.session_id, device_id: focus.device_id, epoch: focus.epoch,
      }, { keepalive: true });
    },
    async connect(focus, opus, signal) {
      const { ticket } = await cookieMutation('/me/ws-ticket', 'POST');
      if (!ticket) throw new Error('Could not attach voice socket.');
      const url = new URL(await authenticatedStreamUrl('/api/v1/voice/sessions/' + encodeURIComponent(focus.session_id)));
      url.searchParams.set('device_id', this.deviceId);
      url.searchParams.set('epoch', String(focus.epoch));
      url.searchParams.set('ticket', ticket);
      if (opus) url.searchParams.set('ogg_opus', '1');
      signal.throwIfAborted();
      return new WebSocket(url);
    },
    capture: openCapture,
    playback: openPlayback,
    supportsOpus: supportsOggOpus,
    encodeOpus: encodeOggOpus,
    async send(target, text, voice, signal) {
      signal.throwIfAborted();
      const vault = getActiveVaultKey();
      const generation = getExpectedUserGeneration();
      if (!vault) throw new Error('Vault locked.');
      const intent = target.writeGeneration
        ? await prepareChatWriteIntent(getExpectedUserId(), target.conversationId, text, [], vault, voice)
        : undefined;
      signal.throwIfAborted();
      if (getActiveVaultKey() !== vault || getExpectedUserGeneration() !== generation) throw new Error('Vault or account changed.');
      const request = dispatch(chatEndpoints.endpoints.sendConversationMessage.initiate({
        conversationId: target.conversationId, body: intent?.body ?? text, voice,
        ...(intent ? { writeIntent: { key: intent.key, generation: target.writeGeneration } } : {}),
      }));
      const abort = () => request.abort();
      signal.addEventListener('abort', abort, { once: true });
      try {
        const result = await request.unwrap();
        intent?.confirm();
        return voiceSentId(result);
      }
      finally { signal.removeEventListener('abort', abort); request.reset(); }
    },
    async cancel(agentId, expected) {
      try {
        return await cookieMutation('/agent-instances/' + encodeURIComponent(agentId) + '/turn/cancel', 'POST', {
          reason: 'barge_in', expected_turn_id: expected.turnId, expected_launch_epoch: expected.launchEpoch,
        });
      } catch (error) {
        // A natural finish or relaunch during dispatch is not a failure to
        // stop the audio we were actually playing.
        if (error instanceof ApiError && error.status === 409 &&
            (error.errorCause === 'stale_turn' || error.errorCause === 'stale_launch')) return;
        throw error;
      }
    },
    async decrypt(sealed) {
      const key = getActiveVaultKey();
      if (!key || !isVaultArmored(sealed)) throw new Error('Voice only speaks unlocked, sealed replies.');
      const text = await decryptVaultText(sealed, key);
      if (getActiveVaultKey() !== key) throw new Error('Vault changed.');
      return text;
    },
    async resolveTarget(focus) {
      const result = await dispatch(chatEndpoints.endpoints.fetchConversation.initiate({
        conversationId: '', agentInstanceId: focus.agent_instance_id,
      }, { subscribe: false, forceRefetch: true })).unwrap();
      const row = result?.conversation ?? result;
      const conversationId = String(row?.conversation_id || '');
      if (!conversationId || row?.writes_enabled === false) return;
      return { agentId: focus.agent_instance_id, conversationId, href: buildConversationHash([focus.agent_instance_id]),
        writeGeneration: Number(row.write_generation) || undefined, name: String(row.agent_name || row.display_name || 'Agent') };
    },
    speakStatus(text, language) {
      if (!window.speechSynthesis || !text) return () => {};
      const line = new SpeechSynthesisUtterance(text);
      line.lang = language && language !== 'auto' ? language : 'en';
      window.speechSynthesis.speak(line);
      return () => { if (line.text) { line.text = ''; window.speechSynthesis.cancel(); } };
    },
  }), [dispatch, injected]);
  const snapshot = useSyncExternalStore(manager.subscribe, manager.snapshot);
  useEffect(() => {
    const unsubscribe = observeAssistantOutput(manager.observe);
    const visibility = () => manager.setForeground(document.visibilityState !== 'hidden');
    const hide = () => manager.setForeground(false);
    visibility();
    document.addEventListener('visibilitychange', visibility);
    window.addEventListener('pagehide', hide);
    window.addEventListener('pageshow', visibility);
    return () => {
      unsubscribe();
      document.removeEventListener('visibilitychange', visibility);
      window.removeEventListener('pagehide', hide);
      window.removeEventListener('pageshow', visibility);
      manager.destroy();
    };
  }, [manager]);
  const conversationId = snapshot.active?.target.conversationId;
  return <CallContext.Provider value={manager}>
    {conversationId && <ReplyObserver manager={manager} conversationId={conversationId} />}
    {children}
  </CallContext.Provider>;
}
