/**
 * CollectionPage — the one frame for pages that list a collection of records.
 * ------------------------------------------------------------------
 * Purpose: Apps, Actions, Projects, Knowledge, Issues and Task chains share one
 * layout: the serif page title, underline tabs for the collection's main status,
 * and icon-only buttons at the right end of the tab row (search, filter, list/grid
 * toggle, add). The records sit underneath as cards in a grid. Each page designs its
 * own card around what its list API returns; this file owns only the frame, the grid
 * and the card surface so those pages stay consistent.
 *
 * Pieces:
 *   - `CollectionPage`         the frame (wraps `PageShell`).
 *   - `CollectionGrid`         the responsive card grid (or one column in list view).
 *   - `CollectionCard`         a clickable card surface; `CollectionCardTitle` is its link.
 *   - `CollectionTile`         the document-style preview tile for `variant="tile"` cards.
 *   - `CollectionFilterGroup` / `CollectionFilterOption`   rows inside the filter popover.
 *   - `useCollectionView`      the remembered grid/list choice per page.
 *
 * Accessibility: tabs are a real tablist; every icon button carries a label; the
 * search field gets focus when it opens and Escape closes it; the whole card is
 * clickable for the pointer, while keyboard users reach the card's title link.
 *
 * Layer: composite. Tokens only; the grid's column minimums live in CollectionPage.css.
 */
import React from 'react';
import './CollectionPage.css';
import { PageShell, type PageShellWidth } from './PageShell';
import type { Crumb } from './Breadcrumbs';
import { Popover } from './Popover';
import { Menu, MenuItem } from './Menu';
import { Tabs, TabsList, Tab } from './Tabs';
import { IconButton } from '../primitives/IconButton';
import { Input } from '../primitives/Input';
import { Icon } from '../primitives/Icon';
import type { RootClassNameProps } from '../types';

export type CollectionView = 'grid' | 'list';

export interface CollectionTab {
  value: string;
  label: React.ReactNode;
  debugId?: string;
  disabled?: boolean;
}

export interface CollectionPageProps extends RootClassNameProps {
  /** The page's `<h1>`. */
  title: React.ReactNode;
  /** Prefix for the frame's own `data-debug-id`s, e.g. `issues` → `issues-search-toggle`. */
  debugIdPrefix: string;
  breadcrumbs?: Crumb[];
  description?: React.ReactNode;
  width?: PageShellWidth;

  /** Underline tabs for the collection's main status. */
  tabs?: CollectionTab[];
  activeTab?: string;
  onTabChange?: (value: string) => void;
  tabsLabel?: string;

  /** Search, behind the search icon. A non-empty query keeps the field open. */
  searchQuery?: string;
  onSearchChange?: (query: string) => void;
  searchPlaceholder?: string;
  /** `data-debug-id` for the search input. Defaults to `<prefix>-search-input`. */
  searchDebugId?: string;

  /** Filter popover content (`CollectionFilterGroup`s). Omit for no filter button. */
  filters?: React.ReactNode;
  /** How many filters are set; shown on the filter button. */
  activeFilterCount?: number;
  /** Clears every filter; shown at the foot of the popover when filters are set. */
  onClearFilters?: () => void;

  /** Grid/list toggle. Omit `onViewChange` for no toggle. */
  view?: CollectionView;
  onViewChange?: (view: CollectionView) => void;

  /** The add button. */
  addLabel?: string;
  onAdd?: () => void;
  addDisabled?: boolean;

  /** Extra icon buttons, placed before the add button. */
  extraActions?: React.ReactNode;

  /** Notices, banners or bulk bars rendered between the tab row and the grid. */
  notice?: React.ReactNode;

  loading?: boolean;
  error?: React.ReactNode | boolean;
  children?: React.ReactNode;
}

export function CollectionPage({
  title,
  debugIdPrefix,
  breadcrumbs,
  description,
  width = 'content',
  tabs,
  activeTab,
  onTabChange,
  tabsLabel,
  searchQuery,
  onSearchChange,
  searchPlaceholder = 'Search…',
  searchDebugId,
  filters,
  activeFilterCount = 0,
  onClearFilters,
  view,
  onViewChange,
  addLabel,
  onAdd,
  addDisabled,
  extraActions,
  notice,
  loading,
  error,
  className,
  children,
}: CollectionPageProps) {
  const p = debugIdPrefix;
  const [searchOpen, setSearchOpen] = React.useState(Boolean(searchQuery));
  const searchRef = React.useRef<HTMLInputElement | null>(null);
  const showSearch = onSearchChange !== undefined && (searchOpen || Boolean(searchQuery));

  React.useEffect(() => {
    if (searchOpen) searchRef.current?.focus();
  }, [searchOpen]);

  const toggleSearch = () => {
    if (showSearch) {
      onSearchChange?.('');
      setSearchOpen(false);
    } else {
      setSearchOpen(true);
    }
  };

  const hasTabs = Boolean(tabs && tabs.length > 0 && onTabChange);
  const titleText = typeof title === 'string' ? title.toLowerCase() : 'items';

  return (
    <PageShell
      title={title}
      breadcrumbs={breadcrumbs}
      description={description}
      width={width}
      rhythm="banded"
      loading={loading}
      error={error}
      className={['ui-collection-page', className].filter(Boolean).join(' ')}
    >
      <div data-debug-id={`${p}-toolbar`} className="flex min-w-0 flex-wrap items-end justify-between gap-x-3 gap-y-1 border-b border-subtle">
        {hasTabs ? (
          <Tabs value={activeTab ?? ''} onChange={onTabChange!} className="ui-collection-tabs min-w-0 max-w-full">
            <TabsList label={tabsLabel ?? `Filter ${titleText}`} className="border-b-0">
              {tabs!.map((tab) => (
                <Tab key={tab.value} value={tab.value} disabled={tab.disabled} data-debug-id={tab.debugId ?? `${p}-tab-${tab.value || 'all'}`}>
                  <span className="whitespace-nowrap">{tab.label}</span>
                </Tab>
              ))}
            </TabsList>
          </Tabs>
        ) : <div />}
        <div className="flex shrink-0 items-center gap-0.5 pb-1">
          {onSearchChange !== undefined ? (
            <IconButton
              icon="search"
              size="sm"
              label={showSearch ? 'Close search' : `Search ${titleText}`}
              pressed={showSearch}
              onClick={toggleSearch}
              data-debug-id={`${p}-search-toggle`}
            />
          ) : null}
          {filters ? (
            <span className="relative inline-flex">
              <Popover
                label="Filters"
                align="end"
                className="w-72 p-1.5"
                trigger={
                  <IconButton
                    icon="filter"
                    size="sm"
                    label={activeFilterCount > 0 ? `Filters, ${activeFilterCount} set` : 'Filters'}
                    pressed={activeFilterCount > 0}
                    data-debug-id={`${p}-filter-toggle`}
                  />
                }
              >
                <div data-debug-id={`${p}-filter-panel`} className="flex flex-col">
                  {filters}
                  {onClearFilters && activeFilterCount > 0 ? (
                    <div className="flex justify-end border-t border-subtle px-1.5 pt-2 pb-1">
                      <button
                        type="button"
                        onClick={onClearFilters}
                        data-debug-id={`${p}-filter-clear`}
                        className="rounded-[var(--radius-md)] bg-neutral-soft px-2.5 py-1 text-label text-primary hover:bg-surface-raised focus-visible:shadow-focus focus-visible:outline-none"
                      >
                        Clear filters
                      </button>
                    </div>
                  ) : null}
                </div>
              </Popover>
              {activeFilterCount > 0 ? (
                <span aria-hidden="true" className="pointer-events-none absolute right-0.5 top-0.5 grid h-4 min-w-4 place-items-center rounded-pill bg-accent px-1 text-[length:var(--text-caption-size)] font-semibold leading-none text-accent-fg">
                  {activeFilterCount}
                </span>
              ) : null}
            </span>
          ) : null}
          {onViewChange ? (
            <IconButton
              icon={view === 'list' ? 'grid' : 'menu'}
              size="sm"
              label={view === 'list' ? 'Show as grid' : 'Show as list'}
              onClick={() => onViewChange(view === 'list' ? 'grid' : 'list')}
              data-debug-id={`${p}-view-toggle`}
            />
          ) : null}
          {extraActions}
          {onAdd ? (
            <IconButton
              icon="plus"
              size="sm"
              label={addLabel ?? 'New'}
              onClick={onAdd}
              disabled={addDisabled}
              data-debug-id={`${p}-add`}
            />
          ) : null}
        </div>
      </div>
      {showSearch ? (
        <Input
          ref={searchRef}
          value={searchQuery ?? ''}
          onChange={(value) => onSearchChange!(value)}
          onKeyDown={(event) => {
            if (event.key === 'Escape') {
              event.preventDefault();
              onSearchChange!('');
              setSearchOpen(false);
            }
          }}
          width="full"
          aria-label={searchPlaceholder}
          placeholder={searchPlaceholder}
          leading={<Icon name="search" size="sm" />}
          data-debug-id={searchDebugId ?? `${p}-search-input`}
        />
      ) : null}
      {notice}
      {children}
    </PageShell>
  );
}

export interface CollectionGridProps extends RootClassNameProps {
  /** Card width the page's content is designed for. */
  columns?: 'sm' | 'md' | 'lg' | 'xl';
  view?: CollectionView;
  /** Wider gaps, for frameless tile cards. */
  loose?: boolean;
  label?: string;
  'data-debug-id'?: string;
  children?: React.ReactNode;
}

export function CollectionGrid({ columns = 'md', view = 'grid', loose = false, label, className, children, ...rest }: CollectionGridProps) {
  return (
    <ul
      aria-label={label}
      data-columns={columns}
      data-view={view}
      data-loose={loose && view === 'grid' ? 'true' : undefined}
      data-debug-id={rest['data-debug-id']}
      className={['ui-collection-grid', className].filter(Boolean).join(' ')}
    >
      {children}
    </ul>
  );
}

interface CardCtx { href?: string; onOpen?: () => void }
const CollectionCardContext = React.createContext<CardCtx>({});

export interface CollectionCardProps extends RootClassNameProps {
  /** Where the card goes. Also the title link's href. */
  href?: string;
  /** Called instead of following `href` on a plain click. */
  onOpen?: () => void;
  active?: boolean;
  /** `surface` (default) is a framed card; `tile` is a frameless preview tile + text. */
  variant?: 'surface' | 'tile';
  /** Keeps the card mounted (its queries keep running) while it is filtered out. */
  hidden?: boolean;
  'data-debug-id'?: string;
  children?: React.ReactNode;
  [dataAttr: `data-${string}`]: string | undefined;
}

/**
 * A clickable card. Clicking anywhere opens it, except on an element marked
 * `data-row-control` (buttons, toggles, links inside the card), which keep their own
 * behaviour. Put a `CollectionCardTitle` inside so keyboard users have a link.
 */
export function CollectionCard({ href, onOpen, active = false, variant = 'surface', className, children, ...rest }: CollectionCardProps) {
  const open = () => {
    if (onOpen) onOpen();
    else if (href) window.location.hash = href.replace(/^#/, '');
  };
  function onClick(event: React.MouseEvent) {
    if (event.defaultPrevented || event.button !== 0) return;
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    const target = event.target as HTMLElement;
    if (target.closest('[data-row-control], a, button, input, select, textarea, label')) return;
    event.preventDefault();
    open();
  }
  return (
    <li
      {...rest}
      data-active={active ? 'true' : undefined}
      data-variant={variant}
      onClick={onClick}
      className={['ui-collection-card', className].filter(Boolean).join(' ')}
    >
      <CollectionCardContext.Provider value={{ href, onOpen }}>{children}</CollectionCardContext.Provider>
    </li>
  );
}

export interface CollectionCardTitleProps extends RootClassNameProps {
  children?: React.ReactNode;
  /** Clamp to two lines instead of one. */
  lines?: 1 | 2;
  'data-debug-id'?: string;
}

/** The card's title, as the link that opens it. */
export function CollectionCardTitle({ children, lines = 1, className, ...rest }: CollectionCardTitleProps) {
  const { href, onOpen } = React.useContext(CollectionCardContext);
  const clamp = lines === 2 ? '[display:-webkit-box] [-webkit-box-orient:vertical] [-webkit-line-clamp:2] overflow-hidden' : 'truncate';
  return (
    <a
      href={href || '#'}
      data-debug-id={rest['data-debug-id']}
      onClick={(event) => {
        if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey || event.button !== 0) return;
        if (!onOpen) return;
        event.preventDefault();
        onOpen();
      }}
      className={['block min-w-0 rounded-[var(--radius-sm)] text-title text-primary no-underline outline-none focus-visible:outline-none', clamp, className].filter(Boolean).join(' ')}
    >
      {children}
    </a>
  );
}

/**
 * The document-style preview tile used by `variant="tile"` cards. It is a picture of
 * the content, so it is hidden from assistive tech: the card's title link and meta
 * line underneath carry the same information once.
 */
export function CollectionTile({ children, className }: { children?: React.ReactNode; className?: string }) {
  return (
    <div aria-hidden="true" className={['ui-collection-tile', className].filter(Boolean).join(' ')}>
      <div className="ui-collection-tile-sheet">{children}</div>
    </div>
  );
}

/** A card's bottom row, above a hairline. */
export function CollectionCardFooter({ children, className }: { children?: React.ReactNode; className?: string }) {
  return (
    <div className={['ui-collection-card-footer text-body-sm text-muted', className].filter(Boolean).join(' ')}>
      {children}
    </div>
  );
}

export interface CollectionFilterGroupProps {
  label: string;
  /** Short note on the right of the label, e.g. which list it narrows. */
  hint?: React.ReactNode;
  children?: React.ReactNode;
}

/** One labelled group of options in the filter popover. */
export function CollectionFilterGroup({ label, hint, children }: CollectionFilterGroupProps) {
  const id = React.useId();
  return (
    <div role="group" aria-labelledby={id} className="flex flex-col gap-0.5 border-t border-subtle py-1.5 first:border-t-0 first:pt-0.5">
      <div className="flex items-center justify-between gap-2 px-2 py-1">
        <span id={id} className="text-overline uppercase text-faint">{label}</span>
        {hint ? <span className="text-caption text-faint">{hint}</span> : null}
      </div>
      {children}
    </div>
  );
}

export interface CollectionFilterOptionProps {
  selected: boolean;
  onSelect: () => void;
  children?: React.ReactNode;
  'data-debug-id'?: string;
  disabled?: boolean;
}

/** One option row: selected rows are accent-coloured with a check. */
export function CollectionFilterOption({ selected, onSelect, children, disabled, ...rest }: CollectionFilterOptionProps) {
  return (
    <button
      type="button"
      aria-pressed={selected}
      disabled={disabled}
      onClick={onSelect}
      data-debug-id={rest['data-debug-id']}
      className={[
        'flex min-h-8 w-full items-center justify-between gap-2 rounded-[var(--radius-md)] px-2 text-left text-body-sm',
        'hover:bg-surface-raised focus-visible:shadow-focus focus-visible:outline-none disabled:cursor-not-allowed disabled:opacity-50',
        selected ? 'text-accent' : 'text-primary',
      ].join(' ')}
    >
      <span className="min-w-0 truncate">{children}</span>
      {selected ? <Icon name="check" size="sm" /> : null}
    </button>
  );
}

export interface CollectionCardAction {
  label: string;
  onClick: () => void;
  danger?: boolean;
  disabled?: boolean;
  debugId?: string;
}

export interface CollectionCardMenuProps {
  /** Accessible name, e.g. "Actions for Bot stops replying". */
  label: string;
  actions: CollectionCardAction[];
  'data-debug-id'?: string;
}

/** The card's overflow menu: a small icon button that never opens the card. */
export function CollectionCardMenu({ label, actions, ...rest }: CollectionCardMenuProps) {
  if (actions.length === 0) return null;
  return (
    <span data-row-control className="-my-1 -mr-1 shrink-0">
      <Menu
        label={label}
        align="end"
        trigger={<IconButton icon="more-horizontal" size="sm" label={label} data-debug-id={rest['data-debug-id']} />}
      >
        {actions.map((action) => (
          <MenuItem key={action.label} danger={action.danger} disabled={action.disabled} data-debug-id={action.debugId} onClick={action.onClick}>
            {action.label}
          </MenuItem>
        ))}
      </Menu>
    </span>
  );
}

const VIEW_KEY_PREFIX = 'ninjy.collection-view.';

/** The grid/list choice for one page, remembered in localStorage. */
export function useCollectionView(page: string, initial: CollectionView = 'grid'): [CollectionView, (view: CollectionView) => void] {
  const key = VIEW_KEY_PREFIX + page;
  const [view, setView] = React.useState<CollectionView>(() => {
    try {
      const saved = globalThis.localStorage?.getItem(key);
      return saved === 'list' || saved === 'grid' ? saved : initial;
    } catch {
      return initial;
    }
  });
  const update = React.useCallback((next: CollectionView) => {
    setView(next);
    try { globalThis.localStorage?.setItem(key, next); } catch { /* storage unavailable */ }
  }, [key]);
  return [view, update];
}

export default CollectionPage;
