// Provider extension permission cards. Changes arrive through the user WS;
// AgentBlockers invalidation refreshes the in-memory blocker snapshot.
import { cookieJsonFetch, cookieMutation, customQueryError } from '../cookieFetch';
import { heimdallApi } from '../heimdallApi';
import { sealBridgeOp } from '../sealedOp';
import { decryptVaultText, getActiveVaultKey } from '../../utils/vaultContent';
import {
  normalizeBlockersSnapshot,
  type AgentBlockersSnapshot,
  type BlockerDecision,
  type BlockerScope,
} from '../../components/extension/blockersModel';

function instancePath(instanceId: string, leaf: string): string {
  return `/agent-instances/${encodeURIComponent(instanceId)}/${leaf}`;
}

/**
 * Seals a permission decision for the bridge the agent instance runs on. A
 * boundary_access answer also seals its scope (once|chain|project, §5.12) so the
 * bridge reads the remembered scope from the user's device, not from the hub.
 */
export interface BoundarySealInput { resource: string; targetSealed: string }

/**
 * A boundary_access answer also seals the resource and the target exactly as
 * this device decrypted (and showed) it: the bridge honours an allow only when
 * they equal the request it raised, so a hub cannot swap the card's target.
 */
export async function sealPermissionDecision(instanceId: string, blockerId: string, decision: BlockerDecision, message: string, scope?: BlockerScope, boundary?: BoundarySealInput): Promise<string> {
  const instance: any = await cookieJsonFetch(`/agent-instances/${encodeURIComponent(instanceId)}`);
  const bridgeId = String(instance?.bridge_id || instance?.instance?.bridge_id || '');
  const params: Record<string, string> = { agent_instance_id: instanceId, decision, message };
  if (scope) params.scope = scope;
  if (boundary?.resource) {
    params.resource = boundary.resource;
    const key = getActiveVaultKey();
    const target = boundary.targetSealed && key ? await decryptVaultText(boundary.targetSealed, key).catch(() => '') : '';
    if (!target || target.includes('vault:v2:')) {
      if (decision === 'allow') throw new Error('Unlock the vault to approve: the target must be shown before it can be allowed.');
    } else {
      params.target = target;
    }
  }
  return sealBridgeOp(bridgeId, 'permission_decision', blockerId, params);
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
      { instanceId: string; blockerId: string; decision: BlockerDecision; message?: string; keepalive?: boolean; scope?: BlockerScope; boundary?: BoundarySealInput }
    >({
      queryFn: async ({ instanceId, blockerId, decision, message, keepalive, scope, boundary }) => {
        try {
          const body: Record<string, string> = message ? { decision, message } : { decision };
          if (scope) body.scope = scope;
          // An allow is sealed on this device for the agent's bridge, which refuses an
          // unsealed one. A deny (the fail-safe answer) is sealed when it can be, but a
          // keepalive deny on page exit goes out at once.
          if (decision === 'allow' || !keepalive) {
            try {
              body.sealed_op = await sealPermissionDecision(instanceId, blockerId, decision, message ?? '', scope, boundary);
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
