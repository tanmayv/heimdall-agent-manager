/**
 * Artifact version UI for ArtifactViewer (REQ-ART-U2): the version switcher, the
 * banner shown on a historical version (Jump to latest, Restore as new version), and
 * the Compare view (a line diff with the previous version).
 *
 * Ninjy DESIGN.md: neutral surfaces with 1px borders (no shadows), the gold accent
 * only on the active Compare toggle and focus rings, status colour always paired with
 * a sign and a word, >=44px targets, wrapping text so 360px never scrolls sideways.
 */
import { useMemo, useState } from 'react';
import { Button, IconButton, Modal, Select, Spinner, type SelectOption } from '@ui';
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

type VersionBarProps = {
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

export function ArtifactVersionBar({ versions, latestNo, selectedNo, onSelect, canCompare, comparing, onToggleCompare, shownNo }: VersionBarProps) {
  const options = useMemo(() => versionOptions(versions, latestNo), [versions, latestNo]);
  const shown = versions.find((v) => v.versionNo === shownNo);
  const summary = shown ? versionSummaryText(shown) : '';
  return (
    <div
      data-debug-id="artifact-version-bar"
      role="group"
      aria-label="Artifact versions"
      className="flex min-w-0 flex-wrap items-center gap-2 border-b border-subtle bg-surface px-3 py-2"
    >
      <Select
        data-debug-id="artifact-version-select"
        aria-label="Version"
        value={selectedNo == null ? LATEST_VERSION_VALUE : String(selectedNo)}
        onChange={(value) => onSelect(value === LATEST_VERSION_VALUE ? null : Number(value))}
        options={options}
        mobileSheet
        className="min-w-0 max-w-full flex-1 sm:max-w-xs [&_button[role=combobox]]:min-h-11"
      />
      {canCompare ? (
        <IconButton
          data-debug-id="artifact-version-compare-btn"
          icon="layers"
          label={comparing ? `Hide changes from v${(shownNo || 2) - 1}` : `Compare with v${(shownNo || 2) - 1}`}
          pressed={comparing}
          onClick={onToggleCompare}
        />
      ) : null}
      {summary ? (
        <p
          data-debug-id="artifact-version-summary"
          className={`min-w-0 basis-full break-words text-body-sm ${shown?.summaryLocked ? 'italic text-muted' : 'text-muted'}`}
        >
          {summary}
        </p>
      ) : null}
    </div>
  );
}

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
  return (
    <div
      data-debug-id="artifact-historical-banner"
      role="status"
      className="flex min-w-0 flex-col gap-2 border-b border-subtle bg-surface-raised px-3 py-2 sm:flex-row sm:items-center"
    >
      <p className="min-w-0 flex-1 break-words text-body-sm text-primary">
        <span className="font-medium">You're viewing v{shownNo}</span>
        {time ? <span className="text-muted">{` from ${time}`}</span> : null}
        <span className="text-muted">{`. The latest is v${latestNo}.`}</span>
      </p>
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
};

/** The line diff between two decrypted versions. Long lines wrap; nothing scrolls sideways. */
export function ArtifactDiffView({ oldText, newText, fromNo, toNo, json = false }: DiffViewProps) {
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
        {!diff.tooLarge && !diff.identical ? (
          <Button data-debug-id="artifact-diff-full-btn" variant="ghost" size="sm" className="ml-auto min-h-11" onClick={() => setFullFile((on) => !on)}>
            {fullFile ? 'Show changes only' : 'Show full file'}
          </Button>
        ) : null}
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
};

/** Fetches (and decrypts) both versions, then shows their diff. Exact versions only, never "latest". */
export function ArtifactVersionCompare({ artifactId, fromNo, toNo, json, daemonUrl, clientToken }: CompareProps) {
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
  return <ArtifactDiffView oldText={String(from.data?.text || '')} newText={String(to.data?.text || '')} fromNo={fromNo} toNo={toNo} json={json} />;
}
