/**
 * Artifact version UI for ArtifactViewer (REQ-ART-U2): a subtle header version
 * trigger opening a desktop popover or mobile bottom sheet, the banner shown on a
 * historical version (Jump to latest, Restore as new version), and the Compare
 * view (a line diff with the previous version).
 *
 * Ninjy DESIGN.md: neutral surfaces with 1px borders, the gold accent only on
 * active Compare/open states and focus rings, status colour always paired with a
 * sign and a word, >=44px targets, wrapping text so 360px never scrolls sideways.
 */
import { useMemo, useRef, useState } from 'react';
import { Button, Drawer, Icon, Modal, Popover, Spinner, useIsMobile, type SelectOption } from '@ui';
import { useFetchArtifactTextContentQuery, type ArtifactVersion } from '../../api/endpoints/artifacts';
import { diffTexts, normalizeJsonForDiff, type DiffLine } from '../../utils/textDiff';
import { formatVersionTime, versionSummaryText } from '../../utils/artifactVersions';
import { VaultText } from '../vault/VaultText';

/** The switcher's value for "follow the latest version". */
export const LATEST_VERSION_VALUE = 'latest';

function versionLabel(version: ArtifactVersion, latestNo: number | null): string {
  const time = formatVersionTime(version.createdAt);
  return `v${version.versionNo}${version.versionNo === latestNo ? ' (latest)' : ''}${time ? ` · ${time}` : ''}`;
}

/** Select options: "Latest" (follows new versions), then every version newest first. */
export function versionOptions(versions: ArtifactVersion[], latestNo: number | null): SelectOption[] {
  const latest = versions.find((v) => v.versionNo === latestNo) || versions[0];
  return [
    {
      value: LATEST_VERSION_VALUE,
      text: latest ? `Latest (v${latest.versionNo})` : 'Latest',
      label: (
        <span className="flex min-w-0 flex-col">
          <span className="text-primary">{latest ? `Latest (v${latest.versionNo})` : 'Latest'}</span>
          <span className="text-label text-muted">Updates when a new version is saved</span>
        </span>
      ),
    },
    ...versions.map((version) => {
      const summary = versionSummaryText(version);
      const text = versionLabel(version, latestNo);
      return {
        value: String(version.versionNo),
        text,
        label: (
          <span className="flex min-w-0 flex-col" data-debug-id={`artifact-version-option-${version.versionNo}`}>
            <span className="text-primary">{text}</span>
            {summary ? (
              <span className={`break-words text-label ${version.summaryLocked ? 'italic text-muted' : 'text-muted'}`}>{summary}</span>
            ) : null}
          </span>
        ),
      };
    }),
  ];
}

type VersionMenuProps = {
  versions: ArtifactVersion[];
  latestNo: number | null;
  /** The pinned version, or null when following the latest. */
  selectedNo: number | null;
  onSelect: (versionNo: number | null) => void;
  /** Compare is offered (comparable kind and a previous version exists). */
  canCompare: boolean;
  comparing: boolean;
  onToggleCompare: () => void;
  shownNo: number | null;
};

/**
 * Subtle header version button (`v3`, or `v1/3` when pinned to an older version)
 * that opens a Popover on desktop and a bottom-sheet Drawer on mobile (<768px).
 */
export function ArtifactVersionMenu({
  versions,
  latestNo,
  selectedNo,
  onSelect,
  canCompare,
  comparing,
  onToggleCompare,
  shownNo,
}: VersionMenuProps) {
  const [open, setOpen] = useState(false);
  const isMobile = useIsMobile();
  const triggerRef = useRef<HTMLButtonElement | null>(null);

  const shown = versions.find((v) => v.versionNo === shownNo) || null;
  const shownSummary = shown ? versionSummaryText(shown) : '';
  const historical = selectedNo != null && latestNo != null && selectedNo < latestNo;
  const triggerText = shownNo != null ? (historical && latestNo != null ? `v${shownNo}/${latestNo}` : `v${shownNo}`) : 'Versions';
  const triggerAriaLabel = shownNo != null
    ? (selectedNo == null
        ? `Version v${shownNo} (latest). Choose version`
        : `Version v${shownNo}${latestNo != null && shownNo < latestNo ? ` of v${latestNo}` : ''} (pinned). Choose version`)
    : 'Choose version';
  const triggerTitle = shownNo != null
    ? (shownSummary && !shown?.summaryLocked ? `v${shownNo} — ${shownSummary}` : `Version v${shownNo}`)
    : 'Choose version';

  const triggerToneClass = open || comparing
    ? 'border-accent/40 bg-accent-soft text-accent'
    : historical
      ? 'border-subtle bg-surface-raised text-primary hover:bg-surface-hover'
      : 'border-transparent bg-transparent text-secondary hover:border-subtle hover:bg-surface-hover hover:text-primary';

  const triggerClass = [
    'inline-flex min-h-11 shrink-0 items-center gap-1 rounded-[var(--radius-md)] border px-2 text-body-sm font-medium tabular-nums',
    'transition-colors duration-fast focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-accent/40',
    triggerToneClass,
  ].join(' ');

  function pick(next: number | null) {
    onSelect(next);
    setOpen(false);
  }

  const latest = versions.find((v) => v.versionNo === latestNo) || versions[0];

  const selectorContent = (
    <div className="flex min-w-0 flex-col gap-1">
      {canCompare ? (
        <>
          <button
            type="button"
            data-debug-id="artifact-version-compare-btn"
            aria-pressed={comparing}
            aria-label={comparing ? `Hide changes from v${(shownNo || 2) - 1}` : `Compare with v${(shownNo || 2) - 1}`}
            onClick={() => {
              onToggleCompare();
              setOpen(false);
            }}
            className={`flex min-h-11 w-full items-center gap-2.5 rounded-[var(--radius-md)] px-3 py-2 text-left text-body-sm transition-colors duration-fast focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-accent/40 ${
              comparing ? 'bg-accent-soft font-medium text-accent' : 'text-primary hover:bg-surface-hover'
            }`}
          >
            <Icon name="layers" size={16} className="shrink-0" />
            <span className="min-w-0 flex-1 truncate">
              {comparing ? `Hide changes from v${(shownNo || 2) - 1}` : `Compare with v${(shownNo || 2) - 1}`}
            </span>
          </button>
          <div className="my-1 border-t border-subtle" />
        </>
      ) : null}
      <div role="listbox" aria-label="Artifact versions" className="flex min-w-0 flex-col gap-0.5">
        <button
          type="button"
          role="option"
          aria-selected={selectedNo == null}
          data-debug-id="artifact-version-option-latest"
          onClick={() => pick(null)}
          className={`flex min-h-11 w-full items-start gap-2 rounded-[var(--radius-md)] px-3 py-2 text-left transition-colors duration-fast focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-accent/40 ${
            selectedNo == null ? 'bg-surface-hover text-primary' : 'text-primary hover:bg-surface-hover'
          }`}
        >
          <span className="flex min-w-0 flex-1 flex-col">
            <span className="text-body-sm font-medium text-primary">{latest ? `Latest (v${latest.versionNo})` : 'Latest'}</span>
            <span className="text-label text-muted">Updates when a new version is saved</span>
          </span>
          {selectedNo == null ? <Icon name="check" size={16} className="mt-0.5 shrink-0 text-accent" /> : null}
        </button>
        {versions.map((version) => {
          const summary = versionSummaryText(version);
          const text = versionLabel(version, latestNo);
          const isSelected = selectedNo === version.versionNo;
          return (
            <button
              key={version.versionNo}
              type="button"
              role="option"
              aria-selected={isSelected}
              data-debug-id={`artifact-version-option-${version.versionNo}`}
              onClick={() => pick(version.versionNo)}
              className={`flex min-h-11 w-full items-start gap-2 rounded-[var(--radius-md)] px-3 py-2 text-left transition-colors duration-fast focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-accent/40 ${
                isSelected ? 'bg-surface-hover text-primary' : 'text-primary hover:bg-surface-hover'
              }`}
            >
              <span className="flex min-w-0 flex-1 flex-col">
                <span className="text-body-sm font-medium text-primary">{text}</span>
                {summary ? (
                  <span className={`break-words text-label ${version.summaryLocked ? 'italic text-muted' : 'text-muted'}`}>{summary}</span>
                ) : null}
              </span>
              {isSelected ? <Icon name="check" size={16} className="mt-0.5 shrink-0 text-accent" /> : null}
            </button>
          );
        })}
      </div>
    </div>
  );

  const triggerButton = (
    <button
      ref={triggerRef}
      type="button"
      data-debug-id="artifact-version-trigger"
      aria-label={triggerAriaLabel}
      title={triggerTitle}
      className={triggerClass}
    >
      <span>{triggerText}</span>
      <Icon
        name="chevron-down"
        size={14}
        className={`shrink-0 transition-transform duration-fast ${open ? 'rotate-180' : ''}`}
      />
    </button>
  );

  if (isMobile) {
    return (
      <>
        <button
          ref={triggerRef}
          type="button"
          data-debug-id="artifact-version-trigger"
          aria-label={triggerAriaLabel}
          aria-haspopup="dialog"
          aria-expanded={open}
          title={triggerTitle}
          onClick={() => setOpen(true)}
          className={triggerClass}
        >
          <span>{triggerText}</span>
          <Icon
            name="chevron-down"
            size={14}
            className={`shrink-0 transition-transform duration-fast ${open ? 'rotate-180' : ''}`}
          />
        </button>
        <Drawer
          open={open}
          onOpenChange={setOpen}
          side="bottom"
          variant="sheet"
          title="Versions"
          returnFocusRef={triggerRef}
          data-debug-id="artifact-version-sheet"
        >
          <Drawer.Body className="flex min-w-0 flex-col p-2">
            {selectorContent}
          </Drawer.Body>
        </Drawer>
      </>
    );
  }

  return (
    <Popover
      open={open}
      onOpenChange={setOpen}
      align="end"
      side="bottom"
      label="Artifact versions"
      className="w-80 max-w-[calc(100vw-1rem)] bg-surface-raised p-2"
      trigger={triggerButton}
    >
      <div data-debug-id="artifact-version-popover" className="flex max-h-[min(26rem,60vh)] min-w-0 flex-col overflow-y-auto">
        {selectorContent}
      </div>
    </Popover>
  );
}

/** @deprecated Alias kept for backward compatibility; use ArtifactVersionMenu. */
export const ArtifactVersionBar = ArtifactVersionMenu;

type HistoricalBannerProps = {
  shown: ArtifactVersion | null;
  shownNo: number;
  latestNo: number;
  restoring: boolean;
  error: string;
  onJumpToLatest: () => void;
  onRestore: () => void;
};

/** Shown while a version older than the latest is open. Restore asks first. */
export function ArtifactHistoricalBanner({ shown, shownNo, latestNo, restoring, error, onJumpToLatest, onRestore }: HistoricalBannerProps) {
  const [confirming, setConfirming] = useState(false);
  const time = shown ? formatVersionTime(shown.createdAt) : '';
  const summary = shown ? versionSummaryText(shown) : '';
  return (
    <div
      data-debug-id="artifact-historical-banner"
      role="status"
      className="flex min-w-0 flex-col gap-2 border-b border-subtle bg-surface-raised px-3 py-2 sm:flex-row sm:items-center"
    >
      <div className="min-w-0 flex-1">
        <p className="break-words text-body-sm text-primary">
          <span className="font-medium">You're viewing v{shownNo}</span>
          {time ? <span className="text-muted">{` from ${time}`}</span> : null}
          <span className="text-muted">{`. The latest is v${latestNo}.`}</span>
        </p>
        {summary ? (
          <p
            data-debug-id="artifact-version-summary"
            className={`mt-0.5 break-words text-label ${shown?.summaryLocked ? 'italic text-muted' : 'text-muted'}`}
          >
            {summary}
          </p>
        ) : null}
      </div>
      <div className="flex flex-wrap gap-2">
        <Button data-debug-id="artifact-jump-latest-btn" variant="ghost" className="min-h-11" onClick={onJumpToLatest}>
          Jump to latest
        </Button>
        <Button
          data-debug-id="artifact-restore-btn"
          variant="secondary"
          className="min-h-11"
          loading={restoring}
          disabled={restoring}
          onClick={() => setConfirming(true)}
        >
          Restore as new version
        </Button>
      </div>
      {error ? (
        <p data-debug-id="artifact-restore-error" role="alert" className="basis-full break-words text-body-sm text-danger">
          {error}
        </p>
      ) : null}
      <Modal open={confirming} onOpenChange={setConfirming} title={`Restore v${shownNo}?`} size="sm" data-debug-id="artifact-restore-confirm">
        <Modal.Body className="flex flex-col gap-2 text-body-sm text-primary">
          <p>{`This saves v${shownNo}'s content as a new version, v${latestNo + 1}.`}</p>
          <p className="text-muted">{`Nothing is deleted: v${latestNo} and every earlier version stay in the history.`}</p>
        </Modal.Body>
        <Modal.Footer>
          <Button variant="ghost" className="min-h-11" onClick={() => setConfirming(false)}>Cancel</Button>
          <Button
            data-debug-id="artifact-restore-confirm-btn"
            variant="primary"
            className="min-h-11"
            onClick={() => { setConfirming(false); onRestore(); }}
          >
            {`Restore as v${latestNo + 1}`}
          </Button>
        </Modal.Footer>
      </Modal>
    </div>
  );
}

const SIGN: Record<DiffLine['kind'], string> = { add: '+', remove: '−', context: ' ' };
const SR_KIND: Record<DiffLine['kind'], string> = { add: 'Added: ', remove: 'Removed: ', context: '' };
const ROW_CLASS: Record<DiffLine['kind'], string> = {
  add: 'bg-success-soft',
  remove: 'bg-danger-soft',
  context: '',
};
const SIGN_CLASS: Record<DiffLine['kind'], string> = {
  add: 'text-success',
  remove: 'text-danger',
  context: 'text-muted',
};

function SkippedRow({ count }: { count: number }) {
  if (count <= 0) return null;
  return (
    <li data-debug-id="artifact-diff-skipped" className="border-y border-subtle bg-surface px-3 py-1 text-label text-muted">
      {`⋯ ${count} unchanged line${count === 1 ? '' : 's'}`}
    </li>
  );
}

type DiffViewProps = {
  oldText: string;
  newText: string;
  fromNo: number;
  toNo: number;
  json?: boolean;
  onClose?: () => void;
};

/** The line diff between two decrypted versions. Long lines wrap; nothing scrolls sideways. */
export function ArtifactDiffView({ oldText, newText, fromNo, toNo, json = false, onClose }: DiffViewProps) {
  const [fullFile, setFullFile] = useState(false);
  const diff = useMemo(() => {
    const a = json ? normalizeJsonForDiff(oldText) : oldText;
    const b = json ? normalizeJsonForDiff(newText) : newText;
    return diffTexts(a, b, fullFile ? Number.MAX_SAFE_INTEGER : undefined);
  }, [oldText, newText, json, fullFile]);

  return (
    <section data-debug-id="artifact-diff-view" aria-label={`Changes from v${fromNo} to v${toNo}`} className="flex min-w-0 flex-col">
      <div className="flex min-w-0 flex-wrap items-center gap-x-3 gap-y-1 border-b border-subtle px-3 py-2 text-body-sm">
        <span className="font-medium text-primary">{`v${fromNo} → v${toNo}`}</span>
        {!diff.tooLarge && !diff.identical ? (
          <span data-debug-id="artifact-diff-stats" className="text-muted">
            <span className="text-success">{`+${diff.added}`}</span>
            {' added, '}
            <span className="text-danger">{`−${diff.removed}`}</span>
            {' removed'}
          </span>
        ) : null}
        <div className="ml-auto flex items-center gap-1">
          {!diff.tooLarge && !diff.identical ? (
            <Button data-debug-id="artifact-diff-full-btn" variant="ghost" size="sm" className="min-h-11" onClick={() => setFullFile((on) => !on)}>
              {fullFile ? 'Show changes only' : 'Show full file'}
            </Button>
          ) : null}
          {onClose ? (
            <Button data-debug-id="artifact-diff-close-btn" variant="ghost" size="sm" className="min-h-11" onClick={onClose}>
              Done
            </Button>
          ) : null}
        </div>
      </div>
      {diff.tooLarge ? (
        <p data-debug-id="artifact-diff-too-large" className="m-3 rounded-[var(--radius-md)] border border-subtle bg-surface-raised px-3 py-2 text-body-sm text-muted">
          These versions are too large or too different to compare here. Download both to compare them.
        </p>
      ) : diff.identical ? (
        <p data-debug-id="artifact-diff-identical" className="m-3 text-body-sm text-muted">{`v${fromNo} and v${toNo} have the same content.`}</p>
      ) : (
        <ol data-debug-id="artifact-diff-lines" className="min-w-0 font-mono text-code-sm">
          {diff.hunks.map((hunk, h) => (
            <li key={h} className="list-none">
              <ol>
                <SkippedRow count={hunk.skippedBefore} />
                {hunk.lines.map((line, i) => (
                  <li
                    key={i}
                    data-diff-kind={line.kind}
                    className={`grid min-w-0 grid-cols-[2.75rem_1.25rem_minmax(0,1fr)] ${ROW_CLASS[line.kind]}`}
                  >
                    <span aria-hidden="true" className="select-none pr-2 text-right text-muted">{line.newNo ?? line.oldNo ?? ''}</span>
                    <span aria-hidden="true" className={`select-none text-center ${SIGN_CLASS[line.kind]}`}>{SIGN[line.kind]}</span>
                    <span className="whitespace-pre-wrap break-words pr-3 text-primary">
                      {SR_KIND[line.kind] ? <span className="sr-only">{SR_KIND[line.kind]}</span> : null}
                      {line.text || ' '}
                    </span>
                  </li>
                ))}
              </ol>
            </li>
          ))}
          <SkippedRow count={diff.skippedAfter} />
        </ol>
      )}
    </section>
  );
}

type CompareProps = {
  artifactId: string;
  fromNo: number;
  toNo: number;
  json: boolean;
  daemonUrl: string;
  clientToken: string;
  onClose?: () => void;
};

/** Fetches (and decrypts) both versions, then shows their diff. Exact versions only, never "latest". */
export function ArtifactVersionCompare({ artifactId, fromNo, toNo, json, daemonUrl, clientToken, onClose }: CompareProps) {
  const skip = !artifactId || !clientToken;
  const from = useFetchArtifactTextContentQuery({ artifactId, versionNo: fromNo, daemonUrl, clientToken }, { skip });
  const to = useFetchArtifactTextContentQuery({ artifactId, versionNo: toNo, daemonUrl, clientToken }, { skip });
  if (from.isFetching || to.isFetching) {
    return <Spinner size="lg" label="Loading versions to compare" className="m-4" />;
  }
  if (from.error || to.error) {
    return <div data-debug-id="artifact-diff-error" className="m-3 rounded-[var(--radius-md)] border border-subtle bg-surface-raised px-3 py-2 text-body-sm text-warning">Couldn't load both versions to compare.</div>;
  }
  const locked = [from.data, to.data].find((data) => data?.locked);
  if (locked) {
    return (
      <div data-debug-id="artifact-diff-locked" className="m-3 rounded-[var(--radius-md)] border border-subtle bg-surface-raised p-4 text-center">
        <VaultText value={String(locked.text || '')} />
      </div>
    );
  }
  return <ArtifactDiffView oldText={String(from.data?.text || '')} newText={String(to.data?.text || '')} fromNo={fromNo} toNo={toNo} json={json} onClose={onClose} />;
}
