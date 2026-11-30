import { useEffect, useRef, useState } from 'react';
import { useDispatch } from 'react-redux';
import { attentionApi, useGetAttentionQuery, type AttentionItem, type AttentionPageArgs, type AttentionRange, type AttentionResult } from '../../api/endpoints/attention';

const NO_ITEMS: AttentionItem[] = [];

/** What a list shows while it has no live page: closing, or reopened after its cache expired. */
type Last = { key: string; data: AttentionResult };

/**
 * One live list. Continuation pages are added to its cache entry, so a changed
 * card is patched wherever it is loaded; a refetch starts over from page one.
 */
export function useAttentionPages({ chainId, instanceId, kind, since = 'all' }: Pick<AttentionPageArgs, 'chainId' | 'instanceId' | 'kind'> & { since?: AttentionRange }, active: boolean) {
  const args = { since, view: 'light', kind, chainId, instanceId } as const;
  const query = useGetAttentionQuery(args, { skip: !active, refetchOnMountOrArgChange: true });
  const data = query.currentData;
  const stamp = query.fulfilledTimeStamp;
  const dispatch = useDispatch<any>();
  const [paging, setPaging] = useState(false);
  const [failed, setFailed] = useState(false);
  const request = useRef(0);
  // Any change to the list fences a continuation page that is still loading.
  useEffect(() => {
    setFailed(false);
    setPaging(false);
    return () => { ++request.current; };
  }, [data, stamp, active, chainId, instanceId, kind, since]);

  const cursor = data?.nextCursor;
  const key = JSON.stringify(args);
  const last = useRef<Last | null>(null);
  if (data) last.current = { key, data };
  const shown = last.current?.key === key ? last.current.data : null;
  const loadMore = async () => {
    if (!data || !cursor || paging || query.isFetching) return;
    const revision = ++request.current;
    setPaging(true);
    setFailed(false);
    try {
      const page = await dispatch(attentionApi.endpoints.getAttention.initiate({ ...args, cursor, revision: data.revision }, { subscribe: false, forceRefetch: true })).unwrap();
      if (revision !== request.current) return;
      if (page.restartRequired) {
        await query.refetch().unwrap();
      } else if (page.nextCursor === cursor) {
        setFailed(true);
      } else {
        dispatch(attentionApi.util.updateQueryData('getAttention', args, (list) => {
          const loaded = new Map([...list.items, ...page.items].map((item) => [item.card_id, item]));
          list.items = [...loaded.values()];
          list.nextCursor = page.nextCursor;
          list.after = page.after;
        }));
      }
    } catch {
      if (revision === request.current) setFailed(true);
    } finally {
      if (revision === request.current) setPaging(false);
    }
  };
  return {
    items: shown?.items ?? NO_ITEMS, counts: data?.counts, version: data && { epoch: data.epoch, version: data.version }, countsAt: data?.readAt ?? 0,
    loaded: Boolean(shown), fulfilledAt: stamp ?? 0, pending: query.isFetching, error: query.isError,
    retry: query.refetch, next: cursor ? loadMore : undefined, paging, failed,
  };
}
