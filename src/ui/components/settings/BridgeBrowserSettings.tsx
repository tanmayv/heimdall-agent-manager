import { useEffect, useId, useState } from 'react';
import { Button, Icon, Panel, StatusPill, Text } from '@ui';
import { getBridgeBrowserConfig } from '../browser/browserApi.ts';
import { BrowserPathField, BrowserSetupSteps } from '../browser/BrowserSetupSteps.tsx';
import {
  bridgeBrowserErrorText,
  bridgeBrowserStatus,
  browserSetupGuide,
  normalizeBridgeOs,
  type BridgeBrowserConfig,
} from '../browser/browserSetupGuide.ts';

/** Only the fields of the bridge row this section reads. */
export interface BrowserBridgeFacts { machine_os?: string; os?: string }

const TEXT_TONE = { neutral: 'muted', success: 'success', warning: 'warning', danger: 'danger' } as const;

// Right after a restart or reconnect the bridge row can read online a moment before
// the bridge answers commands; the hub then replies 409 bridge_offline. Ask again a
// few times before showing "did not answer", so the section recovers on its own.
// Other 409s (an older bridge without browser_config) are final at once.
const NOT_READY_CODE = 'bridge_offline';
export const BROWSER_NOT_READY_RETRIES = 3;
export const BROWSER_NOT_READY_RETRY_MS = 2000;

// REQ-BRW-CFG-3: the shared browser on Settings -> Bridges -> <bridge>. Shows
// which browser the bridge starts and saves its executable path live over the
// bridge's WebSocket (GET/PUT /api/v1/bridges/{id}/browser); no config.toml
// edit or restart. The Browser tab's setup card saves the same setting.
export default function BridgeBrowserSettings({ bridgeId, bridge, online, retryMs = BROWSER_NOT_READY_RETRY_MS }: {
  bridgeId: string; bridge: BrowserBridgeFacts; online: boolean; retryMs?: number;
}) {
  const [config, setConfig] = useState<BridgeBrowserConfig>();
  const [loadError, setLoadError] = useState('');
  const [refresh, setRefresh] = useState(0);
  // Undefined until the person toggles it: then help follows the bridge's state.
  const [helpOpen, setHelpOpen] = useState<boolean>();
  const ids = useId();
  const debug = `settings-bridge-browser-${bridgeId}`;
  const os = normalizeBridgeOs(bridge.machine_os || bridge.os);
  const guide = browserSetupGuide(os);

  useEffect(() => { setConfig(undefined); setHelpOpen(undefined); }, [bridgeId]);
  useEffect(() => {
    let active = true;
    let retry: ReturnType<typeof setTimeout> | undefined;
    setLoadError('');
    if (!online) { setConfig(undefined); return; }
    const load = (attempt: number) => {
      getBridgeBrowserConfig(bridgeId)
        .then((next) => { if (active) setConfig(next); })
        .catch((err) => {
          if (!active) return;
          if (err?.code === NOT_READY_CODE && attempt < BROWSER_NOT_READY_RETRIES) {
            retry = setTimeout(() => load(attempt + 1), retryMs);
            return;
          }
          setLoadError(bridgeBrowserErrorText(err, 'Could not load the browser setting.'));
        });
    };
    load(0);
    return () => { active = false; if (retry) clearTimeout(retry); };
  }, [bridgeId, online, refresh, retryMs]);

  const status = bridgeBrowserStatus({ online, config, loadError });
  // Help opens by itself while the bridge has no browser.
  const showHelp = helpOpen ?? config?.available === false;

  return (
    <section className="space-y-3" aria-labelledby={`${ids}-title`} data-debug-id={debug}
      data-state={status.word.toLowerCase().replace(' ', '-')}>
      <div className="min-w-0 space-y-1">
        <div className="flex flex-wrap items-center gap-2">
          <Text as="h2" role="heading" id={`${ids}-title`}>Shared browser</Text>
          <StatusPill tone={status.tone} data-debug-id={`${debug}-pill`}>{status.word}</StatusPill>
        </div>
        <Text as="p" role="body-sm" tone="muted">
          The Chromium-based browser this bridge starts for shared browser pages, which you and your agents use together.
        </Text>
      </div>
      <Text as="p" role="body-sm" tone={TEXT_TONE[status.tone]} data-debug-id={`${debug}-status`}>
        <span role="status" aria-live="polite" className="inline-flex items-start gap-1.5">
          {status.tone === 'danger' || status.tone === 'warning' ? <Icon name="alert" size="sm" className="mt-0.5 shrink-0" /> : null}
          <span className="min-w-0 break-words">{status.text}</span>
        </span>
      </Text>
      {config?.available ? (
        <dl className="grid grid-cols-[auto_1fr] gap-x-4 gap-y-1" data-debug-id={`${debug}-resolved`}>
          <dt><Text as="span" role="label" tone="muted">Browser</Text></dt>
          <dd className="min-w-0 break-all"><Text as="span" role="code-sm" data-debug-id={`${debug}-path`}>{config.resolvedBinary}</Text></dd>
          <dt><Text as="span" role="label" tone="muted">Source</Text></dt>
          <dd className="min-w-0"><Text as="span" role="body-sm" data-debug-id={`${debug}-source`}>{config.source === 'configured' ? 'Configured' : 'Auto-detected'}</Text></dd>
        </dl>
      ) : null}
      {online && loadError && !config ? (
        <Button size="sm" variant="ghost" data-debug-id={`${debug}-retry`} onClick={() => setRefresh((n) => n + 1)}>Check again</Button>
      ) : null}
      {online && config ? (
        <BrowserPathField
          bridgeId={bridgeId}
          configuredBinary={config.configuredBinary}
          placeholder={guide.pathPlaceholder}
          debugId={`${debug}-path-field`}
          onSaved={setConfig}
        />
      ) : null}
      {online ? (
        <div className="space-y-2">
          <Button size="sm" variant="ghost" aria-expanded={showHelp} aria-controls={`${ids}-help`} data-debug-id={`${debug}-help-toggle`}
            leading={<Icon name={showHelp ? 'chevron-down' : 'chevron-right'} size="sm" />} onClick={() => setHelpOpen(!showHelp)}>
            Install and find the path ({guide.label})
          </Button>
          {showHelp ? (
            <Panel id={`${ids}-help`} data-debug-id={`${debug}-help`}>
              <BrowserSetupSteps guide={guide} idPrefix={`${debug}-help`} />
            </Panel>
          ) : null}
        </div>
      ) : null}
    </section>
  );
}
