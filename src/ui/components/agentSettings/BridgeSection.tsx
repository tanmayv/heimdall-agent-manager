/**
 * BridgeSection — section 2 "Runs on" of the Agent settings panel (see DESIGN.md).
 *
 * A radiogroup with one row per owned, non-revoked bridge: a 36px icon well, the
 * bridge name (mono) with a "Current" badge, a status line (dot + "Connected · <OS>",
 * "Offline", or "No folder for this project" in warning), and the project's folder on
 * that bridge. Offline bridges and bridges without the folder are disabled at 45%.
 * Picking a row edits the DRAFT only (`onSelect`); the rows come from
 * `bridgeRowsView` (agentSettingsDraft.ts).
 */
import React from 'react';
import { Badge, Icon, Link, Text } from '@ui';
import { AgentPanelSection } from './AgentSettingsPanel';
import type { BridgeRowsView } from './agentSettingsDraft';
import { radioGroupKeyDown, radioTabStop } from './radioGroup';

export interface BridgeSectionProps {
  view: BridgeRowsView;
  /** The draft's bridge. */
  selected: string;
  onSelect: (bridgeId: string) => void;
  /** The project's bridge paths page; omitted when the agent has no project. */
  manageFoldersHref?: string;
  disabled?: boolean;
  /** Bridges are still loading. */
  loading?: boolean;
  touch?: boolean;
}

const STATUS_DOT: Record<string, string> = {
  connected: 'bg-success',
  offline: 'bg-faint',
  no_folder: 'bg-warning',
};

export function BridgeSection({ view, selected, onSelect, manageFoldersHref, disabled = false, loading = false, touch = false }: BridgeSectionProps) {
  const items = view.rows.map((row) => ({ value: row.bridgeId, disabled: disabled || row.disabled }));
  const tabStop = radioTabStop(items, selected);
  const [open, setOpen] = React.useState(false);
  const [showUnavailable, setShowUnavailable] = React.useState(false);
  const select = (bridgeId: string) => {
    const item = items.find((i) => i.value === bridgeId);
    if (item && !item.disabled && bridgeId !== selected) onSelect(bridgeId);
    if (item && !item.disabled) setOpen(false);
  };
  const current = view.rows.find((row) => row.bridgeId === selected);
  const available = view.rows.filter((row) => !row.disabled);
  const unavailable = view.rows.filter((row) => row.disabled);

  const renderRow = (row: BridgeRowsView['rows'][number]) => {
    const checked = row.bridgeId === selected;
    const rowDisabled = disabled || row.disabled;
    const statusId = `agent-panel-bridge-${row.bridgeId}-status`;
    return (
      <div
        key={row.bridgeId}
        role="radio"
        aria-checked={checked}
        aria-disabled={rowDisabled || undefined}
        aria-describedby={statusId}
        tabIndex={row.bridgeId === tabStop ? 0 : -1}
        data-radio-value={row.bridgeId}
        data-debug-id={`agent-panel-bridge-option-${row.bridgeId}`}
        data-status={row.status}
        onClick={() => select(row.bridgeId)}
        onKeyDown={(event) => {
          if (event.key === ' ' || event.key === 'Enter') {
            event.preventDefault();
            select(row.bridgeId);
          }
        }}
        title={row.folder || undefined}
        className={[
          'flex items-center gap-2.5 rounded-[var(--radius-sm)] px-3 outline-none focus-visible:shadow-focus',
          touch ? 'min-h-11' : 'min-h-9',
          rowDisabled ? 'cursor-not-allowed opacity-[0.45]' : 'cursor-pointer hover:bg-neutral-soft',
        ].filter(Boolean).join(' ')}
      >
        <span aria-hidden="true" className={`h-1.5 w-1.5 shrink-0 rounded-full ${STATUS_DOT[row.status]}`} />
        <Text as="span" role="code" className="min-w-0 flex-1 truncate text-primary">{row.label}</Text>
        {row.current ? <Badge data-debug-id="agent-panel-bridge-current">Current</Badge> : null}
        <Text as="span" role="caption" id={statusId} className={`shrink-0 ${row.status === 'no_folder' ? 'text-warning' : 'text-muted'}`}>
          {row.statusText}
        </Text>
        <span className="w-4 shrink-0">{checked ? <Icon name="check" size="sm" className="text-accent" /> : null}</span>
      </div>
    );
  };

  return (
    <AgentPanelSection id="bridge" label="Runs on">
      {view.rows.length === 0 ? (
        <Text role="body-sm" tone="muted">
          {loading ? 'Loading bridges…' : 'No bridges yet.'}
        </Text>
      ) : (
        <>
          <button
            type="button"
            aria-expanded={open}
            aria-controls="agent-panel-bridge-list"
            data-debug-id="agent-panel-bridge-picker"
            disabled={disabled}
            onClick={() => setOpen((v) => !v)}
            className={`flex w-full items-center gap-3 rounded-[var(--radius-md)] border border-subtle bg-surface-raised px-3 text-left hover:border-strong focus-visible:outline-none focus-visible:shadow-focus disabled:opacity-[0.45] ${touch ? 'min-h-12' : 'min-h-11'}`}
          >
            <Icon name="device" size={16} className="shrink-0 text-muted" />
            <span className="flex min-w-0 flex-1 flex-col py-1.5">
              <Text as="span" role="code" className="truncate text-primary">{current?.label || 'Choose a bridge'}</Text>
              {current?.folder ? <Text as="span" role="code-sm" tone="muted" className="truncate" title={current.folder}>{current.folder}</Text> : null}
            </span>
            {current ? (
              <Text as="span" role="caption" className={`flex shrink-0 items-center gap-1.5 ${current.status === 'no_folder' ? 'text-warning' : 'text-muted'}`}>
                <span aria-hidden="true" className={`h-1.5 w-1.5 rounded-full ${STATUS_DOT[current.status]}`} />
                {current.status === 'connected' ? 'Connected' : current.statusText}
              </Text>
            ) : null}
            <Icon name={open ? 'chevron-up' : 'chevron-down'} size={14} className="shrink-0 text-faint" />
          </button>
          <div id="agent-panel-bridge-list" hidden={!open} className={open ? 'flex flex-col gap-1' : 'hidden'}>
            <div className="flex items-center justify-between px-3 pt-1">
              <Text as="span" role="caption" tone="muted" data-debug-id="agent-panel-bridge-count">{view.header}</Text>
            </div>
            <div
              role="radiogroup"
              aria-labelledby="agent-panel-bridge-heading"
              aria-disabled={disabled || undefined}
              onKeyDown={radioGroupKeyDown(items, selected, select)}
              className="flex flex-col"
            >
              {available.map(renderRow)}
              {unavailable.length > 0 ? (
                <>
                  <button
                    type="button"
                    aria-expanded={showUnavailable}
                    data-debug-id="agent-panel-bridge-unavailable-toggle"
                    onClick={() => setShowUnavailable((v) => !v)}
                    className={`flex items-center gap-2 rounded-[var(--radius-sm)] px-3 text-left text-caption text-muted hover:bg-neutral-soft hover:text-primary ${touch ? 'min-h-11' : 'min-h-8'}`}
                  >
                    {unavailable.length} unavailable {unavailable.length === 1 ? 'bridge' : 'bridges'}
                    <Icon name={showUnavailable ? 'chevron-up' : 'chevron-down'} size={12} className="ml-auto" />
                  </button>
                  <div hidden={!showUnavailable} className={showUnavailable ? 'flex flex-col' : 'hidden'}>{unavailable.map(renderRow)}</div>
                </>
              ) : null}
            </div>
            <Text role="caption" tone="muted" data-debug-id="agent-panel-bridge-help" className="px-3 pb-1">
              A bridge needs this project&apos;s folder to run the agent.
              {manageFoldersHref ? (
                <>
                  {' '}
                  <Link href={manageFoldersHref} data-debug-id="agent-panel-bridge-manage-folders" className={touch ? 'inline-flex min-h-11 items-center' : ''}>
                    Manage project folders
                  </Link>
                </>
              ) : null}
            </Text>
          </div>
        </>
      )}
    </AgentPanelSection>
  );
}

export default BridgeSection;
