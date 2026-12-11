import React from 'react';
import { Icon, Menu, type IconName } from '@ui';
import { VaultText } from '../vault/VaultText';
import { chromeIconButtonSizeClass } from '../shell/shellChrome';
import { maskVaultArmored } from '../../utils/vaultContent';
import {
  NEW_TAB_ID,
  auxTabTitle,
  type AuxTab,
  type AuxTabKind,
} from '../../store/auxTabId';

export const AUX_TAB_ICONS: Record<AuxTabKind, IconName> = {
  files: 'folder',
  vcs: 'git-branch',
  tasks: 'tasks',
  shell: 'terminal',
  agentPty: 'bot',
  preview: 'eye',
  subagentChat: 'chat',
  artifact: 'file',
  ticket: 'tasks',
  browser: 'globe',
};

export const AUX_TAB_DRAG_MIME = 'application/x-heimdall-aux-tab';

export interface AuxTabStripProps {
  /** Stable key of the tree (debug ids only). */
  treeKey: string;
  tabs: AuxTab[];
  activeTabId: string | undefined;
  onSelectTab: (tabId: string) => void;
  onCloseTab: (tabId: string) => void;
  onOpenNewTab: () => void;
  onMoveTab?: (tabId: string, toIndex: number) => void;
  /** ⋮ menu content for the active tab (rendered by the dock). */
  menuContent?: React.ReactNode;
  isMaximized?: boolean;
  onToggleMaximize?: () => void;
  onCloseDock: () => void;
  /** Optional status dot per tab (e.g. a PTY/sub-agent runtime state). */
  renderTabStatus?: (tab: AuxTab) => React.ReactNode;
  isMobile?: boolean;
  /** Right padding reserving the fixed top-right window cluster (px). */
  reserveRight?: number;
  /** Left padding reserving the fixed top-left window cluster (px). */
  reserveLeft?: number;
}

/**
 * The aux dock's ONE tab strip: tabs (title, icon, status dot, close), `+`
 * new-tab launcher, the ⋮ menu for the active tab, maximize and close. There
 * are no split controls inside the aux (Jetski parity).
 */
export function AuxTabStrip({
  treeKey,
  tabs,
  activeTabId,
  onSelectTab,
  onCloseTab,
  onOpenNewTab,
  onMoveTab,
  menuContent,
  isMaximized = false,
  onToggleMaximize,
  onCloseDock,
  renderTabStatus,
  isMobile = false,
  reserveLeft = 0,
  reserveRight = 0,
}: AuxTabStripProps) {
  const [menuOpen, setMenuOpen] = React.useState(false);
  const showNewTabPill = activeTabId === NEW_TAB_ID || tabs.length === 0;
  const canReorder = Boolean(onMoveTab) && !isMobile;
  const [dragId, setDragId] = React.useState<string | null>(null);
  const [dropIndex, setDropIndex] = React.useState<number | null>(null);
  const scrollRef = React.useRef<HTMLDivElement | null>(null);
  const [fade, setFade] = React.useState({ left: false, right: false });

  const updateFade = React.useCallback(() => {
    const el = scrollRef.current;
    if (!el) return;
    const left = el.scrollLeft > 2;
    const right = el.scrollLeft + el.clientWidth < el.scrollWidth - 2;
    setFade((f) => (f.left === left && f.right === right ? f : { left, right }));
  }, []);

  React.useEffect(() => {
    updateFade();
    const el = scrollRef.current;
    if (!el || typeof ResizeObserver === 'undefined') return;
    const ro = new ResizeObserver(updateFade);
    ro.observe(el);
    return () => ro.disconnect();
  }, [updateFade, tabs.length]);

  // Keep the active tab in view when it changes (opened from elsewhere, or selected off-screen).
  React.useEffect(() => {
    const el = scrollRef.current;
    if (!el || !activeTabId) return;
    const node = Array.from(el.querySelectorAll<HTMLElement>('[data-tab-id]')).find((n) => n.dataset.tabId === activeTabId);
    node?.scrollIntoView?.({ block: 'nearest', inline: 'nearest' });
  }, [activeTabId]);

  // A vertical mouse wheel scrolls the strip sideways (trackpads already scroll on x).
  React.useEffect(() => {
    const el = scrollRef.current;
    if (!el) return;
    const onWheel = (e: WheelEvent) => {
      if (Math.abs(e.deltaY) <= Math.abs(e.deltaX) || el.scrollWidth <= el.clientWidth) return;
      e.preventDefault();
      el.scrollLeft += e.deltaY;
    };
    el.addEventListener('wheel', onWheel, { passive: false });
    return () => el.removeEventListener('wheel', onWheel);
  }, []);

  const endDrag = () => {
    setDragId(null);
    setDropIndex(null);
  };

  return (
    <div
      data-debug-id={`aux-tab-strip-${treeKey}`}
      // Same height as the chat header and the fixed top-right cluster, so the
      // strip's controls share one centre line with the side-panel toggle.
      className={`flex h-12 shrink-0 select-none items-stretch justify-between border-b border-subtle bg-surface px-1`}
      style={reserveLeft || reserveRight ? {
        ...(reserveLeft ? { paddingLeft: reserveLeft } : {}),
        ...(reserveRight ? { paddingRight: reserveRight } : {}),
      } : undefined}
    >
      <div className="relative flex min-w-0 flex-1">
      <div
        ref={scrollRef}
        role="tablist"
        aria-label="Aux tabs"
        onScroll={updateFade}
        className={`no-scrollbar flex min-w-0 flex-1 items-stretch overflow-x-auto overscroll-x-contain ${isMobile ? 'snap-x snap-proximity' : ''}`}
      >
        {tabs.map((tab, index) => {
          const isActive = tab.id === activeTabId;
          // A ticket title can be a sealed vault token: decrypt it for display and
          // never put the ciphertext in a tooltip or an accessible name.
          const title = auxTabTitle(tab);
          const plainTitle = maskVaultArmored(title);
          const dropBefore = dragId !== null && dropIndex === index && dragId !== tab.id;
          // On a phone only the active tab carries a close button, so a swipe through the strip never closes one.
          const showClose = !isMobile || isActive;
          return (
            <div
              key={tab.id}
              role="tab"
              aria-selected={isActive}
              data-debug-id={`aux-tab-${tab.id}`}
              data-tab-id={tab.id}
              data-dragging={dragId === tab.id ? 'true' : undefined}
              draggable={canReorder}
              onDragStart={(e) => {
                if (!canReorder) return;
                e.dataTransfer.effectAllowed = 'move';
                e.dataTransfer.setData(AUX_TAB_DRAG_MIME, tab.id);
                e.dataTransfer.setData('text/plain', tab.id);
                setDragId(tab.id);
              }}
              onDragOver={(e) => {
                if (!onMoveTab || !canReorder) return;
                e.preventDefault();
                e.dataTransfer.dropEffect = 'move';
                if (dropIndex !== index) setDropIndex(index);
              }}
              onDrop={(e) => {
                const dragged = e.dataTransfer.getData(AUX_TAB_DRAG_MIME) || dragId;
                if (dragged && dragged !== tab.id && onMoveTab) {
                  e.preventDefault();
                  onMoveTab(dragged, index);
                }
                endDrag();
              }}
              onDragEnd={endDrag}
              onClick={() => onSelectTab(tab.id)}
              onMouseDown={(e) => {
                if (e.button === 1) {
                  e.preventDefault();
                  onCloseTab(tab.id);
                }
              }}
              title={plainTitle}
              className={`group relative flex max-w-[200px] shrink-0 cursor-pointer items-center gap-2 transition-colors ${
                isMobile ? 'snap-start pl-3 pr-1 text-sm' : 'pl-3 pr-1.5 text-body-sm'
              } ${isActive ? 'font-medium text-primary' : 'text-muted hover:text-primary'} ${
                dragId === tab.id ? 'bg-neutral-soft opacity-50' : ''
              } ${canReorder ? 'active:cursor-grabbing' : ''}`}
            >
              {dropBefore ? (
                <span aria-hidden="true" className="pointer-events-none absolute inset-y-2 -left-px w-0.5 rounded-full bg-accent" />
              ) : null}
              <Icon
                name={AUX_TAB_ICONS[tab.content.type] || 'file'}
                size={isMobile ? 14 : 13}
                className="shrink-0 text-faint"
              />
              {renderTabStatus ? renderTabStatus(tab) : null}
              <VaultText value={title} className="truncate" />
              {showClose ? (
                <button
                  type="button"
                  aria-label={`Close ${plainTitle}`}
                  data-debug-id={`aux-tab-close-${tab.id}`}
                  onClick={(e) => {
                    e.stopPropagation();
                    onCloseTab(tab.id);
                  }}
                  className={`grid shrink-0 place-items-center rounded text-muted hover:bg-neutral-soft hover:text-primary focus-visible:opacity-100 ${
                    isMobile ? 'h-11 w-9' : `h-5 w-5 ${isActive ? 'opacity-100' : 'opacity-0 group-hover:opacity-100'}`
                  }`}
                >
                  <Icon name="close" size={isMobile ? 14 : 11} />
                </button>
              ) : (
                <span className="w-1" aria-hidden="true" />
              )}
              <span
                aria-hidden="true"
                className={`pointer-events-none absolute inset-x-2.5 bottom-0 h-0.5 rounded-full ${isActive ? 'bg-accent' : 'bg-transparent'}`}
              />
            </div>
          );
        })}

        {showNewTabPill ? (
          <div
            role="tab"
            aria-selected={true}
            data-debug-id={`aux-tab-${NEW_TAB_ID}`}
            className={`relative flex shrink-0 items-center gap-1.5 px-3 font-medium text-primary ${isMobile ? 'text-sm' : 'text-body-sm'}`}
          >
            <Icon name="plus" size={12} className="shrink-0 text-faint" />
            <span>New Tab</span>
            <span aria-hidden="true" className="pointer-events-none absolute inset-x-2.5 bottom-0 h-0.5 rounded-full bg-accent" />
            {tabs.length > 0 ? (
              <button
                type="button"
                aria-label="Close New Tab"
                data-debug-id={`aux-tab-close-${NEW_TAB_ID}`}
                onClick={() => onCloseTab(NEW_TAB_ID)}
                className={`grid shrink-0 place-items-center rounded text-muted hover:bg-neutral-soft hover:text-primary ${isMobile ? '-mr-2 h-11 w-10' : 'ml-0.5 h-4 w-4'}`}
              >
                <Icon name="close" size={isMobile ? 14 : 10} />
              </button>
            ) : null}
          </div>
        ) : null}

        <button
          type="button"
          onClick={onOpenNewTab}
          title="New Tab (+)"
          aria-label="Open new tab"
          data-debug-id={`aux-new-tab-btn-${treeKey}`}
          className={`grid ${isMobile ? 'h-11 w-11 rounded-full' : 'h-7 w-7 rounded-md'} shrink-0 place-items-center self-center text-muted transition-colors hover:bg-neutral-soft hover:text-primary`}
        >
          <Icon name="plus" size={isMobile ? 18 : 14} />
        </button>
      </div>
      {fade.left ? <span aria-hidden="true" className="pointer-events-none absolute inset-y-0 left-0 w-6 bg-gradient-to-r from-[var(--color-surface)] to-transparent" /> : null}
      {fade.right ? <span aria-hidden="true" className="pointer-events-none absolute inset-y-0 right-0 w-8 bg-gradient-to-l from-[var(--color-surface)] to-transparent" /> : null}
      </div>

      <div className="ml-1 flex shrink-0 items-center gap-1 border-l border-subtle pl-1">
        <Menu
          align="end"
          label="Tab options"
          open={menuOpen}
          onOpenChange={setMenuOpen}
          className="w-60 max-w-[calc(100vw-2rem)] z-50"
          trigger={
            <button
              type="button"
              title="More options"
              aria-label="Tab options"
              data-debug-id={`aux-overflow-menu-btn-${treeKey}`}
              className={`grid ${chromeIconButtonSizeClass(isMobile)} place-items-center text-muted hover:bg-neutral-soft hover:text-primary`}
            >
              <Icon name="more-vertical" size={isMobile ? 20 : 16} />
            </button>
          }
        >
          {menuContent}
        </Menu>
        {onToggleMaximize && !isMobile ? (
          <button
            type="button"
            onClick={onToggleMaximize}
            title={isMaximized ? 'Restore side panel' : 'Maximize side panel'}
            aria-label={isMaximized ? 'Restore side panel' : 'Maximize side panel'}
            data-debug-id={`aux-maximize-btn-${treeKey}`}
            className={`grid ${chromeIconButtonSizeClass(false)} place-items-center transition-colors ${
              isMaximized ? 'bg-accent/15 text-accent' : 'text-muted hover:bg-neutral-soft hover:text-primary'
            }`}
          >
            <Icon name={isMaximized ? 'minimize' : 'maximize'} size={15} />
          </button>
        ) : null}
        {/* Desktop: the workspace top bar's toggle closes the dock. The mobile
            full-screen sheet covers that bar, so it keeps its own close. */}
        {isMobile ? (
        <button
          type="button"
          onClick={onCloseDock}
          title="Close side panel"
          aria-label="Close side panel"
          data-debug-id={`aux-close-dock-btn-${treeKey}`}
          className={`grid ${chromeIconButtonSizeClass(isMobile)} place-items-center text-muted hover:bg-neutral-soft hover:text-primary`}
        >
          <Icon name="close" size={isMobile ? 18 : 15} />
        </button>
        ) : null}
      </div>
    </div>
  );
}

export default AuxTabStrip;
