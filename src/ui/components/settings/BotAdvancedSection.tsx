import { Accordion, Alert, Button, Panel, Spinner, Table, Text } from '@ui';
import { useDispatch } from 'react-redux';
import type { BotView } from '../../api/endpoints/bots';
import { useGetBotDeliveriesQuery } from '../../api/endpoints/bots';
import { openAuxTab } from '../../store/auxPanesSlice';
import { buildRouteHash } from '../../utils/appLocation';
import { apiErrorText } from '../../api/cookieFetch';

export default function BotAdvancedSection({ bot, onOpenTerminal }: { bot: BotView; onOpenTerminal?: () => void }) {
  const dispatch = useDispatch();
  const deliveries = useGetBotDeliveriesQuery(20);
  const advanced = bot.advanced;
  function openTerminal() {
    const agentInstanceId = advanced.agent_instance_id;
    if (!agentInstanceId) return;
    dispatch(openAuxTab({ treeId: { kind: 'agent', agentInstanceId }, content: { type: 'agentPty', agentInstanceId }, title: 'Ninjy bot terminal' }));
    window.location.hash = buildRouteHash('/conversations/' + encodeURIComponent(agentInstanceId), '');
    onOpenTerminal?.();
  }
  const rows = deliveries.data?.deliveries ?? [];
  // Blank until the bot has been placed and started.
  const shown = (value: string) => value || 'Not assigned yet';
  // The Panel already draws the frame; drop the Accordion's own top/bottom rule.
  return <Panel padding="sm" className="min-w-0"><Accordion className="border-y-0">
    <Accordion.Item value="advanced" debugId="settings-bots-advanced-toggle" title={<Text as="span" role="title">Advanced</Text>}>
      <div className="space-y-3">
        <div data-debug-id="settings-bots-advanced-details" className="space-y-1 break-words">
          <Text role="body-sm">Machine: {shown(advanced.bridge_label)}</Text><Text role="body-sm">Provider: {shown(advanced.provider)}</Text><Text role="body-sm">Model: {shown(advanced.model)}</Text><Text role="body-sm">Runtime: {shown(advanced.runtime_status)}</Text>
        </div>
        <Button variant="secondary" type="button" data-debug-id="settings-bots-advanced-terminal-btn" disabled={!advanced.agent_instance_id} title={!advanced.agent_instance_id ? 'Your bot has not started yet.' : undefined} onClick={openTerminal}>Open terminal</Button>
        <Text as="h4" role="label">Recent deliveries</Text>
        {deliveries.isError ? <Alert tone="danger">{apiErrorText(deliveries.error, 'Could not load recent deliveries. Try again later.')}</Alert> : null}
        {deliveries.isLoading ? <div className="flex justify-center py-6"><Spinner /></div> : null}
        <div data-debug-id="settings-bots-advanced-deliveries">
          {rows.length ? <Table
            getRowKey={(delivery) => delivery.delivery_id}
            rows={rows}
            columns={[
              { key: 'state', header: 'State' },
              { key: 'round', header: 'Round' },
              { key: 'finish_reason', header: 'Finish reason' },
              { key: 'created_at', header: 'Time', render: (delivery) => formatTime(delivery.created_at) },
            ]}
          /> : !deliveries.isLoading && !deliveries.isError ? <Text role="body-sm" tone="muted">No deliveries yet.</Text> : null}
        </div>
      </div>
    </Accordion.Item>
  </Accordion></Panel>;
}

function formatTime(value: string): string {
  const time = new Date(value);
  return Number.isNaN(time.getTime()) ? value : time.toLocaleString();
}
