import { useEffect, useMemo, useRef, useState } from 'react';
import { shallowEqual, useDispatch, useSelector } from 'react-redux';
import type { ThunkDispatch, UnknownAction } from '@reduxjs/toolkit';
import { tasksApi } from '../../api/endpoints/tasks';
import { isTerminalQueryError } from '../../api/cookieFetch';
import type { ChainDelivery, DeliveryTask, TaskDelivery } from '../../api/workDelivery';
import { usePaneVisible } from '../workbench/paneVisibility';

const convergenceMs = 3000;
type DeliveryDispatch = ThunkDispatch<unknown, unknown, UnknownAction>;

function needsObservation(task: DeliveryTask) {
  const unresolved = task.bucket && task.bucket !== 'landed' && task.bucket !== 'no_work';
  const refs = task.refs || [];
  return Boolean(unresolved && (!refs.length || refs.some((ref) =>
    !ref.offline && ref.provider === 'git' && ref.destination_ref &&
    ref.bucket !== 'landed' && ref.bucket !== 'no_work')));
}

function needsRefresh(data?: ChainDelivery | TaskDelivery) {
  if (!data) return true;
  return ('task' in data ? [data.task] : data.items || []).some(needsObservation);
}

function deliveryPage(scope: 'chain' | 'task', id: string, cursor?: string, chainId?: string) {
  if (scope === 'chain') {
    const args = { chainId: id, ...(cursor ? { cursor } : {}) };
    return {
      select: tasksApi.endpoints.fetchChainDelivery.select(args),
      start: (dispatch: DeliveryDispatch) => dispatch(tasksApi.endpoints.fetchChainDelivery.initiate(args, { forceRefetch: true })),
    };
  }
  const args = { taskId: id, chainId, ...(cursor ? { cursor } : {}) };
  return {
    select: tasksApi.endpoints.fetchTaskDelivery.select(args),
    start: (dispatch: DeliveryDispatch) => dispatch(tasksApi.endpoints.fetchTaskDelivery.initiate(args, { forceRefetch: true })),
  };
}

type Subscription = ReturnType<ReturnType<typeof deliveryPage>['start']>;

/** Keep every loaded page subscribed, so events and convergence refresh its rows too.
 * RTK owns one polling timer/request per cache key, shared by all visible consumers.
 */
export function useDeliveryPages(scope: 'chain', id: string, enabled?: boolean, chainId?: string): ReturnType<typeof usePages<ChainDelivery>>;
export function useDeliveryPages(scope: 'task', id: string, enabled?: boolean, chainId?: string): ReturnType<typeof usePages<TaskDelivery>>;
export function useDeliveryPages(scope: 'chain' | 'task', id: string, enabled = true, chainId?: string) {
  return usePages<ChainDelivery | TaskDelivery>(scope, id, enabled, chainId);
}

function usePages<T extends ChainDelivery | TaskDelivery>(scope: 'chain' | 'task', id: string, enabled = true, chainId?: string) {
  const dispatch = useDispatch<DeliveryDispatch>();
  const visible = usePaneVisible();
  const [online, setOnline] = useState(() => typeof window === 'undefined' || window.navigator.onLine !== false);
  const [pagination, setPagination] = useState<{ id: string; cursors: string[] }>({ id, cursors: [] });
  const cursors = pagination.id === id ? pagination.cursors : [];
  const cursorKey = JSON.stringify(cursors);
  const resources = useMemo(() => [deliveryPage(scope, id, undefined, chainId), ...cursors.map((cursor) => deliveryPage(scope, id, cursor, chainId))],
    [scope, id, chainId, cursorKey]);
  const queries = useSelector((state: Parameters<typeof resources[0]['select']>[0]) =>
    resources.map((resource) => resource.select(state)), shallowEqual);
  const subscriptions = useRef<Subscription[]>([]);
  const active = enabled && visible && online && Boolean(id);

  useEffect(() => {
    const changed = () => setOnline(window.navigator.onLine !== false);
    window.addEventListener('online', changed);
    window.addEventListener('offline', changed);
    return () => {
      window.removeEventListener('online', changed);
      window.removeEventListener('offline', changed);
    };
  }, []);

  useEffect(() => {
    if (!active) return;
    const focused = () => {
      if (document.visibilityState !== 'hidden') subscriptions.current.forEach((request) => void request.refetch());
    };
    window.addEventListener('focus', focused);
    return () => {
      window.removeEventListener('focus', focused);
      subscriptions.current.forEach((request) => request.unsubscribe());
      subscriptions.current = [];
    };
  }, [active, scope, id, chainId]);

  useEffect(() => {
    if (!active) return;
    for (let i = 0; i < resources.length; i++) {
      // resetApiState (vault/account change) removes even active cache entries.
      if (!subscriptions.current[i] || queries[i]?.isUninitialized) {
        subscriptions.current[i]?.unsubscribe();
        subscriptions.current[i] = resources[i].start(dispatch);
      }
    }
  }, [active, dispatch, resources, queries]);

  useEffect(() => {
    subscriptions.current.forEach((request, i) => request.updateSubscriptionOptions({
      pollingInterval: !isTerminalQueryError(queries[i]?.error) && needsRefresh(queries[i]?.data) ? convergenceMs : 0,
      skipPollingIfUnfocused: true,
    }));
  }, [active, queries]);

  const data = queries[0]?.data as T | undefined;
  const pages = queries.slice(1).flatMap((query) => query.data ? [query.data as T] : []);
  const latest = queries.at(-1);
  const nextRequest = { isFetching: latest?.status === 'pending', isError: latest?.isError || false };
  return {
    data, pages,
    isError: queries[0]?.isError || false,
    isFetching: queries.some((query) => query.status === 'pending'),
    nextRequest,
    more(cursor: string) {
      const index = cursors.indexOf(cursor);
      if (index >= 0) void subscriptions.current[index + 1]?.refetch();
      else setPagination({ id, cursors: [...cursors, cursor] });
    },
    refetch() { subscriptions.current.forEach((request) => void request.refetch()); },
  };
}
