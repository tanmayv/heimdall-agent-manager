import { useState, useSyncExternalStore } from 'react';
import { Button, IconButton, Panel, Text } from '@ui';
import { useCreateArtifactMutation } from '../../api/endpoints/artifacts';
import { downloadVoiceDebugReport, uploadVoiceDebugReport } from '../../services/voice/debugExport';
import type { VoiceDebugReport } from '../../services/voice/debugReport';
import { getActiveVaultKey } from '../../utils/vaultContent';
import { useCallManager } from './CallProvider';

const noSubscription = () => () => {};

function ReportContents({ report, refresh, close }: {
  report: VoiceDebugReport; refresh?: () => void; close: () => void;
}) {
  const [upload] = useCreateArtifactMutation();
  const [result, setResult] = useState('');
  const [uploading, setUploading] = useState(false);
  return <>
    <div className="flex items-start justify-between gap-2">
      <Text as="h2" role="heading" id="voice-debug-title">Voice debug report</Text>
      <IconButton icon="close" label="Close voice debug report" className="min-h-11 min-w-11 shrink-0" onClick={close} />
    </div>
    <Text as="p" role="body-sm" tone="muted">{new Date(report.startedAt).toLocaleString()}{report.endedAt ? '' : ' (in progress)'}</Text>
    <details className="text-body-sm">
      <summary className="cursor-pointer text-primary">Event counts</summary>
      <dl className="grid grid-cols-[minmax(0,1fr)_auto] gap-x-3">
        {Object.entries(report.counts).map(([kind, count]) => <div className="contents" key={kind}>
          <dt className="break-words">{kind.replaceAll('_', ' ')}</dt><dd className="tabular-nums">{count}</dd>
        </div>)}
      </dl>
    </details>
    {report.omitted > 0 && <Text as="p" role="body-sm" tone="muted">{report.omitted} events omitted by the report limit.</Text>}
    <VoiceDebugSpeakerDecisions report={report} />
    <VoiceDebugAlerts report={report} />
    <div className="flex flex-wrap gap-2">
      {refresh && <Button variant="ghost" leading="refresh" className="min-h-11" onClick={refresh}>Refresh</Button>}
      <Button variant="secondary" className="min-h-11" onClick={async () => {
        if (!getActiveVaultKey()) { setResult('Unlock the vault to upload this report.'); return; }
        setResult('');
        setUploading(true);
        try {
          const uploaded = await uploadVoiceDebugReport(report, args => upload(args).unwrap());
          const id = uploaded?.artifact?.artifact_id;
          setResult(id ? 'Uploaded sealed artifact ' + id + '.' : 'Uploaded sealed artifact.');
        } catch { setResult('Could not upload the report. You can still download it locally.'); }
        finally { setUploading(false); }
      }} disabled={uploading}>{uploading ? 'Uploading…' : 'Export report'}</Button>
      <Button variant="ghost" className="min-h-11" onClick={() => downloadVoiceDebugReport(report)}>Download JSON</Button>
    </div>
    {result && <Text as="p" role="body-sm" tone="muted" className="[overflow-wrap:anywhere]" aria-live="polite">{result}</Text>}
  </>;
}

export function VoiceDebugSpeakerDecisions({ report }: { report: VoiceDebugReport }) {
  const decisions = report.entries.filter(entry => entry.kind === 'speaker_decision');
  if (!decisions.length) return null;
  return <>
    <Text as="h3" role="title">Speaker lock decisions</Text>
    <ol className="max-h-40 space-y-2 overflow-y-auto text-body-sm">
      {decisions.map(({ at, elapsedMs, fields }, index) => <li className="[overflow-wrap:anywhere]" key={index}>
        <time dateTime={at} title={at} className="text-muted">+{elapsedMs} ms</time>{' '}
        {fields.accepted ? 'Accepted' : 'Rejected'}{' '}
        {typeof fields.score === 'number' && typeof fields.threshold === 'number'
          ? `(score ${fields.score.toFixed(3)}, threshold ${fields.threshold.toFixed(2)})`
          : '(no score)'}
        {typeof fields.verificationMs === 'number' && `, ${Math.round(fields.verificationMs)} ms verification`}
        {fields.codec === 'pcm16' && typeof fields.holdMs === 'number' && `, ${fields.holdMs} ms from onset`}
        {typeof fields.reason === 'string' && `. ${fields.reason}`}
      </li>)}
    </ol>
  </>;
}

export function VoiceDebugAlerts({ report }: { report: VoiceDebugReport }) {
  const alerts = report.entries.filter(entry => entry.kind === 'error' || entry.kind === 'warning');
  return <>
    <Text as="h3" role="title">Errors and warnings</Text>
    {alerts.length > 0 && <ol className="max-h-40 space-y-2 overflow-y-auto text-body-sm">
      {alerts.map(({ at, elapsedMs, kind, fields }, index) => <li className="[overflow-wrap:anywhere]" key={index}>
        <time dateTime={at} title={at} className="text-muted">+{elapsedMs} ms</time>{' '}
        {kind === 'error' ? 'Error' : 'Warning'}{' '}{fields.message ?? fields.code}
      </li>)}
    </ol>}
    {report.omittedAlerts > 0 ? <Text as="p" role="body-sm" tone="muted">
      {report.omittedAlerts === 1 ? '1 error or warning' : report.omittedAlerts + ' errors or warnings'} omitted by the report limit.
    </Text> : alerts.length === 0 && <Text as="p" role="body-sm" tone="muted">No errors or warnings recorded.</Text>}
  </>;
}

export function VoiceDebugCard() {
  const manager = useCallManager();
  // Keep ordinary phase, caption and playback changes out of the report UI.
  const state = useSyncExternalStore(manager?.subscribe ?? noSubscription, () => {
    const snapshot = manager?.snapshot();
    return snapshot?.debugging ?? snapshot?.debugReport;
  });
  const debugging = typeof state === 'string' ? state : undefined;
  const debugReport = typeof state === 'string' ? undefined : state;
  const [preview, setPreview] = useState<VoiceDebugReport>();
  const report = debugReport ?? (debugging && preview?.startedAt === debugging ? preview : undefined);
  const refresh = () => setPreview(manager?.readDebugReport());
  if (!debugging && !report) return null;
  return <aside aria-label="Voice debug report"
    className="pointer-events-none fixed end-3 top-[max(calc(var(--space-8)_+_var(--space-8)),env(safe-area-inset-top))] z-40 flex w-[min(24rem,calc(100%_-_var(--space-6)))] justify-end">
    {report ? <Panel className="pointer-events-auto max-h-[65dvh] w-full space-y-2 overflow-y-auto bg-surface-raised shadow-overlay">
      <ReportContents key={report.startedAt} report={report} refresh={debugging ? refresh : undefined}
        close={() => { setPreview(undefined); manager?.dismissDebugReport(); }} />
    </Panel> : <Button variant="secondary" className="pointer-events-auto min-h-11" onClick={refresh}>Voice debug report</Button>}
  </aside>;
}
