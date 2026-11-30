import { useEffect, useMemo, useRef, useState } from 'react';
import { useDispatch } from 'react-redux';
import { attentionApi, useGetAttentionQuery, type AttentionPageArgs, type AttentionRange, type AttentionResult } from '../../api/endpoints/attention';

const NO_PAGES: AttentionResult[] = [];

type Continuation = { first: AttentionResult; stamp: number | undefined; pages: AttentionResult[] };

/** The first page is the live subscription. A fresh page one fences old continuation pages. */
export function useAttentionPages({ chainId, instanceId, kind, since = 'all' }: Pick<AttentionPageArgs, 'chainId' | 'instanceId' | 'kind'> & { since?: AttentionRange }, active: boolean) {
  const args = { since, view: 'light', kind, chainId, instanceId } as const;
  const firstQuery = useGetAttentionQuery(args, { skip: !active, refetchOnMountOrArgChange: true });
  const first = firstQuery.currentData;
  const stamp = firstQuery.fulfilledTimeStamp;
  const dispatch = useDispatch<any>();
  const [continuation, setContinuation] = useState<Continuation>();
  const [paging, setPaging] = useState(false);
  const [failed, setFailed] = useState(false);
  const request = useRef(0);
  useEffect(() => {
    setContinuation(undefined);
    setFailed(false);
    setPaging(false);
    return () => { ++request.current; };
  }, [first, stamp, active, chainId, instanceId, kind, since]);

  const pages = first && continuation?.first === first && continuation.stamp === stamp ? continuation.pages : NO_PAGES;
  const cursor = (pages.at(-1) ?? first)?.nextCursor;
  const loadMore = async () => {
    if (!first || !cursor || paging || firstQuery.isFetching) return;
    const revision = ++request.current;
    setPaging(true);
    setFailed(false);
    try {
      const page = await dispatch(attentionApi.endpoints.getAttention.initiate({ ...args, cursor }, { subscribe: false, forceRefetch: true })).unwrap();
      if (revision !== request.current) return;
      if (page.restartRequired) {
        setContinuation(undefined);
        await firstQuery.refetch().unwrap();
      } else if (page.nextCursor === cursor || pages.some((prior) => prior.nextCursor === page.nextCursor && page.nextCursor)) {
        setFailed(true);
      } else {
        setContinuation({ first, stamp, pages: [...pages, page] });
      }
    } catch {
      if (revision === request.current) setFailed(true);
    } finally {
      if (revision === request.current) setPaging(false);
    }
  };
  const items = useMemo(() => first ? [...new Map([first, ...pages].flatMap((page) => page.items).map((item) => [item.card_id, item])).values()] : [], [first, pages]);
  return {
    items, counts: first?.counts, loaded: Boolean(first), fulfilledAt: stamp ?? 0, pending: firstQuery.isFetching, error: firstQuery.isError,
    retry: firstQuery.refetch, next: cursor ? loadMore : undefined, paging, failed,
  };
}
