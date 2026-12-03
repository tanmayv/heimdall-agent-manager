import { bindUiSoundTabs, setUiSoundCallSpeaking } from '../../services/uiSounds/tabs';
import { createContext, useContext, useEffect, useMemo, useSyncExternalStore, type ReactNode } from 'react';
import { useDispatch, useStore } from 'react-redux';
import { voiceCommandCuePlayer } from '../../services/uiSounds/playback';
import { currentUiSoundPreferences, selectNotificationsState } from '../../store/notificationsSlice';
import { ApiError, apiUrl, cookieJsonFetch, cookieMutation, errorFromResponse } from '../../api/cookieFetch';
import { chatEndpoints, useFetchConversationMessagesQuery } from '../../api/endpoints/chats';
import { useFetchAgentInstanceQuery } from '../../api/endpoints/agents';
import { useVoiceCallProfile } from '../../api/endpoints/voiceCall';
import { authenticatedStreamUrl } from '../../api/userStreamUrl';
import { getExpectedUserGeneration, getExpectedUserId } from '../../utils/expectedUser';
import { prepareChatWriteIntent } from '../../utils/chatWriteIntent';
import { decryptVaultText, getActiveVaultKey, isVaultArmored } from '../../utils/vaultContent';
import { CallManager, EMPTY_CALL, type CallFocus, type CallSnapshot } from '../../services/voice/CallManager';
import { observeAssistantOutput, observeInputDeliveries, deliveryObservation, durableReplyObservation } from '../../services/voice/assistantObservation';
import { voiceDebugSetting } from '../../services/voice/debugReport';
import { openCapture, openPlayback } from '../../services/voice/browserAudio';
import { encodeOggOpus, supportsOggOpus } from '../../services/voice/oggOpus';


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
const ReadAloudProviderContext = createContext('');
const noSubscribe = () => () => {};
const emptySnapshot = () => EMPTY_CALL;

export function useCallManager() { return useContext(CallContext); }
export function useReadAloudProvider() { return useContext(ReadAloudProviderContext); }
export function useCallSnapshot(): CallSnapshot {
  const manager = useCallManager();
  return useSyncExternalStore(manager?.subscribe ?? noSubscribe, manager?.snapshot ?? emptySnapshot);
}
function ReplyObserver({ manager, conversationId, agentId }: { manager: CallManager; conversationId: string; agentId: string }) {
  const { currentData } = useFetchConversationMessagesQuery({ conversationId });
  const { currentData: agent } = useFetchAgentInstanceQuery({ instanceId: agentId });
  const activity = agent?.instance?.activity_status;
  useEffect(() => {
    if (activity) manager.agentActivity(conversationId, ['active', 'busy', 'working'].includes(activity));
  }, [activity, conversationId, manager]);
  useEffect(() => {
    for (const row of [...(currentData?.messages ?? [])].reverse()) {
      const delivery = deliveryObservation(row);
      if (delivery) {
        manager.observeDelivery(conversationId, delivery.input, delivery.turnId, delivery.launchEpoch, delivery.utteranceId);
      }
      const event = durableReplyObservation(conversationId, row);
      if (event) manager.observe(event);
    }
  }, [conversationId, currentData, manager]);
  useEffect(() => {
    const controller = new AbortController();
    const { signal } = controller;
    const unsubscribe = observeInputDeliveries((chat, ids) => {
      if (chat !== conversationId) return;
      for (const input of new Set(ids)) {
        if (!manager.expectsEarlyDelivery(chat, input)) continue;
        // RTK tag invalidation waits for pending mutations, including the
        // very send whose delivery we need. Read just the affected row now.
        const url = apiUrl('/chats/' + encodeURIComponent(chat) + '/messages/' + encodeURIComponent(input));
        void fetch(url, { credentials: 'include', signal })
          .then(async response => response.ok ? deliveryObservation((await response.json()).data) : undefined)
          .then(delivery => {
            if (!signal.aborted && delivery?.input === input) {
              manager.observeDelivery(chat, input, delivery.turnId, delivery.launchEpoch, delivery.utteranceId);
            }
          })
          .catch(() => { /* The regular chat refresh remains the fallback. */ });
      }
    });
    return () => { unsubscribe(); controller.abort(); };
  }, [conversationId, manager]);
  return null;
}

export function CallProvider({ children, manager: injected, userId = '' }: { children: ReactNode; manager?: CallManager; userId?: string }) {
  const dispatch = useDispatch<any>();
  const store = useStore();
  const manager = useMemo(() => injected ?? new CallManager({
    deviceId: deviceId(),
    debugEnabled: () => voiceDebugSetting(getExpectedUserId()),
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
    async follow(focus) {
      return (await cookieMutation('/voice/sessions/focus', 'POST', {
        session_id: focus.session_id, device_id: focus.device_id, epoch: focus.epoch,
      })) || undefined;
    },
    async connect(focus, opus, signal, debug) {
      const { ticket } = await cookieMutation('/me/ws-ticket', 'POST');
      if (!ticket) throw new Error('Could not attach voice socket.');
      const url = new URL(await authenticatedStreamUrl('/api/v1/voice/sessions/' + encodeURIComponent(focus.session_id)));
      url.searchParams.set('device_id', this.deviceId);
      url.searchParams.set('epoch', String(focus.epoch));
      url.searchParams.set('ticket', ticket);
      if (opus) url.searchParams.set('ogg_opus', '1');
      if (debug) url.searchParams.set('debug_report', '1');
      signal.throwIfAborted();
      return new WebSocket(url);
    },
    capture: openCapture,
    playCommandCue: command => {
      const prefs = currentUiSoundPreferences(selectNotificationsState(store.getState()).sounds);
      voiceCommandCuePlayer.play(command, prefs);
    },
    capturingCommandCue: voiceCommandCuePlayer.capturingCue,
    playback: (playing, log) => openPlayback(playing, undefined, log),
    supportsOpus: supportsOggOpus,
    encodeOpus: encodeOggOpus,
    async send(target, text, voice, signal, focus) {
      signal.throwIfAborted();
      const vault = getActiveVaultKey();
      const generation = getExpectedUserGeneration();
      if (!vault) throw new Error('Vault locked.');
      let writeGeneration = target.writeGeneration;
      if (target.transferred) {
        const detail = await cookieJsonFetch('/chats/by-instance/' + encodeURIComponent(target.agentId), { signal });
        const chat = detail?.data ?? detail;
        if (chat?.conversation_id !== target.conversationId) throw new Error('The call conversation changed.');
        writeGeneration = Number(chat.write_generation || 0);
        signal.throwIfAborted();
      }
      const intent = writeGeneration
        ? await prepareChatWriteIntent(getExpectedUserId(), target.conversationId, text, [], vault, voice)
        : undefined;
      signal.throwIfAborted();
      if (getActiveVaultKey() !== vault || getExpectedUserGeneration() !== generation) throw new Error('Vault or account changed.');
      const request = dispatch(chatEndpoints.endpoints.sendConversationMessage.initiate({
        conversationId: target.conversationId, body: intent?.body ?? text, voice,
        ...(focus ? { callFocus: { session_id: focus.session_id, device_id: focus.device_id, epoch: focus.epoch } } : {}),
        ...(intent ? { writeIntent: { key: intent.key, generation: writeGeneration! } } : {}),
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
          reason: 'barge_in', expected_turn_id: expected?.turnId, expected_launch_epoch: expected?.launchEpoch,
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
    speakStatus(text, language, events) {
      const synthesis = window.speechSynthesis;
      if (!synthesis || !window.SpeechSynthesisUtterance || !text) {
        events.error();
        return () => {};
      }
      let line: SpeechSynthesisUtterance | undefined;
      const detach = () => {
        if (!line) return false;
        line.onstart = line.onend = line.onerror = null;
        line = undefined;
        return true;
      };
      try {
        line = new window.SpeechSynthesisUtterance(text);
        line.lang = language && language !== 'auto' ? language : 'en';
        line.onstart = events.start;
        line.onend = () => { if (detach()) events.end(); };
        line.onerror = () => { if (detach()) events.error(); };
        synthesis.speak(line);
      } catch {
        detach();
        events.error();
      }
      return () => { if (detach()) synthesis.cancel(); };
    },
  }), [dispatch, injected, store]);
  const snapshot = useSyncExternalStore(manager.subscribe, manager.snapshot);
  const { currentData: profile } = useVoiceCallProfile();
  const readAloudProvider = !snapshot.active && profile?.enabled ? profile.tts_provider_id : '';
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
  useEffect(() => {
    const releaseSounds = bindUiSoundTabs(userId);
    const syncSound = () => { void setUiSoundCallSpeaking(manager.snapshot().active?.state === 'speaking'); };
    const unsubscribe = manager.subscribe(syncSound);
    syncSound();
    return () => {
      unsubscribe();
      releaseSounds();
    };
  }, [manager, userId]);
  const target = snapshot.active?.target;
  return <CallContext.Provider value={manager}>
    {target && <ReplyObserver manager={manager} conversationId={target.conversationId} agentId={target.agentId} />}
    <ReadAloudProviderContext.Provider value={readAloudProvider}>{children}</ReadAloudProviderContext.Provider>
  </CallContext.Provider>;
}
