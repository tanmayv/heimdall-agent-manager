// Settings › Bridges "Add a bridge": how to connect another machine. The desktop
// app is the recommended path; the verified one-line installer (pre-filled with
// this account's Hub) covers servers, terminals and anyone without the app. A
// recovery key must exist first (REQ-RKB-3): the hub refuses the approval without one.

import { useMemo, useState } from 'react';
import { Button, ButtonLink, Icon, Link, Tab, Tabs, TabsList, TabsPanel, Text } from '@ui';
import { RecoveryKeyRequiredAlert, useHasRecoveryKey } from '../devices/RecoveryKeyRequired';
import {
  DESKTOP_DOWNLOAD_URL, defaultInstallPlatform, devHubUrl, installCommand, resolveBridgeHubUrl,
  type InstallPlatform,
} from './addBridgeInstall';

const PLATFORMS: { value: InstallPlatform; label: string }[] = [
  { value: 'unix', label: 'macOS / Linux' },
  { value: 'windows', label: 'Windows (PowerShell)' },
];

function CommandBlock({ platform, command }: { platform: InstallPlatform; command: string }) {
  const [copied, setCopied] = useState(false);
  const copy = async () => {
    try {
      await navigator.clipboard.writeText(command);
      setCopied(true);
      window.setTimeout(() => setCopied(false), 2000);
    } catch { /* The command stays selectable. */ }
  };
  return (
    <div className="flex items-start gap-2 rounded-lg border border-subtle bg-surface-raised p-3">
      <Text as="code" role="code-sm" data-debug-id={`settings-add-bridge-command-${platform}`} className="min-w-0 flex-1 select-all break-all">{command}</Text>
      <Button size="sm" variant="secondary" data-debug-id={`settings-add-bridge-copy-${platform}`} onClick={() => void copy()}>{copied ? 'Copied' : 'Copy'}</Button>
    </div>
  );
}

export default function AddBridgeCard({ hubUrl: hubOverride = '' }: { hubUrl?: string } = {}) {
  const hasRecoveryKey = useHasRecoveryKey();
  const hubUrl = useMemo(() => resolveBridgeHubUrl({ configured: hubOverride || devHubUrl(), pageOrigin: window.location.origin }), [hubOverride]);
  const [platform, setPlatform] = useState<InstallPlatform>(() => defaultInstallPlatform(navigator.userAgent));

  return (
    <section data-debug-id="settings-add-bridge" className="flex flex-col gap-4 rounded-xl border border-subtle bg-surface p-4">
      <div>
        <Text as="h3" role="title">Add a bridge</Text>
        <Text as="p" role="body-sm" tone="muted" className="mt-1">
          A bridge connects one of your machines to Ninjy so agents can run there. Add one on each machine you want agents to use.
        </Text>
      </div>

      {!hasRecoveryKey ? <RecoveryKeyRequiredAlert debugId="settings-add-bridge-recovery-key" /> : null}

      <div data-debug-id="settings-add-bridge-desktop" className="flex flex-wrap items-center justify-between gap-3">
        <div className="min-w-0">
          <Text as="div" role="body" className="font-medium">Recommended: the Ninjy desktop app</Text>
          <Text as="div" role="body-sm" tone="muted">The bridge is built in. Sign in, approve the app from this browser, and its setup installs the bridge for you.</Text>
        </div>
        <ButtonLink variant="primary" href={DESKTOP_DOWNLOAD_URL} target="_blank" rel="noopener" data-debug-id="settings-add-bridge-download" leading={<Icon name="download" size="sm" />}>Download the desktop app</ButtonLink>
      </div>

      <div data-debug-id="settings-add-bridge-oneliner" className="flex flex-col gap-2">
        <Text as="div" role="body" className="font-medium">Or install with one command</Text>
        <Text as="div" role="body-sm" tone="muted">
          For servers and terminals. Run it on the machine to add; it installs a verified bridge as a service for your user (no sudo), then prints a link and code to approve here.
        </Text>
        <Tabs value={platform} onChange={(value) => setPlatform(value as InstallPlatform)}>
          <TabsList label="Operating system">
            {PLATFORMS.map((p) => <Tab key={p.value} value={p.value} data-debug-id={`settings-add-bridge-tab-${p.value}`}>{p.label}</Tab>)}
          </TabsList>
          {PLATFORMS.map((p) => (
            <TabsPanel key={p.value} value={p.value} className="pt-3">
              <CommandBlock platform={p.value} command={installCommand(p.value, hubUrl)} />
            </TabsPanel>
          ))}
        </Tabs>
        <Text as="div" role="caption" tone="muted" data-debug-id="settings-add-bridge-hub">
          Hub: <Text as="span" role="code-sm">{hubUrl}</Text>. If the approval is not given in time, run the same command again.{' '}
          <Link href={DESKTOP_DOWNLOAD_URL} target="_blank" rel="noopener">Other downloads</Link>
        </Text>
      </div>
    </section>
  );
}
