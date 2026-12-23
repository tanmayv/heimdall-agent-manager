import { createApi, fakeBaseQuery, setupListeners } from '@reduxjs/toolkit/query/react';

export const HEIMDALL_TAG_TYPES = [
  'planLimitReached',
  'Bot',
  'TaskLog',
  'Task',
  'Delivery',
  'TaskComments',
  'ChainTasks',
  'ChainTaskDetail',
  'Chain',
  'ChainList',
  'Chat',
  // ACP batch Send now state per conversation (GET /chats/{cid}/send-now).
  'SendNow',
  'GuideChat',
  'CoordinatorChat',
  'ConversationSummaries',
  'Agents',
  'AgentTemplate',
  'AgentInstances',
  'Memory',
  // Skills catalog: list, detail, revisions and installs (endpoints/skills.ts).
  'Skill',
  'Project',
  'Projects',
  'Workspace',
  'WorkspaceDiff',
  'Artifact',
  'ArtifactContent',
  'ArtifactVersions',
  'ArtifactAnnotations',
  'Preferences',
  'Attention',
  'BridgeSupport',
  'ChainFleets',
  'ChainMembers',
  'Bridges',
  'BridgeProviders',
  'BridgeFleetSettings',
  'BridgeFleetApplication',
  'ProjectBridgePaths',
  // Provider extension (ham.ext.v1): timeline events/rollups and the in-memory agent
  // blockers (permission cards), per instance id.
  'AgentBlockers',
  // Project Directory Browser: project-scoped FS listings, keyed by (project, bridge, path).
  'ProjectFs',
  // VCS Integration: project-scoped VCS capabilities/status/changed-files/diff,
  // keyed by (project, bridge[, file]).
  'ProjectVcs',
  'InstanceFs',
  // UI-14: cookie-auth sidebar data owned by the live shell.
  'SidebarConversations',
  'SidebarProjects',
  // The /agents/live project->chain->agent tree. Separate from SidebarConversations so
  // message/read events (which change only conversation rows) never reload it.
  'AgentsLive',
  // GET /agent-instances/{id}/reconfigurations, invalidated by
  // agent_instance_reconfiguration events instead of every instance status blip.
  'InstanceReconfigurations',
  // Per-run workflow views and per-(task, attempt, kind) facets.
  'WorkflowRuns',
  'TaskFacet',
  'Actions',
  'Action',
  'Cards',
  'Card',
  'BridgeFigWorkspaces',
  'WorkflowDefinitions',
  'ShellSessions',
  'ShellSession',
  'Experiments',
  'LspServerConfigs',
  'Issue',
  'IssueComments',
  'TaskChainFleets',
  'ChainTokenUsage',
  // One ticket's token usage (REQ-TTU-5); id is the task id.
  'TaskTokenUsage',
  // Apps & Scripts: id is the app, or LIST for the list and app pages.
  'App',
  // Provider Groups (REQ-PG-6): id is the group, or LIST. ProviderGroupPreview is a
  // bridge's resolve-preview (id = '<group>@<bridge>'); cooldowns and launches move it.
  'ProviderGroups',
  'ProviderGroupPreview',
] as const;

type QueryError = {
  status: string;
  error: string;
};

function queryError(error: any): QueryError & { message: string } {
  return {
    status: 'CUSTOM_ERROR',
    error: String(error?.message || error || 'Request failed'),
    message: String(error?.message || error || 'Request failed'),
    // The wire error, when the request failed with one (daemonApi requestJson), so a
    // caller can branch on e.g. 409 version_conflict without parsing the message.
    ...(typeof error?.status === 'number' ? { httpStatus: error.status } : {}),
    ...(error?.code ? { code: String(error.code) } : {}),
    ...(error?.details !== undefined ? { details: error.details } : {}),
  } as any;
}

function hasOwn(value: any, key: string): boolean {
  return Boolean(value && typeof value === 'object' && Object.prototype.hasOwnProperty.call(value, key));
}

function sessionWithRequestOverrides(session: any, arg: any) {
  if (!arg || typeof arg !== 'object') return session || {};
  const next = { ...(session || {}) };
  if (hasOwn(arg, 'daemonUrl')) next.daemonUrl = arg.daemonUrl;
  if (hasOwn(arg, 'clientToken')) next.clientToken = arg.clientToken;
  if (hasOwn(arg, 'clientInstanceId')) next.clientInstanceId = arg.clientInstanceId;
  return next;
}

export function withSessionQuery<Arg, Result>(
  run: (arg: Arg, context: { state: any; session: any }) => Promise<Result>,
) {
  return async (arg: Arg, api: { getState: () => unknown }) => {
    const state = api.getState() as any;
    const session = sessionWithRequestOverrides(state?.chat?.session || {}, arg);
    try {
      return { data: await run(arg, { state, session }) };
    } catch (error: any) {
      return { error: queryError(error) };
    }
  };
}

export const heimdallApi = createApi({
  reducerPath: 'heimdallApi',
  baseQuery: fakeBaseQuery<QueryError>(),
  tagTypes: [...HEIMDALL_TAG_TYPES],
  keepUnusedDataFor: 30,
  refetchOnReconnect: true,
  endpoints: () => ({}),
});

// The app store's dispatch, for modules outside React that read through the RTK
// cache (e.g. readBridgeRows). Bound here rather than imported from store/store.ts,
// which imports the endpoint modules and would make the import circular.
let appDispatch: ((action: any) => any) | null = null;

/** The app store's dispatch, or null before the store exists (tests, demos). */
export function heimdallApiDispatch(): ((action: any) => any) | null {
  return appDispatch;
}

export function setupHeimdallApiListeners(dispatch: Parameters<typeof setupListeners>[0]) {
  appDispatch = dispatch as (action: any) => any;
  setupListeners(dispatch);
}
