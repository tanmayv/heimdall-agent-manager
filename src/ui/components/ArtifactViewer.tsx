import { useEffect, useMemo, useRef, useState } from 'react';
import { IconButton, Spinner } from '@ui';
import {
  useArtifactContentState,
  useFetchArtifactMetaQuery,
  useFetchArtifactTextContentQuery,
  useFetchArtifactVersionsQuery,
  useRollbackArtifactMutation,
} from '../api/endpoints/artifacts';
import { ArtifactHistoricalBanner, ArtifactVersionBar, ArtifactVersionCompare } from './artifacts/ArtifactVersionControls';
import { isComparablePreviewKind, restoreSummary, versionConflictOf } from '../utils/artifactVersions';
import { artifactUri, parseArtifactVersion } from '../utils/artifactRef';
import { copyTextToClipboard } from '../utils/artifactAnnotations';
import MarkdownBody from './MarkdownBody';
import { DocumentViewerHeader } from './DocumentViewerHeader';
import HtmlBundlePreview from './HtmlBundlePreview';
import { HTML_BUNDLE_KIND } from '../utils/htmlBundle';
import { VaultText } from './vault/VaultText';
import { isVaultArmored } from '../utils/vaultContent';
import { audioMimeForArtifact, isAudioArtifact } from '../utils/audioArtifact';
import { AudioPlayer } from './chat/AudioPlayer';
import { audioContentStatus, useAudioBlobUrl } from './ArtifactAudioPreview';
import { isVideoArtifact, videoContentStatus, videoMimeForArtifact } from '../utils/videoArtifact';

type ArtifactViewerProps = {
  artifactId: string;
  daemonUrl: string;
  clientToken: string;
  onClose?: () => void;
  embedded?: boolean;
  /** A link opened from the content; `versionNo` is set for `artifact://<id>@vN`. */
  onOpenArtifact?: (artifactId: string, versionNo?: number | null) => void;
  /** The version to show (`artifact://<id>@vN`, `?v=N`); null/absent follows the latest. */
  versionNo?: number | null;
  /** The user picked another version (null = latest), so the owner can keep it in the URL/tab. */
  onVersionChange?: (versionNo: number | null) => void;
};

type ArtifactMeta = {
  name: string;
  kind: string;
  mime: string;
  content_type?: string;
  contentType?: string;
  ext: string;
  link: string;
  renderer?: string;
  current_version?: number;
  version_count?: number;
};

type PreviewKind = 'html-bundle' | 'markdown' | 'text' | 'json' | 'diff' | 'image' | 'audio' | 'video' | 'unsupported';
type CopyState = 'idle' | 'copied' | 'error';

// UI-10: kind-aware rendering. text/markdown -> rendered markdown; json ->
// pretty-printed; diff -> monospace diff; images (including PNG) -> ZoomableImage;
// audio/voice (REQ-VOICE-3) -> the inline AudioPlayer; video (kind `video`, video/*) -> <video>.
export function classifyPreview(meta: ArtifactMeta | null): PreviewKind {
  if (!meta) return 'unsupported';
  const kind = String(meta.kind || '').toLowerCase();
  const mime = String(meta.mime || meta.content_type || meta.contentType || '').toLowerCase();
  const rawExt = String(meta.ext || '').toLowerCase();
  const name = String(meta.name || '').toLowerCase();
  const nameDot = name.lastIndexOf('.');
  const ext = rawExt
    ? (rawExt.startsWith('.') ? rawExt : `.${rawExt}`)
    : (nameDot >= 0 ? name.slice(nameDot) : '');
  const renderer = String(meta.renderer || '').toLowerCase();
  // REQ-BUNDLE-3: only the explicit kind; a generic ZIP stays a downloadable file.
  if (kind === HTML_BUNDLE_KIND) {
    return 'html-bundle';
  }
  if (kind === 'diff' || ext === '.diff' || ext === '.patch' || mime === 'text/x-diff') {
    return 'diff';
  }
  if (kind === 'json' || mime === 'application/json' || mime === 'text/json' || ext === '.json') {
    return 'json';
  }
  if (renderer === 'markdown' || kind === 'markdown' || kind === 'text' || mime === 'text/markdown' || mime === 'text/plain' || ext === '.md' || ext === '.markdown' || ext === '.txt' || name.endsWith('.md') || name.endsWith('.markdown') || name.endsWith('.txt')) {
    return 'markdown';
  }
  if (kind === 'png' || kind === 'image' || kind === 'jpeg' || kind === 'jpg'
      || mime === 'image/png' || mime === 'image/jpeg' || mime === 'image/jpg'
      || ext === '.png' || ext === '.jpg' || ext === '.jpeg'
      || kind === 'gif' || mime === 'image/gif' || ext === '.gif'
      || kind === 'webp' || mime === 'image/webp' || ext === '.webp'
      || mime.startsWith('image/')) {
    return 'image';
  }
  if (isAudioArtifact(meta)) {
    return 'audio';
  }
  if (isVideoArtifact(meta)) {
    return 'video';
  }
  if (mime.startsWith('text/')) {
    return 'text';
  }
  return 'unsupported';
}

// UI-10: image view with wheel/drag zoom on desktop and pinch-zoom/pan on touch.
// Renders all images (including PNG) with transform-based zoom and pan.
function ZoomableImage({ contentUrl, alt }: { contentUrl: string; alt: string }) {
  const [scale, setScale] = useState(1);
  const [tx, setTx] = useState(0);
  const [ty, setTy] = useState(0);
  const dragRef = useRef<{ x: number; y: number; tx: number; ty: number } | null>(null);
  const pinchRef = useRef<{ distance: number; scale: number } | null>(null);

  function clampScale(next: number) {
    return Math.min(8, Math.max(1, next));
  }

  function handleWheel(event: React.WheelEvent<HTMLDivElement>) {
    if (!event.ctrlKey && Math.abs(event.deltaY) < 30) return; // trackpad two-finger = scroll
    event.preventDefault();
    const delta = -event.deltaY * 0.0025;
    setScale((current) => clampScale(current * (1 + delta)));
  }

  function handlePointerDown(event: React.PointerEvent<HTMLDivElement>) {
    if (event.pointerType === 'touch' && event.isPrimary === false) return;
    (event.currentTarget as HTMLDivElement).setPointerCapture?.(event.pointerId);
    dragRef.current = { x: event.clientX, y: event.clientY, tx, ty };
  }

  function handlePointerMove(event: React.PointerEvent<HTMLDivElement>) {
    if (!dragRef.current) return;
    const dx = event.clientX - dragRef.current.x;
    const dy = event.clientY - dragRef.current.y;
    setTx(dragRef.current.tx + dx);
    setTy(dragRef.current.ty + dy);
  }

  function handlePointerUp() {
    dragRef.current = null;
  }

  function handleTouchStart(event: React.TouchEvent<HTMLDivElement>) {
    if (event.touches.length === 2) {
      const a = event.touches[0];
      const b = event.touches[1];
      const distance = Math.hypot(b.clientX - a.clientX, b.clientY - a.clientY);
      pinchRef.current = { distance, scale };
      dragRef.current = null;
    }
  }

  function handleTouchMove(event: React.TouchEvent<HTMLDivElement>) {
    if (event.touches.length === 2 && pinchRef.current) {
      event.preventDefault();
      const a = event.touches[0];
      const b = event.touches[1];
      const distance = Math.hypot(b.clientX - a.clientX, b.clientY - a.clientY);
      const ratio = distance / (pinchRef.current.distance || distance);
      setScale(clampScale(pinchRef.current.scale * ratio));
    }
  }

  function handleTouchEnd(event: React.TouchEvent<HTMLDivElement>) {
    if (event.touches.length < 2) pinchRef.current = null;
  }

  function reset() {
    setScale(1);
    setTx(0);
    setTy(0);
  }

  return (
    <div
      data-debug-id="artifact-viewer-zoomable-image"
      // Fills the viewer (page, modal or aux pane) and centres the picture in it, whole.
      // REQ-MODAL-2: the floor tracks the visible region, so it shrinks with the keyboard up.
      className="relative flex h-full w-full touch-none select-none items-center justify-center overflow-hidden p-3"
      style={{ minHeight: 'calc(var(--app-viewport-height) * 0.4)' }}
      onDoubleClick={reset}
      onWheel={handleWheel}
      onPointerDown={handlePointerDown}
      onPointerMove={handlePointerMove}
      onPointerUp={handlePointerUp}
      onPointerCancel={handlePointerUp}
      onTouchStart={handleTouchStart}
      onTouchMove={handleTouchMove}
      onTouchEnd={handleTouchEnd}
    >
      <img
        data-debug-id="artifact-viewer-image-preview"
        src={contentUrl}
        alt={alt}
        draggable={false}
        className="max-h-full max-w-full select-none object-contain"
        style={{ transform: `translate(${tx}px, ${ty}px) scale(${scale})`, transformOrigin: 'center center', transition: dragRef.current ? 'none' : 'transform 0.08s ease-out' }}
      />
    </div>
  );
}

// UI-10: json/diff/text rendered with monospace. json is pretty-printed; diff
// keeps +/- markers. Self-contained content fetch.
function ArtifactCodePreview({ artifactId, versionNo, kind, daemonUrl, clientToken }: { artifactId: string; versionNo: number | null; kind: 'json' | 'diff' | 'text'; daemonUrl: string; clientToken: string }) {
  const textQuery = useFetchArtifactTextContentQuery({ artifactId, versionNo, daemonUrl, clientToken }, { skip: !artifactId || !clientToken });
  const raw = textQuery.data?.text || '';
  const display = useMemo(() => {
    if (kind !== 'json') return raw;
    try {
      return JSON.stringify(JSON.parse(raw), null, 2);
    } catch {
      return raw;
    }
  }, [raw, kind]);

  if (textQuery.isFetching) return <div className="text-sm text-muted">Loading preview…</div>;
  if (textQuery.error) return <div className="rounded-xl border border-warning/30 bg-warning-soft px-4 py-3 text-sm text-warning">Failed to load artifact content.</div>;
  if (isVaultArmored(raw)) {
    return (
      <div className="rounded-xl border border-subtle bg-surface-raised p-6 text-center">
        <VaultText value={raw} />
      </div>
    );
  }
  return (
    <pre data-debug-id={`artifact-viewer-${kind}-body`} className="overflow-auto p-4 text-[12.5px] leading-5 text-primary">
      <code>{display || '(empty)'}</code>
    </pre>
  );
}

export default function ArtifactViewer({ artifactId, daemonUrl, clientToken, onClose, embedded = false, onOpenArtifact, versionNo = null, onVersionChange }: ArtifactViewerProps) {
  const artifactRequestAuth = { daemonUrl, clientToken };
  const metaQuery = useFetchArtifactMetaQuery({ artifactId, ...artifactRequestAuth }, { skip: !artifactId || !clientToken });
  const meta = (metaQuery.currentData?.artifact || null) as ArtifactMeta | null;
  const versionsQuery = useFetchArtifactVersionsQuery({ artifactId, ...artifactRequestAuth }, { skip: !artifactId || !clientToken });
  const versions = versionsQuery.currentData?.versions || [];

  // REQ-ART-U2: the pinned version (null follows the latest). Kept locally so the
  // switcher answers at once, and synced from the owner (URL `?v=N` / aux tab).
  const [selectedNo, setSelectedNo] = useState<number | null>(parseArtifactVersion(versionNo));
  useEffect(() => { setSelectedNo(parseArtifactVersion(versionNo)); }, [versionNo, artifactId]);
  const [comparing, setComparing] = useState(false);
  const [restoreError, setRestoreError] = useState('');
  const [rollbackArtifact, rollbackState] = useRollbackArtifactMutation();
  useEffect(() => { setComparing(false); setRestoreError(''); }, [artifactId]);

  // The head as the Hub reports it (current_version), else the newest listed version;
  // null on a Hub that predates versioning, which keeps the old "head" requests.
  const latestNo = parseArtifactVersion(meta?.current_version) ?? versions[0]?.versionNo ?? null;
  // The exact version on screen. Requests name it so a pinned view never drifts and a
  // "latest" view refetches when the head moves (meta refetch via WS invalidation).
  const shownNo = selectedNo ?? latestNo;
  const shownVersion = versions.find((v) => v.versionNo === shownNo) || null;
  const historical = selectedNo != null && latestNo != null && selectedNo < latestNo;

  function selectVersion(next: number | null) {
    // Picking the head by number still pins it; "Latest" is the follow-the-head choice.
    setSelectedNo(next);
    setRestoreError('');
    onVersionChange?.(next);
  }

  async function handleRestore() {
    if (selectedNo == null || latestNo == null) return;
    setRestoreError('');
    try {
      await rollbackArtifact({
        artifactId,
        targetVersion: selectedNo,
        // T1 decision: user restores send the head they saw, so a concurrent write
        // is refused (409) instead of silently superseded.
        baseVersion: latestNo,
        changeSummary: restoreSummary(selectedNo),
        ...artifactRequestAuth,
      }).unwrap();
      setComparing(false);
      selectVersion(null);
    } catch (error) {
      const conflict = versionConflictOf(error);
      setRestoreError(conflict
        ? `This artifact changed while you were viewing it${conflict.current ? ` (the latest is now v${conflict.current})` : ''}. Nothing was restored; check the latest version and try again.`
        : `Couldn't restore v${selectedNo}: ${String((error as any)?.message || 'request failed')}`);
    }
  }

  const [copyLinkState, setCopyLinkState] = useState<CopyState>('idle');
  const copyFeedbackTimer = useRef<number | undefined>(undefined);

  useEffect(() => {
    setCopyLinkState('idle');
    return () => window.clearTimeout(copyFeedbackTimer.current);
  }, [artifactId]);

  useEffect(() => {
    if (embedded || !onClose) return;
    function handleEscape(event: KeyboardEvent) {
      if (event.key === 'Escape' && !event.defaultPrevented) onClose?.();
    }
    window.addEventListener('keydown', handleEscape);
    return () => window.removeEventListener('keydown', handleEscape);
  }, [embedded, onClose]);

  const previewKind = classifyPreview(meta);
  const contentState = useArtifactContentState({ daemonUrl, clientToken, artifactId, versionNo: shownNo });
  const canCompare = isComparablePreviewKind(previewKind) && shownNo != null && shownNo > 1;
  const showDiff = comparing && canCompare;
  const contentUrl = contentState.url;
  const previewNeedsContent = !showDiff && (previewKind === 'image' || previewKind === 'html-bundle' || previewKind === 'audio' || previewKind === 'video');
  const audioUrl = useAudioBlobUrl(previewKind === 'audio' && !contentState.locked ? contentState.blob : null, audioMimeForArtifact(meta));
  // The hook only types the blob for playback; it is not specific to audio.
  const videoUrl = useAudioBlobUrl(previewKind === 'video' && !contentState.locked ? contentState.blob : null, videoMimeForArtifact(meta));
  const textQuery = useFetchArtifactTextContentQuery(
    { artifactId, versionNo: shownNo, ...artifactRequestAuth },
    { skip: !artifactId || !clientToken || previewKind !== 'markdown' || showDiff },
  );
  const textContent = textQuery.currentData?.text || '';
  const loading = metaQuery.isFetching;
  const loadingText = textQuery.isFetching;
  const loadingContent = previewNeedsContent && contentState.loading;
  const contentError = previewNeedsContent ? contentState.error : '';
  const error = metaQuery.error
    ? 'Failed to load artifact metadata.'
    : textQuery.error
      ? 'Failed to load artifact content.'
      : (!loading && !meta ? 'Artifact metadata is unavailable.' : '');
  const title = meta?.name || artifactId;
  const canDownload = Boolean(contentUrl && !contentState.loading && !(previewKind === 'html-bundle' && contentState.locked));

  async function handleCopyLink() {
    try {
      // A pinned view copies a pinned link (artifact://<id>@vN); "latest" copies the bare one.
      await copyTextToClipboard(selectedNo != null ? artifactUri({ artifactId, versionNo: selectedNo }) : (meta?.link || `artifact://${artifactId}`));
      setCopyLinkState('copied');
    } catch {
      setCopyLinkState('error');
    }
    window.clearTimeout(copyFeedbackTimer.current);
    copyFeedbackTimer.current = window.setTimeout(() => setCopyLinkState('idle'), 1500);
  }

  function handleDownload() {
    if (!canDownload) return;
    const anchor = document.createElement('a');
    anchor.href = contentUrl;
    const downloadName = meta?.name || artifactId;
    // The html-bundle payload is the decrypted ZIP, byte-identical to what was uploaded.
    anchor.download = previewKind === 'html-bundle' && !downloadName.toLowerCase().endsWith('.zip') ? `${downloadName}.zip` : downloadName;
    document.body.appendChild(anchor);
    anchor.click();
    document.body.removeChild(anchor);
  }

  return (
    <div data-debug-id={embedded ? 'artifact-viewer-embedded-shell' : 'artifact-viewer-page-shell'} className="flex h-full min-h-0 w-full flex-col bg-canvas">
      <div data-debug-id="artifact-viewer" className="flex h-full min-h-0 w-full flex-col overflow-hidden">
        {!embedded && (
          <DocumentViewerHeader title={title} fallback={artifactId} onClose={onClose} debugPrefix="artifact-viewer">
            <IconButton
              data-debug-id="artifact-viewer-copy-link-btn"
              icon={copyLinkState === 'copied' ? 'check' : 'copy'}
              label={copyLinkState === 'copied' ? 'Link copied' : copyLinkState === 'error' ? 'Copy failed. Retry copying artifact link' : 'Copy artifact link'}
              className={copyLinkState === 'error' ? 'text-warning' : undefined}
              onClick={handleCopyLink}
            />
            <IconButton
              data-debug-id="artifact-viewer-download-btn"
              icon="download"
              label="Download artifact"
              disabled={!canDownload}
              onClick={handleDownload}
            />
          </DocumentViewerHeader>
        )}
        {/* REQ-ART-U2: versions (full page and embedded). One version: nothing to switch. */}
        {meta && (versions.length > 1 || selectedNo != null) ? (
          <ArtifactVersionBar
            versions={versions}
            latestNo={latestNo}
            selectedNo={selectedNo}
            onSelect={selectVersion}
            canCompare={canCompare}
            comparing={showDiff}
            onToggleCompare={() => setComparing((on) => !on)}
            shownNo={shownNo}
          />
        ) : null}
        {meta && historical && selectedNo != null && latestNo != null ? (
          <ArtifactHistoricalBanner
            shown={shownVersion}
            shownNo={selectedNo}
            latestNo={latestNo}
            restoring={rollbackState.isLoading}
            error={restoreError}
            onJumpToLatest={() => selectVersion(null)}
            onRestore={() => void handleRestore()}
          />
        ) : null}
        <div data-debug-id="artifact-viewer-content" className="min-h-0 flex-1 overflow-auto">
          {loading && <Spinner size="lg" label="Loading artifact" className="m-4" />}
          {!loading && error && <div className="rounded-xl border border-warning/30 bg-warning-soft px-4 py-3 text-sm text-warning">{error}</div>}
          {!loading && !error && meta && (
            showDiff && shownNo != null ? (
              <ArtifactVersionCompare
                artifactId={artifactId}
                fromNo={shownNo - 1}
                toNo={shownNo}
                json={previewKind === 'json'}
                {...artifactRequestAuth}
              />
            ) : loadingContent ? (
              <div data-debug-id="artifact-viewer-content-loading" className="grid min-h-[calc(var(--app-viewport-height)*0.4)] place-items-center">
                <Spinner size="lg" label="Loading artifact content" />
              </div>
            ) : contentError ? (
              <div data-debug-id="artifact-viewer-content-error" className="m-3 rounded-xl border border-warning/30 bg-warning-soft px-4 py-3 text-sm text-warning">{contentError}</div>
            ) : previewKind === 'html-bundle' ? (
              <HtmlBundlePreview blob={contentState.blob} locked={contentState.locked} lockReason={contentState.lockReason} />
            ) : previewKind === 'image' ? (
              <ZoomableImage contentUrl={contentUrl} alt={meta.name || artifactId} />
            ) : previewKind === 'audio' ? (
              <div data-debug-id="artifact-viewer-audio" className="rounded-xl border border-subtle bg-surface-raised px-4 py-3">
                <AudioPlayer src={audioUrl} debugId="artifact-viewer-audio-player" label="Audio" />
                {!audioUrl ? <div data-debug-id="artifact-viewer-audio-status" className="mt-2 text-sm text-muted">{audioContentStatus(contentState)}</div> : null}
              </div>
            ) : previewKind === 'video' ? (
              <div data-debug-id="artifact-viewer-video" className="flex justify-center p-3">
                {videoUrl ? (
                  <video
                    data-debug-id="artifact-viewer-video-player"
                    src={videoUrl}
                    controls
                    playsInline
                    preload="metadata"
                    aria-label={isVaultArmored(title) ? 'Video' : title}
                    className="h-auto max-h-[calc(var(--app-viewport-height)*0.7)] w-auto max-w-full rounded-xl border border-subtle bg-surface-raised"
                  />
                ) : (
                  <div data-debug-id="artifact-viewer-video-status" className="rounded-xl border border-subtle bg-surface-raised px-4 py-3 text-sm text-muted">{videoContentStatus(contentState)}</div>
                )}
              </div>
            ) : previewKind === 'markdown' ? (
              loadingText ? (
                <div className="text-sm text-muted">Loading preview…</div>
              ) : isVaultArmored(textContent) ? (
                <div className="rounded-xl border border-subtle bg-surface-raised p-6 text-center">
                  <VaultText value={textContent} />
                </div>
              ) : (
                <MarkdownBody
                  data-debug-id="artifact-viewer-markdown-preview"
                  source={textContent}
                  className="p-4 text-primary"
                  onArtifactClick={onOpenArtifact}
                />
              )
            ) : previewKind === 'json' || previewKind === 'diff' || previewKind === 'text' ? (
              <ArtifactCodePreview artifactId={artifactId} versionNo={shownNo} kind={previewKind} {...artifactRequestAuth} />
            ) : (
              <div data-debug-id="artifact-viewer-unsupported-preview" className="rounded-xl border border-subtle bg-surface-raised px-4 py-3 text-sm text-muted">
                Preview is not available for this artifact type{meta.kind ? ` (${meta.kind}${meta.mime || meta.content_type || meta.contentType ? `, ${meta.mime || meta.content_type || meta.contentType}` : ''})` : ''}.
              </div>
            )
          )}
        </div>
      </div>
    </div>
  );
}
