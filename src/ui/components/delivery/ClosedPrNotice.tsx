import React from 'react';
import { useGetTaskDeliveryViewQuery } from '../../api/endpoints/delivery';
import { closedPrWarning } from './deliveryModel';

/**
 * One line for a review card: the task's PR was closed without merging, so
 * approving will not land its work (the hub holds the merge until Retry merge).
 * Renders nothing otherwise.
 */
export function ClosedPrNotice({ taskId, debugId }: { taskId: string; debugId: string }) {
  const view = useGetTaskDeliveryViewQuery({ taskId });
  const warning = closedPrWarning(view.data?.row);
  if (!warning) return null;
  return <p role="status" data-card-text data-debug-id={debugId} className="select-text text-sm text-warning">{warning}</p>;
}
