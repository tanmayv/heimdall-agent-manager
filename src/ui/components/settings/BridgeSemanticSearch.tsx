import { useEffect, useId, useRef, useState } from 'react';
import { Button, Checkbox, Icon, ProgressBar, StatusPill, Text, Toggle } from '@ui';
import { apiErrorText, cookieJsonFetch, cookieMutation } from '../../api/cookieFetch';
import {
  type EmbeddingReply,
  formatMegabytes,
  parseEmbeddingReply,
  selectedModel,
  semanticEnabled,
  semanticPlatformUnsupported,
  semanticRequirements,
  semanticStatus,
  semanticStillWorking,
  semanticSwitchBody,
  suggestedIdleOnly,
  type SemanticBridgeFacts,
} from './semanticSearch';

/** How often the page re-reads progress while the model downloads or vectors build. */
export const SEMANTIC_POLL_MS = 3000;

// EMB-5 (REQ-EMB-6/7): one On / Off switch for bridge-local semantic search on
// Settings → Bridges → <bridge>. On selects the small tier; Idle-only is
// suggested from the host type and editable under Details. The CLI
// (`ham-ctl bridge fleet embedding-set`) writes the same setting.
export default function BridgeSemanticSearch({ bridgeId, bridge, online, thisMachine = false, pollMs = SEMANTIC_POLL_MS }: {
  bridgeId: string; bridge: SemanticBridgeFacts; online: boolean; thisMachine?: boolean; pollMs?: number;
}) {
  const path = `/bridges/${encodeURIComponent(bridgeId)}/fleet/embedding`;
  const [reply, setReply] = useState<EmbeddingReply>();
  const [loadError, setLoadError] = useState('');
  const [saveError, setSaveError] = useState('');
  const [saving, setSaving] = useState(false);
  const [detailsOpen, setDetailsOpen] = useState(false);
  const [refresh, setRefresh] = useState(0);
  // Counts finished reads, so every read (even one with the same reply or a
  // failed one) schedules the next poll while the bridge is still working.
  const [reads, setReads] = useState(0);
  const savingRef = useRef(false);
  // A save answers for the bridge it was sent to; ignore it once the page shows another.
  const pathRef = useRef(path);
  pathRef.current = path;
  const ids = useId();
  const debug = `settings-bridge-semantic-${bridgeId}`;
  const platformReason = semanticPlatformUnsupported(bridge);

  useEffect(() => { setReply(undefined); setDetailsOpen(false); setSaveError(''); }, [path]);
  useEffect(() => {
    let active = true;
    setLoadError('');
    if (!online) { setReply(undefined); return; }
    void cookieJsonFetch(path).then((raw) => { if (active) setReply(parseEmbeddingReply(raw)); })
      .catch((err) => { if (active) setLoadError(apiErrorText(err, 'Could not load the semantic search setting')); })
      .finally(() => { if (active) setReads((n) => n + 1); });
    return () => { active = false; };
  }, [online, path, refresh]);

  const status = reply ? semanticStatus(reply) : undefined;
  // Re-read progress until the bridge reaches Ready or a failure.
  useEffect(() => {
    if (!online || !status || !semanticStillWorking(status.state) || saving) return;
    const timer = setTimeout(() => setRefresh((n) => n + 1), pollMs);
    return () => clearTimeout(timer);
  }, [online, status?.state, reads, saving, pollMs]);

  // PUT saves the selection; POST …/build asks a waiting bridge to build now.
  async function send(method: 'PUT' | 'POST', url: string, body: unknown, failure: string) {
    if (savingRef.current) return;
    savingRef.current = true;
    setSaving(true);
    setSaveError('');
    try {
      const saved = parseEmbeddingReply(await cookieMutation(url, method, body));
      if (pathRef.current === path) { setReply(saved); setReads((n) => n + 1); }
    } catch (err) {
      if (pathRef.current === path) setSaveError(apiErrorText(err, failure));
    } finally {
      savingRef.current = false;
      setSaving(false);
    }
  }
  const save = (body: ReturnType<typeof semanticSwitchBody>) => send('PUT', path, body, 'Could not save the semantic search setting');
  const buildNow = () => send('POST', `${path}/build`, {}, 'Could not start building vectors');

  const on = semanticEnabled(reply?.config);
  // An unsupported platform can still be turned Off if the CLI turned it on.
  const switchDisabled = !online || !reply || saving || (!!platformReason && !on);
  const model = reply ? selectedModel(reply) : undefined;
  const reason = platformReason || (status?.state === 'unsupported' ? status.text : '');
  const shownStatus = !online ? { tone: 'neutral' as const, text: 'Connect this bridge to view or change semantic search.' }
    : platformReason && !on ? { tone: 'warning' as const, text: platformReason }
    : loadError && !reply ? { tone: 'danger' as const, text: loadError }
    : status || { tone: 'neutral' as const, text: 'Loading…' };
  const requirements = semanticRequirements({ online, platformReason, reply });
  const blocked = requirements.some((r) => r.met === false);
  // Show what the bridge needs until it is on and working; keep it while something blocks it.
  const showRequirements = !on || blocked || status?.state === 'error';
  const stateWord = !online ? 'Offline' : !reply ? (loadError ? 'Unavailable' : 'Loading') : platformReason && !on ? 'Unavailable'
    : ({ off: 'Off', downloading: 'Downloading', waiting: 'Waiting', building: 'Building', ready: 'Ready', unsupported: 'Unavailable', error: 'Failed' } as const)[status!.state];

  return <section className="space-y-3" aria-labelledby={`${ids}-title`} data-debug-id={debug} data-state={!online ? 'offline' : status?.state || 'loading'}>
    <div className="flex items-start justify-between gap-4">
      <div className="min-w-0 space-y-1">
        <div className="flex flex-wrap items-center gap-2">
          <Text as="h2" role="heading" id={`${ids}-title`}>Semantic search</Text>
          <StatusPill tone={shownStatus.tone} data-debug-id={`${debug}-pill`}>{stateWord}</StatusPill>
        </div>
        <Text as="p" role="body-sm" tone="muted" id={`${ids}-help`}>
          Finds related work by meaning as well as keywords. The model runs on this bridge and nothing leaves it.
        </Text>
      </div>
      <Toggle aria-label="Semantic search" aria-describedby={`${ids}-help ${ids}-status`} data-debug-id={`${debug}-toggle`}
        mobileTouchTarget checked={on} disabled={switchDisabled}
        onChange={(next) => void save(semanticSwitchBody(next, next ? suggestedIdleOnly(bridge, thisMachine) : reply?.config.idle_only ?? false))} />
    </div>
    <div className="space-y-2">
      <Text as="p" role="body-sm" tone={shownStatus.tone === 'danger' ? 'danger' : shownStatus.tone === 'warning' ? 'warning' : shownStatus.tone === 'success' ? 'success' : 'muted'}
        id={`${ids}-status`} data-debug-id={`${debug}-status`}>
        <span role="status" aria-live="polite" className="inline-flex items-center gap-1.5">
          {(shownStatus.tone === 'danger' || shownStatus.tone === 'warning') && <Icon name="alert" size="sm" />}
          {saving ? 'Saving…' : shownStatus.text}
        </span>
      </Text>
      {online && status && semanticStillWorking(status.state) && !saving
        ? <ProgressBar size="sm" label={status.text} value={status.progress} tone="accent" /> : null}
    </div>
    {showRequirements ? <div className="space-y-2 rounded-xl border border-subtle bg-surface p-4" data-debug-id={`${debug}-requirements`}>
      <Text as="h3" role="label" tone="muted">{on ? 'What this bridge needs' : 'Before you turn it on'}</Text>
      <ul className="space-y-1.5">
        {requirements.map((r) => <li key={r.id} data-debug-id={`${debug}-requirement-${r.id}`} data-met={r.met === undefined ? 'unknown' : String(r.met)}>
          <Text as="span" role="body-sm" tone={r.met === false ? 'warning' : 'muted'} className="flex items-start gap-2">
            <Icon name={r.met === true ? 'check' : r.met === false ? 'alert' : 'info'} size="sm" className="mt-0.5 shrink-0" />
            <span className="min-w-0">{r.met === true ? <span className="sr-only">Done: </span> : r.met === false ? <span className="sr-only">Action needed: </span> : null}{r.text}</span>
          </Text>
        </li>)}
      </ul>
      {!on ? <Text as="p" role="body-sm" data-debug-id={`${debug}-next-step`}>
        {blocked ? 'Fix the items marked above, then turn on the switch.' : 'Turn on the switch to start. Progress shows here, and search keeps using keywords until it is ready.'}
      </Text> : null}
    </div> : null}
    {saveError ? <Text as="p" role="body-sm" tone="danger" data-debug-id={`${debug}-error`}><span role="alert">{saveError}</span></Text> : null}
    {online && (reply || loadError) ? <div className="flex flex-wrap items-center gap-2">
      {reply ? <Button size="sm" variant="ghost" aria-expanded={detailsOpen} aria-controls={`${ids}-details`} data-debug-id={`${debug}-details-toggle`}
        leading={<Icon name={detailsOpen ? 'chevron-down' : 'chevron-right'} size="sm" />} onClick={() => setDetailsOpen((open) => !open)}>Details</Button> : null}
      {status?.state === 'waiting' ? <Button size="sm" variant="secondary" data-debug-id={`${debug}-build-now`} disabled={saving}
        onClick={() => void buildNow()}>Build now</Button> : null}
      {loadError || status?.state === 'error' ? <Button size="sm" variant="ghost" data-debug-id={`${debug}-retry`} disabled={saving}
        onClick={() => setRefresh((n) => n + 1)}>Check again</Button> : null}
    </div> : null}
    {online && reply && detailsOpen ? <div id={`${ids}-details`} className="space-y-3 rounded-xl border border-subtle bg-surface-raised p-4" data-debug-id={`${debug}-details`}>
      <Checkbox data-debug-id={`${debug}-idle-only`} checked={reply.config.idle_only} disabled={!on || saving}
        onChange={(idle) => void save({ ...reply.config, idle_only: idle })}
        label={<>Build vectors only when the bridge is idle
          <Text as="span" role="caption" tone="muted" className="block">
            Suggested {suggestedIdleOnly(bridge, thisMachine) ? 'on' : 'off'} for this bridge: {suggestedIdleOnly(bridge, thisMachine) ? 'a personal computer, so it never competes with you' : 'a server, so vectors are ready sooner'}.
          </Text></>} />
      <dl className="grid grid-cols-[auto_1fr] gap-x-4 gap-y-1">
        <dt><Text as="span" role="label" tone="muted">Model</Text></dt>
        <dd className="min-w-0 break-all"><Text as="span" role="code-sm" data-debug-id={`${debug}-model`}>{model ? `${model.id} · ${formatMegabytes(model.bytes)}` : 'None'}</Text></dd>
        <dt><Text as="span" role="label" tone="muted">Worker</Text></dt>
        <dd className="min-w-0 break-all"><Text as="span" role="code-sm">{reply.worker ? `${reply.worker}${reply.worker_version ? ` · ${reply.worker_version}` : ''}` : 'Not in use'}</Text></dd>
        {reason ? <><dt><Text as="span" role="label" tone="muted">Why unavailable</Text></dt><dd className="min-w-0"><Text as="span" role="body-sm">{reason}</Text></dd></> : null}
      </dl>
    </div> : null}
  </section>;
}
