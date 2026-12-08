// Provider extension permission cards. Changes arrive through the user WS;
// AgentBlockers invalidation refreshes the in-memory blocker snapshot.
import { cookieJsonFetch, cookieMutation, customQueryError } from '../cookieFetch';
import { heimdallApi } from '../heimdallApi';
import { sealBridgeOp } from '../sealedOp';
import {
  normalizeBlockersSnapshot,
  type AgentBlockersSnapshot,
  type BlockerDecision,
} from '../../components/extension/blockersModel';

function instancePath(instanceId: string, leaf: string): string {
  return `/agent-instances/${encodeURIComponent(instanceId)}/${leaf}`;
}

/** Seals a permission decision for the bridge the agent instance runs on. */
export async function sealPermissionDecision(instanceId: string, blockerId: string, decision: BlockerDecision, message: string): Promise<string> {
  const instance: any = await cookieJsonFetch(`/agent-instances/${encodeURIComponent(instanceId)}`);
  const bridgeId = String(instance?.bridge_id || instance?.instance?.bridge_id || '');
  return sealBridgeOp(bridgeId, 'permission_decision', blockerId, { agent_instance_id: instanceId, decision, message });
}

export const extensionApi = heimdallApi.injectEndpoints({
  endpoints: (build) => ({
    getAgentBlockers: build.query<AgentBlockersSnapshot, string>({
      queryFn: async (instanceId) => {
        try {
          const raw = await cookieJsonFetch(instancePath(instanceId, 'blockers'));
          return { data: normalizeBlockersSnapshot(raw, instanceId) };
        } catch (error) {
          return { error: customQueryError(error) as any };
        }
      },
      providesTags: (_r, _e, instanceId) => [{ type: 'AgentBlockers' as const, id: instanceId }],
    }),
    resolveAgentBlocker: build.mutation<
      { resolved: boolean; delivered: boolean },
      { instanceId: string; blockerId: string; decision: BlockerDecision; message?: string; keepalive?: boolean }
    >({
      queryFn: async ({ instanceId, blockerId, decision, message, keepalive }) => {
        try {
          const body: Record<string, string> = message ? { decision, message } : { decision };
          // An allow is sealed on this device for the agent's bridge, which refuses an
          // unsealed one. A deny (the fail-safe answer) is sealed when it can be, but a
          // keepalive deny on page exit goes out at once.
          if (decision === 'allow' || !keepalive) {
            try {
              body.sealed_op = await sealPermissionDecision(instanceId, blockerId, decision, message ?? '');
            } catch (error) {
              if (decision === 'allow') throw error;
            }
          }
          const raw = await cookieMutation(
            `${instancePath(instanceId, 'blockers')}/${encodeURIComponent(blockerId)}/resolve`,
            'POST',
            body,
            { keepalive },
          );
          return { data: { resolved: Boolean(raw?.resolved ?? true), delivered: Boolean(raw?.delivered) } };
        } catch (error) {
          return { error: customQueryError(error) as any };
        }
      },
      // The bridge's next snapshot (agent_blockers_changed) drops the blocker; the
      // card hides it locally until then.
    }),
  }),
});

export const {
  useGetAgentBlockersQuery,
  useResolveAgentBlockerMutation,
} = extensionApi;
