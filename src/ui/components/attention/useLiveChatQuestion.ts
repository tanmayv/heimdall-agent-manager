import { useEffect, useMemo, useState, useSyncExternalStore } from 'react';
import { conversationOptionsRevision, subscribeConversationOptions } from '../../api/conversationMessageEvents';
import type { VaultKeyring } from '../../utils/vaultKeyring';
import { decryptQuestionGroup, parseQuestionGroup, type QuestionGroup } from '../chat/multiQuestion';
import { messageOptionsEligible, visibleMessageOptions, type ChatMessage } from '../chat/types';

/** Match the latest question's actual in-chat controls, not the card's cached options. */
export function useLiveChatQuestion(conversationId: string, messages: ChatMessage[], key: VaultKeyring | null): string | undefined {
  const revision = useSyncExternalStore(subscribeConversationOptions, () => conversationOptionsRevision(conversationId), () => 0);
  const source = messages.find((message) => !message.isUser && messageOptionsEligible(message, revision));
  const group = useMemo(() => source?.messageType === 'multi_question' ? parseQuestionGroup(source.metadata) : null, [source?.messageType, source?.metadata]);
  const [ready, setReady] = useState<{ group: QuestionGroup; key: VaultKeyring }>();
  useEffect(() => {
    if (!group || !key) return;
    let active = true;
    void decryptQuestionGroup(group, key).then(() => {
      if (active) setReady({ group, key });
    }).catch(() => { if (active) setReady(undefined); });
    return () => { active = false; };
  }, [group, key]);
  if (!source) return undefined;
  if (visibleMessageOptions(source, Boolean(key)).length > 0 || (group && ready?.group === group && ready.key === key)) return source.messageId;
  return undefined;
}
