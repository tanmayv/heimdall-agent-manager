import { heimdallApi } from '../heimdallApi';
import { cookieJsonFetch, cookieMutation, apiErrorText } from '../cookieFetch';
/** The provider and model last used on one machine. */
export type LaunchRuntime = { bridge_id: string; provider: string; provider_profile: string; model: string; provider_group_id: string; provider_group_strategy: string };
export type ConversationLaunchPreferences = { agent_id: string; project_id: string; bridge_id: string; favorite_agent_ids: string[]; pinned_agent_ids: string[]; /** Newest first, one per machine; absent on older hubs. */ runtimes?: LaunchRuntime[] | null };
const tag = { type: 'Preferences' as const, id: 'CONVERSATION_LAUNCH' };
export const conversationLaunchApi = heimdallApi.injectEndpoints({ endpoints: build => ({
  getConversationLaunchPreferences: build.query<ConversationLaunchPreferences, void>({
    queryFn: async () => { try { return { data: await cookieJsonFetch('/me/conversation-launch') }; } catch (e) { return { error: { status: 'CUSTOM_ERROR', error: apiErrorText(e) } }; } },
    providesTags: [tag],
  }),
  saveConversationLaunchSelection: build.mutation<ConversationLaunchPreferences, { field: 'agent_id' | 'project_id' | 'bridge_id'; value: string }>({
    queryFn: async ({ field, value }) => { try { return { data: await cookieMutation('/me/conversation-launch', 'PATCH', { [field]: value }) }; } catch (e) { return { error: { status: 'CUSTOM_ERROR', error: apiErrorText(e) } }; } },
    invalidatesTags: [tag],
  }),
  saveLaunchRuntime: build.mutation<ConversationLaunchPreferences, LaunchRuntime>({
    queryFn: async (runtime) => { try { return { data: await cookieMutation('/me/conversation-launch', 'PATCH', { runtime }) }; } catch (e) { return { error: { status: 'CUSTOM_ERROR', error: apiErrorText(e) } }; } },
    invalidatesTags: [tag],
  }),
  setAgentFavorite: build.mutation<ConversationLaunchPreferences, { agentId: string; favorite: boolean }>({
    queryFn: async ({ agentId, favorite }) => { try { return { data: await cookieMutation(`/agents/${encodeURIComponent(agentId)}/favorite`, 'PUT', { favorite }) }; } catch (e) { return { error: { status: 'CUSTOM_ERROR', error: apiErrorText(e) } }; } },
    invalidatesTags: [tag],
  }),
}) });
export const { useGetConversationLaunchPreferencesQuery, useSaveConversationLaunchSelectionMutation, useSaveLaunchRuntimeMutation, useSetAgentFavoriteMutation } = conversationLaunchApi;
