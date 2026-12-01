import { useState } from 'react';
import { Button } from '@ui';
import { useGetTicketPlacementQuery } from '../../api/endpoints/attention';
import { getRouteSearch } from '../../utils/appLocation';
import { PlacementRecovery } from '../attention/PlacementRecovery';

export function TicketPlacement({ chainId, taskId }: { chainId: string; taskId: string }) {
  const [open, setOpen] = useState(() => new URLSearchParams(getRouteSearch()).get('placement') === '1');
  const query = useGetTicketPlacementQuery({ chainId, taskId }, { skip: !open, refetchOnMountOrArgChange: true });
  const card = query.currentData;
  return (
    <section aria-label="Ticket placement" data-debug-id="ticket-placement">
      <Button size="sm" variant="ghost" data-debug-id="ticket-placement-toggle" aria-expanded={open} onClick={() => setOpen(!open)}>
        {open ? 'Hide placement recovery' : 'Check placement recovery'}
      </Button>
      {open && card ? <PlacementRecovery item={card} /> : null}
      {open && query.isError ? <div className="flex flex-wrap items-center gap-2" role="alert">
        <p>Could not check ticket placement.</p>
        <Button size="sm" data-debug-id="ticket-placement-retry" onClick={() => void query.refetch()}>Try again</Button>
      </div> : null}
      {open && !card && !query.isError ? <p role="status" className="text-sm text-muted">
        {query.isFetching ? 'Checking ticket placement…' : 'No placement issue needs repair.'}
      </p> : null}
    </section>
  );
}
