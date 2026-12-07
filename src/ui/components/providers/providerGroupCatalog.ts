/**
 * providerGroupCatalog — the providers and models a Provider Group (REQ-PG-6) may
 * name: every provider profile any of the user's bridges reports, with the models
 * any bridge discovered for it. Used by the group editor in Settings › Provider groups.
 */
import { useEffect, useState } from 'react';
import { providerSetupApi } from './providerSetupApi';

const bridgeKey = (bridge: any) => String(bridge?.bridge_id || bridge?.id || '');

/** One provider profile seen on any bridge, with the models any bridge reported for it. */
export interface ProviderGroupCatalogOption {
  /** `<provider>` or `<provider>\u0000<profile>` (the Select value). */
  key: string;
  provider: string;
  /** '' for the provider's default profile. */
  profile: string;
  label: string;
  models: string[];
}

export function catalogKey(provider: string, profile: string): string {
  return profile && profile !== provider ? `${provider}\u0000${profile}` : provider;
}

/** Merges the bridges' provider status rows into one choice list (retired rows left out). */
export function providerGroupCatalog(rowsPerBridge: any[][]): ProviderGroupCatalogOption[] {
  const out = new Map<string, ProviderGroupCatalogOption>();
  for (const rows of rowsPerBridge) {
    for (const row of rows || []) {
      if (!row?.provider || (row.catalog_state && row.catalog_state !== 'active')) continue;
      const provider = String(row.provider);
      const profileId = String(row.profile_id || provider);
      const profile = profileId === provider ? '' : profileId;
      const key = catalogKey(provider, profile);
      const name = String(row.display_name || provider);
      const option = out.get(key) || {
        key, provider, profile,
        label: profile ? `${name} (${profile.startsWith(provider + '-') ? profile.slice(provider.length + 1) : profile})` : name,
        models: [],
      };
      for (const m of Array.isArray(row.models) ? row.models : []) {
        const id = String(m?.model_id || '');
        if (id && (!m?.state || m.state === 'active') && !option.models.includes(id)) option.models.push(id);
      }
      out.set(key, option);
    }
  }
  return [...out.values()].sort((a, b) => a.label.localeCompare(b.label));
}

/** Loads the catalog from every bridge's provider status (once per bridge set). */
export function useProviderGroupCatalog(bridges: any[], enabled: boolean) {
  const ids = bridges.map(bridgeKey).filter(Boolean).join(',');
  const [state, setState] = useState<{ options: ProviderGroupCatalogOption[]; loading: boolean }>({ options: [], loading: false });
  useEffect(() => {
    if (!enabled || !ids) return;
    let cancelled = false;
    setState((s) => ({ ...s, loading: true }));
    void Promise.all(ids.split(',').map((id) => providerSetupApi.get(id, true).then((r) => r.providers as any[]).catch(() => [])))
      .then((rows) => { if (!cancelled) setState({ options: providerGroupCatalog(rows), loading: false }); });
    return () => { cancelled = true; };
  }, [ids, enabled]);
  return state;
}
