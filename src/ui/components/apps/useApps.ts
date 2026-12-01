import { useCallback, useEffect, useMemo, useState } from 'react';
import { useDispatch } from 'react-redux';
import { appChangedTags } from '../../api/endpoints/apps';
import { useListBridgesQuery } from '../../api/endpoints/bridgeSupport';
import { useFetchExperimentsQuery } from '../../api/endpoints/settings';
import { apiErrorText } from '../../api/cookieFetch';
import { heimdallApi } from '../../api/heimdallApi';
import { showToast } from '../../store/toastSlice';
import { bridgeIdOf, bridgeIsOnline, bridgeLabel } from '../../utils/bridgeLaunchOptions';
import { resolveAppsAccess, type AppsAccess } from './appsExperiment';

export function useAppsAccess(): AppsAccess {
  const { data, isError } = useFetchExperimentsQuery();
  return useMemo(() => resolveAppsAccess(data?.flags, isError), [data?.flags, isError]);
}

export interface Machine { id: string; name: string; online: boolean }

/** The owner's machines. Before they are loaded none is called offline. */
export function useMachines() {
  const { data } = useListBridgesQuery();
  return useMemo(() => {
    const rows: any[] = Array.isArray(data?.bridges) ? data.bridges : [];
    const machines: Machine[] = rows.filter((b) => !b.revoked_at).map((b) => ({ id: bridgeIdOf(b), name: bridgeLabel(b), online: bridgeIsOnline(b) }));
    const byId = new Map(machines.map((m) => [m.id, m]));
    return {
      machines,
      nameOf: (id: string) => byId.get(id)?.name ?? (data ? 'a removed machine' : id),
      isOnline: (id: string) => (data ? Boolean(byId.get(id)?.online) : true),
    };
  }, [data]);
}

/** The current time, for "3 min ago". */
export function useNow(everyMs = 30_000): number {
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    const timer = setInterval(() => setNow(Date.now()), everyMs);
    return () => clearInterval(timer);
  }, [everyMs]);
  return now;
}

export type ActResult<T> = { ok: true; value: T } | { ok: false; message: string };

/**
 * Runs an action, then reads the app (every app, without an id) again, also after a failure. The answer goes to the caller
 * only. `busy` names the action under way.
 */
export function useAppAction(appId: string) {
  const dispatch = useDispatch();
  const [busy, setBusy] = useState('');
  const act = useCallback(async <T,>(name: string, run: () => Promise<T>, done?: string): Promise<ActResult<T>> => {
    setBusy(name);
    try {
      const value = await run();
      if (done) dispatch(showToast({ kind: 'success', title: done }));
      return { ok: true, value };
    } catch (error) {
      return { ok: false, message: apiErrorText(error) };
    } finally {
      dispatch(heimdallApi.util.invalidateTags(appId ? appChangedTags(appId) : ['App']));
      setBusy('');
    }
  }, [appId, dispatch]);
  /** `act`, with a failure as a toast. */
  const actOrToast = useCallback(async <T,>(name: string, run: () => Promise<T>, done?: string): Promise<T | undefined> => {
    const result = await act(name, run, done);
    if (result.ok) return result.value;
    dispatch(showToast({ kind: 'error', title: 'That did not work', message: (result as { message: string }).message }));
    return undefined;
  }, [act, dispatch]);
  return { busy, act, actOrToast };
}

export function useToast() {
  const dispatch = useDispatch();
  return useCallback((title: string, message?: string, kind: 'success' | 'info' | 'error' = 'info') => { dispatch(showToast({ kind, title, message })); }, [dispatch]);
}
