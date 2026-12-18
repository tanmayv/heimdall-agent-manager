// Remembered boundary_access decisions (docs/specs/sandboxed-agents.md §5.12):
//   GET  /api/v1/sandbox-access/decisions?project_id=&include_revoked=1
//        -> {decisions:[{decision_id, project_id, chain_id, scope, resource,
//            target_key, target_sealed, decision, created_at, revoked_at}]}
//   POST /api/v1/sandbox-access/decisions/{id}/revoke -> {revoked, decision, bridges_notified}
// target_sealed is vault text the hub cannot read; decrypt it on this device.
import { cookieJsonFetch, cookieMutation, customQueryError } from '../cookieFetch';
import { heimdallApi } from '../heimdallApi';

export type SandboxAccessDecision = {
  decisionId: string;
  projectId: string;
  chainId: string;
  scope: 'chain' | 'project';
  resource: string;
  targetKey: string;
  /** vault:v2 sealed target, or '' when the bridge had none. */
  targetSealed: string;
  decision: 'allow' | 'deny';
  createdAt: string;
  revokedAt: string;
};

export function normalizeSandboxAccessDecisions(raw: unknown): SandboxAccessDecision[] {
  const rows = Array.isArray((raw as any)?.decisions) ? (raw as any).decisions : [];
  return rows.flatMap((r: any): SandboxAccessDecision[] => {
    const decisionId = typeof r?.decision_id === 'string' ? r.decision_id : '';
    if (!decisionId) return [];
    const chainId = String(r?.chain_id ?? '');
    return [{
      decisionId,
      projectId: String(r?.project_id ?? ''),
      chainId,
      scope: r?.scope === 'chain' || (r?.scope !== 'project' && chainId) ? 'chain' : 'project',
      resource: String(r?.resource ?? ''),
      targetKey: String(r?.target_key ?? ''),
      // Never surface plaintext that slipped through: only sealed text passes.
      targetSealed: typeof r?.target_sealed === 'string' && r.target_sealed.startsWith('vault:v2:') ? r.target_sealed : '',
      decision: r?.decision === 'allow' ? 'allow' : 'deny',
      createdAt: String(r?.created_at ?? ''),
      revokedAt: String(r?.revoked_at ?? ''),
    }];
  });
}

const tag = (projectId: string) => ({ type: 'Projects' as const, id: `${projectId}:sandbox-access` });

export const sandboxAccessApi = heimdallApi.injectEndpoints({
  endpoints: (build) => ({
    listSandboxAccessDecisions: build.query<SandboxAccessDecision[], { projectId: string; includeRevoked?: boolean }>({
      queryFn: async ({ projectId, includeRevoked }) => {
        try {
          const qs = `project_id=${encodeURIComponent(projectId)}${includeRevoked ? '&include_revoked=1' : ''}`;
          return { data: normalizeSandboxAccessDecisions(await cookieJsonFetch(`/sandbox-access/decisions?${qs}`)) };
        } catch (error) {
          return { error: customQueryError(error) as any };
        }
      },
      providesTags: (_r, _e, { projectId }) => [tag(projectId)],
    }),
    revokeSandboxAccessDecision: build.mutation<{ revoked: boolean }, { decisionId: string; projectId: string }>({
      queryFn: async ({ decisionId }) => {
        try {
          const raw = await cookieMutation(`/sandbox-access/decisions/${encodeURIComponent(decisionId)}/revoke`, 'POST', {});
          return { data: { revoked: Boolean(raw?.revoked ?? true) } };
        } catch (error) {
          return { error: customQueryError(error) as any };
        }
      },
      invalidatesTags: (_r, _e, { projectId }) => [tag(projectId)],
    }),
  }),
});

export const { useListSandboxAccessDecisionsQuery, useRevokeSandboxAccessDecisionMutation } = sandboxAccessApi;
