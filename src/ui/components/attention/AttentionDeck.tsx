import { useEffect, useState } from 'react';
import { useDispatch } from 'react-redux';
import { Button, Modal, ModalBody } from '@ui';
import { attentionApi } from '../../api/endpoints/attention';
import { attentionScheduler, type ActionScheduler } from '../../services/attention/actionScheduler';
import { hideKey } from './attentionModel';
import { AttentionList } from './AttentionList';
import { useAttentionPages } from './useAttentionPages';

export function AttentionDeck({ open, onClose, scheduler = attentionScheduler, nowMs }: {
  open: boolean;
  onClose: () => void;
  scheduler?: ActionScheduler;
  nowMs?: number;
}) {
  const [snoozed, setSnoozed] = useState(false);
  const dispatch = useDispatch<any>();
  const pages = useAttentionPages({ kind: snoozed ? 'snoozed' : undefined }, open);
  useEffect(() => { if (!open) setSnoozed(false); }, [open]);
  useEffect(() => {
    if (open && pages.counts && !pages.pending && !pages.error) {
      dispatch(attentionApi.util.upsertQueryData('getAttentionSummary', { since: 'all' }, { since: 'all', counts: pages.counts }));
    }
  }, [dispatch, open, pages.counts, pages.pending, pages.error]);

  useEffect(() => {
    if (open && !snoozed && pages.counts && !pages.pending && !pages.error && !pages.next &&
        pages.items.length === pages.counts.total + pages.counts.snoozed) {
      scheduler.prune(pages.items.map(hideKey));
    }
  }, [open, snoozed, pages.counts, pages.pending, pages.error, pages.next, pages.items, scheduler]);
  const items = pages.items.filter((item) => item.snoozed === snoozed);
  const next = pages.next && (snoozed || items.length < (pages.counts?.total ?? 0)) ? pages.next : undefined;
  return (
    <Modal open={open} title="Needs your attention" size="lg" onOpenChange={(nextOpen) => { if (!nextOpen) onClose(); }} data-debug-id="attention-deck">
      <ModalBody>
        <div className="mb-4 flex flex-wrap items-center gap-2" aria-label="Attention filters">
          <Button aria-pressed={!snoozed} data-debug-id="attention-filter-active" variant={!snoozed ? 'primary' : 'secondary'} onClick={() => setSnoozed(false)}>Needs you</Button>
          <Button aria-pressed={snoozed} data-debug-id="attention-filter-snoozed" variant={snoozed ? 'primary' : 'secondary'} onClick={() => setSnoozed(true)}>
            Snoozed{pages.counts?.snoozed ? ` (${pages.counts.snoozed})` : ''}
          </Button>
        </div>
        {pages.error && !items.length ?
          <div className="flex items-center gap-2" role="alert">
            <p>Could not load attention cards.</p>
            <Button data-debug-id="attention-retry" onClick={() => void pages.retry()}>Try again</Button>
          </div> :
          <AttentionList items={items} scheduler={scheduler} now={nowMs ?? Date.now()} onNavigate={onClose}
            next={next} paging={pages.paging || pages.pending} pageError={pages.failed}
            empty={pages.pending ? 'Loading attention cards…' : snoozed ? 'Nothing is snoozed.' : undefined} />}
      </ModalBody>
    </Modal>
  );
}

export default AttentionDeck;
