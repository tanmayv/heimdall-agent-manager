// Opening a recalled message where it was said: its agent's conversation pane,
// scrolled to and highlighting the message (the `?msg=` deep link).
import { chatEndpoints } from '../../api/endpoints/chats';
import { getRoutePathname, getRouteSearch, navigateTo } from '../../utils/appLocation';
import { buildConversationHash, parseConversationIdsFromRoute } from '../../utils/conversationUrl';

/**
 * The hash that opens `messageId` in the pane of `instanceId`. When that pane is
 * already open, the other open panes stay and it takes focus; otherwise it opens
 * on its own.
 */
export function recalledMessageHash(instanceId: string, messageId: string, pathname: string, search: string): string {
  const open = parseConversationIdsFromRoute(pathname, search).ids;
  const ids = open.includes(instanceId) ? open : [instanceId];
  return buildConversationHash(ids, { focusedId: instanceId, extraSearch: { msg: messageId } });
}

/** The agent instance whose pane shows a conversation, or '' when none does. */
export async function recalledMessageInstance(dispatch: (action: any) => any, conversationId: string): Promise<string> {
  const sub = dispatch(chatEndpoints.endpoints.fetchConversation.initiate({ conversationId }, { subscribe: false }));
  const { conversation } = await sub.unwrap();
  return String(conversation?.agent_instance_id || conversation?.agentInstanceId || '');
}

/** Navigate to a recalled message. False when its conversation has no pane to open. */
export async function openRecalledMessage(dispatch: (action: any) => any, conversationId: string, messageId: string): Promise<boolean> {
  if (!conversationId || !messageId) return false;
  let instanceId = '';
  try {
    instanceId = await recalledMessageInstance(dispatch, conversationId);
  } catch {
    return false;
  }
  if (!instanceId) return false;
  navigateTo(recalledMessageHash(instanceId, messageId, getRoutePathname(), getRouteSearch()));
  return true;
}
