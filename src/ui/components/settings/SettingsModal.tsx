import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { createPortal } from 'react-dom';
import { Avatar, Button, Icon, IconButton, Panel, Text } from '@ui';
import { useDialogA11y } from '../ui/composites/useDialogA11y';
import { useFetchExperimentsQuery } from '../../api/endpoints/settings';
import { withApiBase } from '../../api/apiBase';

import AppearanceSettings from './AppearanceSettings';
import DesktopUpdatesPanel from './DesktopUpdatesPanel';
import { desktopCapabilities } from '../../bridge/desktopBridge';
import NotificationsPanel from './NotificationsPanel';
import { VoiceSettings } from './VoiceSettings';
import BridgesPanel, { type BridgeSettingsHeading } from './BridgesPanel';
import ProviderGroupsPanel, { ProviderGroupsHeaderAction, type ProviderGroupsHeading } from './ProviderGroupsPanel';
import { McpConnections } from './McpConnections';
import { GitHubConnection } from './GitHubConnection';
import ExperimentalPanel from './ExperimentalPanel';
import DevicesPanel from './DevicesPanel';
import RemoteBridgePanel from './RemoteBridgePanel';
import LspPanel from './LspPanel';
import TemplatesPanel from './TemplatesPanel';
import BotsPanel from './BotsPanel';
import { BOTS_EXPERIMENT_KEY, resolveExperimentFlag } from './experimentFlags';
import AccountPanel from './AccountPanel';
import TelemetryPanel from './TelemetryPanel';
import { normalizeSettingsTab } from '../../utils/settingsRouting';

export interface SettingsCategory {
  id: string;
  label: string;
  title: string;
  description: string;
}

export const SETTINGS_CATEGORIES: SettingsCategory[] = [
  {
    id: 'account',
    label: 'Account',
    title: 'Account',
    description: 'Your accounts, plan and usage.',
  },
  {
    id: 'appearance',
    label: 'Appearance',
    title: 'Appearance',
    description: 'The theme for the app, code and terminals, and how you type.',
  },
  {
    id: 'notifications',
    label: 'Notifications',
    title: 'Notifications',
    description: 'Alerts and sounds for events that need you. The conversation you are viewing never alerts while the app is focused.',
  },
  {
    id: 'telemetry',
    label: 'Telemetry',
    title: 'Telemetry',
    description: 'What usage data leaves your devices and bridges. Both are off until you turn them on.',
  },
  {
    id: 'voice',
    label: 'Voice',
    title: 'Voice',
    description: 'Speech providers, your voice profile and audio tests.',
  },
  {
    id: 'bridges',
    label: 'Bridges',
    title: 'Bridges',
    description: 'The machines that run your agents: updates, providers and access.',
  },
  {
    id: 'provider-groups',
    label: 'Provider groups',
    title: 'Provider groups',
    description: '',
  },
  {
    id: 'cloud-bridge',
    label: 'Cloud bridge',
    title: 'Cloud bridge',
    description: 'A bridge in the cloud that runs your agents while this computer is off.',
  },
  {
    id: 'devices',
    label: 'Devices',
    title: 'Devices',
    description: 'The browsers, phones and apps you sign in from, and your recovery key.',
  },
  {
    id: 'integrations',
    label: 'Integrations',
    title: 'Integrations',
    description: 'GitHub and the external MCP clients connected to your account.',
  },
  {
    id: 'lsp',
    label: 'Language servers',
    title: 'Language servers',
    description: 'Code diagnostics and completions in the editor, per language.',
  },
  {
    id: 'templates',
    label: 'Templates',
    title: 'Templates',
    description: "Personas and instructions to start agents with. Built-in templates can't be changed.",
  },
  {
    id: 'experimental',
    label: 'Experimental',
    title: 'Experimental',
    description: 'Features still in development. They may change, break or be removed.',
  },
  { id: 'bots', label: 'Bots', title: 'Bots', description: 'Your personal bot on Telegram and WhatsApp.' },
  // Desktop app only, and no longer first (FTF W03): the browser has nothing to update.
  { id: 'updates', label: 'App updates', title: 'App updates', description: 'The installed desktop app version and its updates.' },
];

export function getVisibleSettingsCategories(lspEnabled: boolean, botsEnabled = false, desktopApp = false): SettingsCategory[] {
  return SETTINGS_CATEGORIES.filter((category) => (category.id !== 'lsp' || lspEnabled) && (category.id !== 'bots' || botsEnabled) && (category.id !== 'updates' || desktopApp));
}

export { normalizeSettingsTab };

/**
 * Focus the nav item of the section the modal shows (FTF W03: focus landed on the first
 * item, "App updates", whatever was shown). No-op when that item is not rendered
 * (phones hide the sidebar), so the dialog's default focus stays. Returns the focused item.
 */
export function focusShownSettingsNavItem(panel: HTMLElement | null, initialTab?: string): HTMLElement | null {
  const item = panel?.querySelector<HTMLElement>(`[data-debug-id="settings-nav-item-${normalizeSettingsTab(initialTab)}"]`) ?? null;
  if (!item || item.offsetParent === null) return null;
  item.focus();
  return item;
}

export interface SettingsUser {
  user_id?: string;
  name?: string;
  display_name?: string;
  email?: string;
  avatar_url?: string;
}

export interface SettingsModalProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  initialTab?: string;
  user?: SettingsUser;
  className?: string;
}

/** The signed-in user, at the foot of the settings navigation (desktop and phone). */
function SettingsProfileCard({ user, debugId }: { user: SettingsUser | null; debugId: string }) {
  const name = user?.display_name || user?.name || user?.user_id || 'Current user';
  return (
    <Panel padding="sm" data-debug-id={debugId} className="flex items-center gap-3">
      <Avatar name={name} src={user?.avatar_url} size="sm" />
      <div className="min-w-0 flex-1">
        <Text role="label" truncate data-debug-id="settings-user-display-name" className="block">{name}</Text>
        {user?.email ? <Text role="caption" tone="muted" truncate data-debug-id="settings-user-email" className="block">{user.email}</Text> : null}
      </div>
    </Panel>
  );
}

// ---------------------------------------------------------------------------
// Main SettingsModal Component
// ---------------------------------------------------------------------------

export function SettingsModal({
  open,
  onOpenChange,
  initialTab,
  user,
  className,
}: SettingsModalProps) {
  const panelRef = useRef<HTMLDivElement | null>(null);
  const [activeTab, setActiveTab] = useState<string>(() => normalizeSettingsTab(initialTab));
  const [mobileSection, setMobileSection] = useState<string | null>(() => initialTab ? normalizeSettingsTab(initialTab) : null);
  const [currentUser, setCurrentUser] = useState<SettingsUser | null>(() => user || null);

  // Bridges and Provider groups drill into one item; they name it in the page header.
  const [bridgeHeading, setBridgeHeading] = useState<BridgeSettingsHeading | null>(null);
  const [groupHeading, setGroupHeading] = useState<ProviderGroupsHeading | null>(null);
  const headingTab = normalizeSettingsTab(activeTab);
  const surfaceHeading: { title: string; description?: string; focusKey: string } | null =
    headingTab === 'bridges' ? bridgeHeading : headingTab === 'provider-groups' ? groupHeading : null;
  const surfaceHeadingRef = useRef<HTMLElement>(null);
  const previousSurfaceFocus = useRef<{ tab: string; key: string } | null>(null);
  useEffect(() => {
    // Moving between an item and its list (within one tab) moves focus to the new page
    // title; switching tabs leaves focus on the nav.
    const current = open && surfaceHeading ? { tab: headingTab, key: surfaceHeading.focusKey } : null;
    const previous = previousSurfaceFocus.current;
    if (current && previous && current.tab === previous.tab && current.key !== previous.key) surfaceHeadingRef.current?.focus();
    previousSurfaceFocus.current = current;
  }, [open, headingTab, surfaceHeading?.focusKey]);

  const dismissVoiceEditor = useRef<(() => boolean) | null>(null);
  const close = useCallback(() => {
    if (dismissVoiceEditor.current?.() === false) return;
    onOpenChange(false);
  }, [onOpenChange]);
  useDialogA11y(open, close, panelRef);

  // Fetch experiments to gate LSP
  const experimentsQuery = useFetchExperimentsQuery();
  const lspEnabled = Boolean(experimentsQuery.data?.flags?.find((f) => f.key === 'lsp')?.enabled);

  const botsEnabled = resolveExperimentFlag(experimentsQuery.data?.flags, BOTS_EXPERIMENT_KEY) === 'enabled';

  const categories = useMemo(() => {
    return getVisibleSettingsCategories(lspEnabled, botsEnabled, desktopCapabilities().desktop);
  }, [lspEnabled, botsEnabled]);

  // Sync initialTab when opening
  useEffect(() => {
    if (initialTab) {
      const normalizedTab = normalizeSettingsTab(initialTab);
      setActiveTab(normalizedTab);
      setMobileSection(normalizedTab);
    } else {
      // No tab named: desktop lands on the default category, mobile on the category list.
      setActiveTab(normalizeSettingsTab());
      setMobileSection(null);
    }
  }, [initialTab, open]);

  // useDialogA11y focuses the first focusable element, which was the first nav item
  // ("App updates") whatever section was showing (FTF W03). Put focus on the nav item
  // of the section actually shown; on phones the nav is hidden and the default stays.
  useEffect(() => {
    if (open) focusShownSettingsNavItem(panelRef.current, initialTab);
  }, [open, initialTab]);

  // Populate user data if not passed
  useEffect(() => {
    if (user) {
      setCurrentUser(user);
      return;
    }
    let cancelled = false;
    fetch(withApiBase('/api/v1/me'), { credentials: 'include' })
      .then((res) => (res.ok ? res.json() : null))
      .then((body) => {
        if (!cancelled && body?.data) {
          setCurrentUser(body.data);
        }
      })
      .catch(() => {});
    return () => {
      cancelled = true;
    };
  }, [user]);

  // Find info for current tab
  const currentTabInfo = useMemo(() => {
    const effectiveTab = normalizeSettingsTab(activeTab);
    const category = categories.find((c) => c.id === activeTab || c.id === effectiveTab)
      || SETTINGS_CATEGORIES.find((c) => c.id !== 'bots' && (c.id === activeTab || c.id === effectiveTab));
    if (category) return category;
    return {
      id: activeTab,
      label: activeTab === 'bots' ? 'Settings' : activeTab,
      title: activeTab === 'bots' ? 'Settings' : activeTab.charAt(0).toUpperCase() + activeTab.slice(1),
      description: '',
    };
  }, [activeTab, categories]);

  const selectCategory = (id: string) => {
    if (normalizeSettingsTab(id) !== 'voice' && dismissVoiceEditor.current?.() === false) return;
    setActiveTab(id);
    setMobileSection(id);
  };

  if (!open) return null;

  function renderTabContent(tabId: string) {
    const effectiveTab = normalizeSettingsTab(tabId);
    switch (effectiveTab) {
      case 'bots':
        return botsEnabled ? <BotsPanel onOpenTerminal={close} /> : null;
      case 'account':
        return <AccountPanel user={currentUser} />;
      case 'appearance':
        return <AppearanceSettings />;
      case 'notifications':
        return <NotificationsPanel />;
      case 'telemetry':
        return <TelemetryPanel />;
      case 'integrations':
        return <><GitHubConnection /><McpConnections user={currentUser} /></>;
      case 'voice':
        return <VoiceSettings dismissEditorRef={dismissVoiceEditor} />;
      case 'bridges':
        return <BridgesPanel onHeadingChange={setBridgeHeading} />;
      case 'cloud-bridge':
        return <RemoteBridgePanel ownerUserId={currentUser?.user_id || ''} />;
      case 'provider-groups':
        return <ProviderGroupsPanel onHeadingChange={setGroupHeading} />;
      case 'updates':
        return <DesktopUpdatesPanel />;
      case 'devices':
        return <DevicesPanel />;
      case 'lsp':
        return lspEnabled ? <LspPanel /> : <AppearanceSettings />;
      case 'templates':
        return <TemplatesPanel />;
      case 'experimental':
      case 'labs':
        return <ExperimentalPanel />;
      default:
        return <AppearanceSettings />;
    }
  }

  const leaveMobileSection = () => {
    if (dismissVoiceEditor.current?.() === false) return;
    setMobileSection(null);
    // Leaving the mobile Voice detail must unmount an active microphone test.
    if (headingTab === 'voice') setActiveTab(normalizeSettingsTab());
  };
  const backDebugId = headingTab === 'voice' ? 'voice-settings-back' : headingTab === 'bridges' ? 'providers-settings-back' : 'btn-back-mobile-settings';
  const pageTitle = surfaceHeading?.title || currentTabInfo.title;
  const pageDescription = surfaceHeading?.description || currentTabInfo.description;

  return createPortal(
    <div
      data-debug-id="settings-modal-overlay"
      className="fixed inset-x-0 top-0 app-viewport-height z-modal bg-surface-overlay/80 backdrop-blur-sm flex items-center justify-center p-0 md:p-4"
      onMouseDown={(e) => {
        if (e.target === e.currentTarget) {
          close();
        }
      }}
    >
      <div
        ref={panelRef}
        role="dialog"
        aria-modal="true"
        aria-label="Settings"
        tabIndex={-1}
        data-debug-id="settings-modal-container"
        className={`relative flex flex-col w-full h-full md:flex-row md:rounded-2xl md:border md:border-subtle bg-surface md:shadow-overlay overflow-hidden md:max-w-5xl md:h-[calc(var(--app-viewport-height)*0.85)] md:max-h-[820px] outline-none ${
          className ?? ''
        }`}
      >
        {/* Every section uses one mounted content tree across breakpoints so resizing
            never discards a draft or duplicates requests. Phones show it once a section
            is chosen; the category list below is the phone's entry point. */}
        <div className={`${mobileSection !== null ? 'flex' : 'hidden md:flex'} flex-row w-full h-full overflow-hidden`}>
          <aside
            data-debug-id="settings-desktop-sidebar"
            className="hidden md:flex w-64 border-r border-subtle flex-col bg-canvas shrink-0 h-full overflow-hidden"
            aria-label="Settings sidebar"
          >
            <div className="px-5 pt-5 pb-2 shrink-0">
              <Text role="overline" tone="faint">Settings</Text>
            </div>

            <div className="flex-1 overflow-y-auto px-3 py-1">
              <nav className="space-y-0.5" aria-label="Settings categories">
                {categories.map((category) => {
                  const isActive = activeTab === category.id || normalizeSettingsTab(activeTab) === category.id;
                  return (
                    <Button
                      key={category.id}
                      variant="ghost"
                      width="full"
                      data-debug-id={`settings-nav-item-${category.id}`}
                      aria-current={isActive ? 'page' : undefined}
                      onClick={() => selectCategory(category.id)}
                      className={isActive ? 'bg-neutral-soft' : undefined}
                    >
                      <span className="min-w-0 flex-1 truncate text-left">{category.label}</span>
                    </Button>
                  );
                })}
              </nav>
            </div>

            <div className="shrink-0 border-t border-subtle p-3">
              <SettingsProfileCard user={currentUser} debugId="settings-user-profile-card" />
            </div>
          </aside>

          {/* Right Content Pane (flex-1 flex flex-col overflow-hidden bg-surface) */}
          <main
            data-debug-id="settings-desktop-content"
            className="min-w-0 flex-1 flex flex-col overflow-hidden bg-surface h-full"
          >
            {/* One page header for every section: title, one description, close. */}
            <div className="grid grid-cols-[minmax(0,1fr)_auto] items-start gap-x-4 px-4 md:flex md:px-8 pt-4 md:pt-7 pb-4 shrink-0">
              <Button variant="ghost" size="sm" data-debug-id={backDebugId} onClick={leaveMobileSection}
                leading={<Icon name="chevron-left" size="sm" />}
                className="mb-2 col-span-2 min-h-11 self-start justify-self-start md:hidden">
                Settings
              </Button>
              <div className="min-w-0 flex-1 space-y-2 break-words">
                <Text ref={surfaceHeadingRef} as="h1" role="display" tabIndex={-1}>{pageTitle}</Text>
                {pageDescription ? <Text role="body" tone="muted">{pageDescription}</Text> : null}
              </div>
              {headingTab === 'provider-groups' ? (
                <div className="hidden shrink-0 md:block md:ml-4">
                  <ProviderGroupsHeaderAction />
                </div>
              ) : null}
              <IconButton
                icon="close"
                label="Close"
                onClick={close}
                data-debug-id="settings-modal-close-button"
                data-testid="settings-modal-close-button"
                className="shrink-0 md:ml-4"
              />
            </div>

            {/* Body: scrollable container rendering the active tab content */}
            <div className="min-w-0 flex-1 overflow-y-auto px-4 md:px-8 pb-8 pt-2">
              {renderTabContent(activeTab)}
            </div>
          </main>
        </div>

        {/* Phones (<768px): the category list, until a section is chosen. */}
        {mobileSection === null ? (
          <div
            data-debug-id="settings-mobile-master-view"
            className="flex md:hidden flex-col h-full w-full bg-surface overflow-hidden"
          >
            <div className="sticky top-0 z-10 flex h-14 items-center justify-between border-b border-subtle bg-surface px-4 shrink-0">
              <Text as="h1" role="heading">Settings</Text>
              <IconButton icon="close" label="Close" onClick={close} data-debug-id="btn-close-mobile-settings-master" />
            </div>

            <div className="flex-1 overflow-y-auto px-4 py-3 space-y-4">
              <nav className="space-y-1" aria-label="Settings categories">
                {categories.map((category) => (
                  <Button
                    key={category.id}
                    variant="ghost"
                    width="full"
                    data-debug-id={`mobile-nav-item-${category.id}`}
                    onClick={() => selectCategory(category.id)}
                    trailing={<Icon name="chevron-right" size="sm" className="text-muted shrink-0" />}
                    className="min-h-11"
                  >
                    <span className="min-w-0 flex-1 truncate text-left">{category.label}</span>
                  </Button>
                ))}
              </nav>
              <SettingsProfileCard user={currentUser} debugId="mobile-user-profile-card" />
            </div>
          </div>
        ) : null}
      </div>
    </div>,
    document.body,
  );
}

export default SettingsModal;
