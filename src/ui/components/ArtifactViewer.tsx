import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useSelector } from 'react-redux';
import { IconButton, Spinner } from '@ui';
import {
  useListArtifactThreadsQuery,
  usePostArtifactCommentMutation,
  useSetArtifactThreadStatusMutation,
  useSubmitArtifactReviewMutation,
  type ArtifactCommentDraft,
} from '../api/endpoints/artifactThreads';
import { useGetAgentsLiveQuery } from '../api/endpoints/agentsLive';
import { selectIsVaultUnlocked } from '../store/vaultSlice';
import { clearCommentSessions, readCommentSession, writeCommentSession } from '../utils/artifactCommentDrafts';
import ArtifactThreadDrawer, { PendingCommentCard, type ThreadView } from './artifacts/ArtifactThreadDrawer';
import { BboxAnnotator, TextAnnotationLayer, type MediaPin, type TextPin } from './artifacts/ArtifactAnnotationOverlay';
import type { HtmlPin } from './HtmlBundlePreview';
import type { MentionEntity } from './chat/AtMentionPopup';
import {
  anchorLabel,
  type ArtifactAnchor,
  type ArtifactMention,
  type HtmlNodeAnchor,
  type ImageBboxAnchor,
  type NormalizedBox,
  type TextQuoteAnchor,
} from '../utils/artifactAnnotations';
import {
  useArtifactContentState,
  useFetchArtifactMetaQuery,
  useFetchArtifactTextContentQuery,
  useFetchArtifactVersionsQuery,
  useRollbackArtifactMutation,
} from '../api/endpoints/artifacts';
import { ArtifactHistoricalBanner, ArtifactVersionCompare, ArtifactVersionMenu } from './artifacts/ArtifactVersionControls';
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
  project_id?: string;
  chain_id?: string;
};

/** Viewer width below which the comments panel becomes a bottom sheet. */
const COMMENTS_SIDE_MIN_WIDTH = 720;

const TEXT_PREVIEW_KINDS = new Set(['markdown', 'text', 'json', 'diff']);

/** Agents a comment can mention: the artifact's chain, else its project, else every live agent. */
export function artifactMentionEntities(projects: any[] | undefined, meta: { project_id?: string; chain_id?: string } | null, userId: string): MentionEntity[] {
  const out: MentionEntity[] = [];
  const seen = new Set<string>();
  const chainId = String(meta?.chain_id || '');
  const projectId = String(meta?.project_id || '');
  for (const project of projects || []) {
    if (!chainId && projectId && project.projectId !== projectId) continue;
    for (const chain of project.chains || []) {
      if (chainId && chain.chainId !== chainId) continue;
      for (const agent of chain.liveAgents || []) {
        const id = String(agent.agentInstanceId || '');
        if (!id || seen.has(id)) continue;
        seen.add(id);
        out.push({ type: 'agent', id, label: String(agent.displayName || id), sublabel: String(chain.title || project.name || '') });
      }
    }
  }
  if (userId) out.push({ type: 'user', id: userId, label: 'You', sublabel: userId });
  return out;
}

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
type MediaAnnotation = {
  annotate: boolean;
  showPins: boolean;
  pins: MediaPin[];
  activeThreadId: string;
  onCreate: (box: NormalizedBox) => void;
  onPinClick: (threadId: string) => void;
};

function ZoomableImage({ contentUrl, alt, annotation }: { contentUrl: string; alt: string; annotation: MediaAnnotation }) {
  const [scale, setScale] = useState(1);
  const [tx, setTx] = useState(0);
  const [ty, setTy] = useState(0);
  const dragRef = useRef<{ x: number; y: number; tx: number; ty: number } | null>(null);
  const pinchRef = useRef<{ distance: number; scale: number } | null>(null);
  const imgRef = useRef<HTMLImageElement | null>(null);
  // The picture's box inside the stage: boxes are normalized to the picture, not the stage.
  const [imgBox, setImgBox] = useState<{ left: number; top: number; width: number; height: number } | null>(null);
  const annotating = annotation.annotate;

  // Drawing a box needs a still picture: annotate mode resets zoom and pan.
  useEffect(() => {
    if (annotating) { setScale(1); setTx(0); setTy(0); }
  }, [annotating]);

  const measure = useCallback(() => {
    const img = imgRef.current;
    if (!img) return;
    const next = { left: img.offsetLeft, top: img.offsetTop, width: img.offsetWidth, height: img.offsetHeight };
    setImgBox((prev) => (prev && prev.left === next.left && prev.top === next.top && prev.width === next.width && prev.height === next.height ? prev : next));
  }, []);

  useEffect(() => {
    const img = imgRef.current;
    if (!img || typeof ResizeObserver === 'undefined') return;
    const observer = new ResizeObserver(measure);
    observer.observe(img);
    return () => observer.disconnect();
  }, [measure]);

  function clampScale(next: number) {
    return Math.min(8, Math.max(1, next));
  }

  function handleWheel(event: React.WheelEvent<HTMLDivElement>) {
    if (annotating) return;
    if (!event.ctrlKey && Math.abs(event.deltaY) < 30) return; // trackpad two-finger = scroll
    event.preventDefault();
    const delta = -event.deltaY * 0.0025;
    setScale((current) => clampScale(current * (1 + delta)));
  }

  function handlePointerDown(event: React.PointerEvent<HTMLDivElement>) {
    if (annotating) return;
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
    if (annotating) return;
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
      onDoubleClick={annotating ? undefined : reset}
      onWheel={handleWheel}
      onPointerDown={handlePointerDown}
      onPointerMove={handlePointerMove}
      onPointerUp={handlePointerUp}
      onPointerCancel={handlePointerUp}
      onTouchStart={handleTouchStart}
      onTouchMove={handleTouchMove}
      onTouchEnd={handleTouchEnd}
    >
      {/* The stage carries the zoom, so pins and boxes move with the picture. */}
      <BboxAnnotator
        kind="image"
        debugPrefix="artifact-viewer-image"
        className="absolute inset-3 flex items-center justify-center"
        layerStyle={imgBox ? { left: imgBox.left, top: imgBox.top, width: imgBox.width, height: imgBox.height } : { inset: 0 }}
        rootStyle={{ transform: `translate(${tx}px, ${ty}px) scale(${scale})`, transformOrigin: 'center center', transition: dragRef.current ? 'none' : 'transform 0.08s ease-out' }}
        annotate={annotating}
        showPins={annotation.showPins}
        pins={annotation.pins}
        activeThreadId={annotation.activeThreadId}
        onCreate={annotation.onCreate}
        onPinClick={annotation.onPinClick}
      >
        <img
          ref={imgRef}
          data-debug-id="artifact-viewer-image-preview"
          src={contentUrl}
          alt={alt}
          draggable={false}
          onLoad={measure}
          className="max-h-full max-w-full select-none object-contain"
        />
      </BboxAnnotator>
    </div>
  );
}

// UI-10: json/diff/text rendered with monospace. json is pretty-printed; diff
// keeps +/- markers. Self-contained content fetch.
type TextAnnotation = Omit<React.ComponentProps<typeof TextAnnotationLayer>, 'children' | 'contentKey' | 'sourceText' | 'debugPrefix'>;

function ArtifactCodePreview({ artifactId, versionNo, kind, daemonUrl, clientToken, annotation }: { artifactId: string; versionNo: number | null; kind: 'json' | 'diff' | 'text'; daemonUrl: string; clientToken: string; annotation: TextAnnotation }) {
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
    <TextAnnotationLayer {...annotation} debugPrefix="artifact-viewer" contentKey={`${artifactId}@${versionNo ?? 'head'}:${kind}:${display.length}`}>
      <pre data-debug-id={`artifact-viewer-${kind}-body`} className="overflow-auto p-4 text-[12.5px] leading-5 text-primary">
        <code>{display || '(empty)'}</code>
      </pre>
    </TextAnnotationLayer>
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

  // Escape peels the comment layers first (pending comment, then commenting mode), and
  // only then closes the full-page viewer. Set below, once that state exists.
  const escapeLayerRef = useRef<() => boolean>(() => false);

  useEffect(() => {
    if (embedded || !onClose) return;
    function handleEscape(event: KeyboardEvent) {
      if (event.key !== 'Escape' || event.defaultPrevented) return;
      if (escapeLayerRef.current()) return;
      onClose?.();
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

  // ---- Anchored comments (REQ-ART-U3/U4) ----------------------------------------------
  const vaultUnlocked = useSelector(selectIsVaultUnlocked);
  const userId = useSelector((state: any) => String(state?.chat?.session?.userId || ''));
  const [commenting, setCommenting] = useState(false);
  const [drawerOpen, setDrawerOpen] = useState(false);
  const [activeThreadId, setActiveThreadId] = useState('');
  // The comment being written for a fresh anchor (and the version it was made on), its
  // text, and whether discarding written text is being confirmed.
  const [pending, setPending] = useState<{ anchor: ArtifactAnchor; versionNo: number } | null>(null);
  const [pendingBody, setPendingBody] = useState('');
  const [confirmingDiscard, setConfirmingDiscard] = useState(false);
  const [pendingError, setPendingError] = useState('');
  const [drafts, setDrafts] = useState<ArtifactCommentDraft[]>([]);
  const [general, setGeneral] = useState('');
  // Which artifact the unsent-comment state above belongs to (see the session effects).
  const [sessionFor, setSessionFor] = useState('');
  const [batchMode, setBatchMode] = useState(true);
  const [resolution, setResolution] = useState<Record<string, boolean>>({});
  const [sendError, setSendError] = useState('');
  const [sendNotice, setSendNotice] = useState('');
  const [htmlPage, setHtmlPage] = useState('');
  const [htmlNav, setHtmlNav] = useState<{ page: string; nonce: number } | null>(null);
  const [videoMs, setVideoMs] = useState(0);
  const videoRef = useRef<HTMLVideoElement | null>(null);
  const draftSeq = useRef(0);
  const rootRef = useRef<HTMLDivElement | null>(null);
  const [compact, setCompact] = useState(false);

  useEffect(() => {
    setCommenting(false); setDrawerOpen(false); setActiveThreadId(''); setPendingError(''); setConfirmingDiscard(false);
    setResolution({}); setSendError(''); setSendNotice(''); setHtmlPage(''); setHtmlNav(null);
    // Unsent comments are kept per artifact for the session: switching away or closing
    // the viewer never throws them away (utils/artifactCommentDrafts.ts).
    const session = readCommentSession(artifactId);
    setDrafts(session.drafts);
    setPending(session.pending ? { anchor: session.pending.anchor, versionNo: session.pending.versionNo } : null);
    setPendingBody(session.pending?.body || '');
    setGeneral(session.general);
    setSessionFor(artifactId);
  }, [artifactId]);
  // Write-through, only once the state belongs to this artifact (never the previous one's
  // state under the new id during the switch render).
  useEffect(() => {
    if (sessionFor !== artifactId) return;
    writeCommentSession(artifactId, { drafts, pending: pending ? { ...pending, body: pendingBody } : null, general });
  }, [sessionFor, artifactId, drafts, pending, pendingBody, general]);
  // Locking the vault drops every unsent (plaintext) comment, like other decrypted content.
  useEffect(() => {
    if (vaultUnlocked) return;
    clearCommentSessions();
    setDrafts([]); setPending(null); setPendingBody(''); setGeneral(''); setConfirmingDiscard(false);
  }, [vaultUnlocked]);
  // Anchors are re-resolved against whatever version is on screen. A comment being written
  // keeps the version it was started on.
  useEffect(() => { setResolution({}); }, [shownNo, showDiff]);

  useEffect(() => {
    const el = rootRef.current;
    if (!el) return;
    const update = () => setCompact(el.getBoundingClientRect().width < COMMENTS_SIDE_MIN_WIDTH && el.getBoundingClientRect().width > 0);
    update();
    if (typeof ResizeObserver === 'undefined') return;
    const observer = new ResizeObserver(update);
    observer.observe(el);
    return () => observer.disconnect();
  }, []);

  const commentsVisible = commenting || drawerOpen;
  // The vault state is part of the key: unlocking refetches and decrypts the thread list.
  const threadsQuery = useListArtifactThreadsQuery(
    { artifactId, vaultState: vaultUnlocked ? 'unlocked' : 'locked', ...artifactRequestAuth },
    { skip: !artifactId || !clientToken },
  );
  const liveQuery = useGetAgentsLiveQuery(undefined, { skip: !commentsVisible });
  const [postComment, postState] = usePostArtifactCommentMutation();
  const [submitReview, reviewState] = useSubmitArtifactReviewMutation();
  const [setThreadStatus, statusState] = useSetArtifactThreadStatusMutation();

  const mentionEntities = useMemo(() => artifactMentionEntities(liveQuery.data, meta, userId), [liveQuery.data, meta, userId]);
  const nameOf = useCallback((id: string) => {
    if (id && id === userId) return 'You';
    return mentionEntities.find((e) => e.id === id)?.label || id || 'Unknown';
  }, [mentionEntities, userId]);

  // Pin numbers follow creation order (the list is sorted oldest first).
  const baseThreads = useMemo(() => (threadsQuery.currentData?.threads || []).map((thread, i) => ({ ...thread, n: i + 1 })), [threadsQuery.currentData]);
  const annotatable = Boolean(meta) && !showDiff && (TEXT_PREVIEW_KINDS.has(previewKind) || previewKind === 'image' || previewKind === 'video' || previewKind === 'html-bundle');
  const htmlEntryPage = htmlPage;

  const threads: ThreadView[] = useMemo(() => baseThreads.map((thread) => {
    let anchored: boolean | null = null;
    const kind = thread.anchor.kind;
    if (kind === 'general') anchored = true;
    else if (kind === 'image_bbox' || kind === 'video_bbox') anchored = true; // normalized: always placeable
    else if (kind === 'text') anchored = TEXT_PREVIEW_KINDS.has(previewKind) && !showDiff ? (resolution[thread.threadId] ?? null) : null;
    else if (kind === 'html_node') {
      const page = (thread.anchor as HtmlNodeAnchor).pagePath;
      anchored = previewKind === 'html-bundle' && !showDiff && (!page || page === htmlEntryPage) ? (resolution[thread.threadId] ?? null) : null;
    }
    return { ...thread, anchored };
  }), [baseThreads, resolution, previewKind, showDiff, htmlEntryPage]);
  const openCount = threads.filter((t) => t.status === 'open').length;

  const pinState = (status: string) => (status === 'resolved' ? 'resolved' : 'open') as 'open' | 'resolved';
  const stagedThreads = drafts.filter((d): d is Extract<ArtifactCommentDraft, { kind: 'thread' }> => d.kind === 'thread');
  const textPins = useMemo<TextPin[]>(() => [
    ...baseThreads.filter((t) => t.anchor.kind === 'text').map((t) => ({ threadId: t.threadId, n: t.n, anchor: t.anchor as TextQuoteAnchor, state: pinState(t.status) })),
    ...stagedThreads.filter((d) => d.anchor.kind === 'text').map((d) => ({ threadId: d.draftId, n: 0, anchor: d.anchor as TextQuoteAnchor, state: 'draft' as const })),
    // eslint-disable-next-line react-hooks/exhaustive-deps
  ], [baseThreads, drafts]);
  const mediaPins = useMemo<MediaPin[]>(() => [
    ...baseThreads.filter((t) => t.anchor.kind === 'image_bbox' || t.anchor.kind === 'video_bbox').map((t) => ({ threadId: t.threadId, n: t.n, anchor: t.anchor as ImageBboxAnchor, state: pinState(t.status) })),
    ...stagedThreads.filter((d) => d.anchor.kind === 'image_bbox' || d.anchor.kind === 'video_bbox').map((d) => ({ threadId: d.draftId, n: 0, anchor: d.anchor as ImageBboxAnchor, state: 'draft' as const })),
    // eslint-disable-next-line react-hooks/exhaustive-deps
  ], [baseThreads, drafts]);
  const htmlPins = useMemo<HtmlPin[]>(() => [
    ...baseThreads.filter((t) => t.anchor.kind === 'html_node').map((t) => ({ threadId: t.threadId, n: t.n, anchor: t.anchor as HtmlNodeAnchor, state: pinState(t.status) })),
    ...stagedThreads.filter((d) => d.anchor.kind === 'html_node').map((d) => ({ threadId: d.draftId, n: 0, anchor: d.anchor as HtmlNodeAnchor, state: 'draft' as const })),
    // eslint-disable-next-line react-hooks/exhaustive-deps
  ], [baseThreads, drafts]);

  const handleResolve = useCallback((next: Record<string, boolean>) => {
    setResolution((prev) => {
      const keys = Object.keys(next);
      if (keys.every((k) => prev[k] === next[k])) return prev;
      return { ...prev, ...next };
    });
  }, []);

  function toggleCommenting() {
    // A comment with text survives leaving commenting mode; an empty one is dropped.
    if (pending && !pendingBody.trim()) clearPending();
    setCommenting((on) => !on);
  }

  function clearPending() {
    setPending(null);
    setPendingBody('');
    setPendingError('');
    setConfirmingDiscard(false);
  }

  /** Cancel / close / Escape on the new comment: written text is never dropped without asking. */
  function requestDiscardPending() {
    if (pendingBody.trim()) setConfirmingDiscard(true);
    else clearPending();
  }

  function openThread(threadId: string) {
    setActiveThreadId(threadId);
    setDrawerOpen(true);
    const thread = threads.find((t) => t.threadId === threadId);
    if (!thread) return;
    if (thread.anchor.kind === 'html_node' && thread.anchor.pagePath && thread.anchor.pagePath !== htmlPage) {
      setHtmlNav({ page: thread.anchor.pagePath, nonce: Date.now() });
    }
    if (thread.anchor.kind === 'video_bbox' && videoRef.current) {
      videoRef.current.pause?.();
      videoRef.current.currentTime = (thread.anchor.timestampMs || 0) / 1000;
      setVideoMs(thread.anchor.timestampMs || 0);
    }
  }

  function startComment(anchor: ArtifactAnchor) {
    setPendingError('');
    setSendNotice('');
    setConfirmingDiscard(false);
    // A new selection re-anchors the comment being written; its text is kept.
    setPending({ anchor, versionNo: shownNo ?? 1 });
  }

  function startBoxComment(box: NormalizedBox) {
    if (previewKind === 'video') {
      const video = videoRef.current;
      video?.pause?.();
      const ms = Math.max(0, Math.round((video?.currentTime || 0) * 1000));
      startComment({ kind: 'video_bbox', bbox: box, timestampMs: ms });
    } else {
      startComment({ kind: 'image_bbox', bbox: box });
    }
  }

  const commentVersion = shownNo ?? 1;
  const busy = postState.isLoading || statusState.isLoading;

  /** Stages (batch mode) or posts one comment; true when it was accepted. */
  async function addDraft(draft: ArtifactCommentDraft, setError: (message: string) => void): Promise<boolean> {
    setError('');
    setSendNotice('');
    if (!vaultUnlocked) { setError('Unlock the vault to comment: comments are encrypted on this device before they are sent.'); return false; }
    if (batchMode) {
      setDrafts((current) => [...current, draft]);
      return true;
    }
    try {
      await postComment({ artifactId, draft, ...artifactRequestAuth }).unwrap();
      return true;
    } catch (err: any) {
      setError(`Couldn't post the comment: ${String(err?.message || 'request failed')}`);
      return false;
    }
  }

  function nextDraftId() {
    draftSeq.current += 1;
    // Unique across remounts too: restored session drafts keep their ids.
    return `draft_${Date.now().toString(36)}_${draftSeq.current}`;
  }

  async function submitPending(body: string, mentions: ArtifactMention[]) {
    if (!pending) return;
    const ok = await addDraft({ kind: 'thread', draftId: nextDraftId(), artifactVersion: pending.versionNo, anchor: pending.anchor, body, mentions }, setPendingError);
    if (ok) {
      clearPending();
      if (batchMode) setDrawerOpen(true);
    }
  }

  async function sendReview() {
    if (drafts.length === 0) return;
    setSendError('');
    setSendNotice('');
    try {
      const result = await submitReview({ artifactId, drafts, ...artifactRequestAuth }).unwrap();
      const sent = drafts.length;
      setDrafts([]);
      setSendNotice(`Sent ${sent} comment${sent === 1 ? '' : 's'}${result.wakes > 0 ? `; ${result.wakes} agent${result.wakes === 1 ? '' : 's'} notified` : ''}.`);
    } catch (err: any) {
      setSendError(`Couldn't send the review: ${String(err?.message || 'request failed')}. Your comments are still staged.`);
    }
  }

  function draftLabel(draft: ArtifactCommentDraft) {
    if (draft.kind === 'reply') {
      const thread = threads.find((t) => t.threadId === draft.threadId);
      return `Reply to comment ${thread ? thread.n : ''}`.trim();
    }
    return anchorLabel(draft.anchor);
  }

  escapeLayerRef.current = () => {
    if (confirmingDiscard) { setConfirmingDiscard(false); return true; }
    if (pending) { requestDiscardPending(); return true; }
    if (commenting) { setCommenting(false); return true; }
    return false;
  };

  const textAnnotation = {
    annotate: commenting && annotatable && TEXT_PREVIEW_KINDS.has(previewKind),
    showHighlights: commentsVisible,
    pins: textPins,
    activeThreadId,
    onQuote: (anchor: TextQuoteAnchor) => startComment(anchor),
    onPinClick: openThread,
    onResolve: handleResolve,
  };
  const mediaAnnotation: MediaAnnotation = {
    annotate: commenting && annotatable,
    showPins: commentsVisible,
    pins: mediaPins,
    activeThreadId,
    onCreate: startBoxComment,
    onPinClick: openThread,
  };

  const pendingAnchor = pending?.anchor;
  const pendingQuote = pendingAnchor?.kind === 'text' ? pendingAnchor.exact : pendingAnchor?.kind === 'html_node' ? pendingAnchor.textQuote : '';
  function commentControls(prefix: string) {
    return (
      <>
        <IconButton
          data-debug-id={`${prefix}-comment-mode-btn`}
          icon="pencil"
          label={annotatable ? 'Enable commenting' : 'Commenting is not available for this view'}
          pressed={commenting}
          disabled={!annotatable}
          // Active: the gold accent on its tint; inactive: a neutral bordered control.
          className={commenting ? 'border border-accent bg-accent-soft' : 'border border-subtle'}
          onClick={toggleCommenting}
        />
        <span className="relative inline-flex">
          <IconButton
            data-debug-id={`${prefix}-comments-btn`}
            icon="chat"
            // Unsent work kept from an earlier visit is announced, so it is never forgotten.
            label={['Comments', openCount > 0 ? `${openCount} open` : '', drafts.length > 0 ? `${drafts.length} staged, not sent` : ''].filter(Boolean).join(', ')}
            pressed={drawerOpen}
            className={drawerOpen ? 'border border-strong bg-neutral-soft' : 'border border-subtle'}
            aria-controls={drawerOpen ? 'artifact-thread-drawer' : undefined}
            onClick={() => setDrawerOpen((open) => !open)}
          />
          {openCount > 0 ? (
            <span
              aria-hidden="true"
              data-debug-id={`${prefix}-comments-count`}
              className="pointer-events-none absolute -right-1 -top-1 flex h-5 min-w-5 items-center justify-center rounded-[var(--radius-pill)] border border-canvas bg-strong px-1 text-caption font-semibold text-primary"
            >
              {openCount > 99 ? '99+' : openCount}
            </span>
          ) : null}
          {drafts.length > 0 ? (
            // A neutral dot: staged comments waiting to be sent (the label says it in words).
            <span
              aria-hidden="true"
              data-debug-id={`${prefix}-comments-staged-dot`}
              className="pointer-events-none absolute bottom-1 right-1 h-2.5 w-2.5 rounded-[var(--radius-pill)] border-2 border-canvas bg-primary"
            />
          ) : null}
        </span>
      </>
    );
  }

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

  const versionMenu = meta && (versions.length > 1 || selectedNo != null) ? (
    <ArtifactVersionMenu
      versions={versions}
      latestNo={latestNo}
      selectedNo={selectedNo}
      onSelect={selectVersion}
      canCompare={canCompare}
      comparing={showDiff}
      onToggleCompare={() => setComparing((on) => !on)}
      shownNo={shownNo}
    />
  ) : null;

  return (
    <div data-debug-id={embedded ? 'artifact-viewer-embedded-shell' : 'artifact-viewer-page-shell'} className="flex h-full min-h-0 w-full flex-col bg-canvas">
      <div
        ref={rootRef}
        data-debug-id="artifact-viewer"
        className="flex h-full min-h-0 w-full flex-col overflow-hidden"
        // Escape peels the comment layers wherever focus is inside the viewer, embedded
        // (aux pane, no window handler) or full page (the window handler then sees it handled).
        onKeyDown={(event) => {
          if (event.key !== 'Escape' || event.defaultPrevented) return;
          if (escapeLayerRef.current()) event.preventDefault();
        }}
      >
        {embedded ? (
          // REQ-ART-U2/U3: the aux pane has no document header, so the subtle version
          // button and comment controls share one slim toolbar.
          <div data-debug-id="artifact-viewer-embedded-toolbar" role="toolbar" aria-label="Artifact actions" className="relative z-10 flex shrink-0 items-center justify-end gap-2 border-b border-subtle px-2 py-1">
            {versionMenu ? <div className="mr-auto">{versionMenu}</div> : null}
            {commentControls('artifact-viewer-embedded')}
          </div>
        ) : (
          <DocumentViewerHeader title={title} fallback={artifactId} onClose={onClose} debugPrefix="artifact-viewer">
            {versionMenu}
            {commentControls('artifact-viewer')}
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
        <div data-debug-id="artifact-viewer-body" className="relative flex min-h-0 flex-1">
        {commenting && annotatable ? (
          // Floats over the top of the content (no layout shift when the mode toggles).
          <p
            data-debug-id="artifact-viewer-comment-mode-hint"
            role="status"
            className="pointer-events-none absolute left-1/2 top-2 z-sticky w-max max-w-[calc(100%-1rem)] -translate-x-1/2 rounded-[var(--radius-md)] border border-accent bg-surface-raised px-3 py-1.5 text-center text-body-sm text-primary shadow-overlay"
          >
            {TEXT_PREVIEW_KINDS.has(previewKind)
              ? 'Commenting is on: select text to comment on it.'
              : previewKind === 'html-bundle'
                ? 'Commenting is on: click an element, or focus the page and use the arrow keys and Enter.'
                : `Commenting is on: drag on the ${previewKind === 'video' ? 'video (it pauses) ' : 'image '}to draw a box.`}
            {' '}Press Escape to stop.
          </p>
        ) : null}
        <div data-debug-id="artifact-viewer-content" className="relative min-h-0 min-w-0 flex-1 overflow-auto">
          {loading && <Spinner size="lg" label="Loading artifact" className="m-4" />}
          {!loading && error && <div className="rounded-xl border border-warning/30 bg-warning-soft px-4 py-3 text-sm text-warning">{error}</div>}
          {!loading && !error && meta && (
            showDiff && shownNo != null ? (
              <ArtifactVersionCompare
                artifactId={artifactId}
                fromNo={shownNo - 1}
                toNo={shownNo}
                json={previewKind === 'json'}
                onClose={() => setComparing(false)}
                {...artifactRequestAuth}
              />
            ) : loadingContent ? (
              <div data-debug-id="artifact-viewer-content-loading" className="grid min-h-[calc(var(--app-viewport-height)*0.4)] place-items-center">
                <Spinner size="lg" label="Loading artifact content" />
              </div>
            ) : contentError ? (
              <div data-debug-id="artifact-viewer-content-error" className="m-3 rounded-xl border border-warning/30 bg-warning-soft px-4 py-3 text-sm text-warning">{contentError}</div>
            ) : previewKind === 'html-bundle' ? (
              <HtmlBundlePreview
                blob={contentState.blob}
                locked={contentState.locked}
                lockReason={contentState.lockReason}
                annotate={commenting && annotatable}
                showPins={commentsVisible}
                pins={htmlPins}
                activeThreadId={activeThreadId}
                onPickNode={startComment}
                onPinClick={openThread}
                onResolve={handleResolve}
                navigateRequest={htmlNav}
                onPageChange={setHtmlPage}
              />
            ) : previewKind === 'image' ? (
              <ZoomableImage contentUrl={contentUrl} alt={isVaultArmored(meta.name || '') ? 'Artifact image' : (meta.name || artifactId)} annotation={mediaAnnotation} />
            ) : previewKind === 'audio' ? (
              <div data-debug-id="artifact-viewer-audio" className="rounded-xl border border-subtle bg-surface-raised px-4 py-3">
                <AudioPlayer src={audioUrl} debugId="artifact-viewer-audio-player" label="Audio" />
                {!audioUrl ? <div data-debug-id="artifact-viewer-audio-status" className="mt-2 text-sm text-muted">{audioContentStatus(contentState)}</div> : null}
              </div>
            ) : previewKind === 'video' ? (
              <div data-debug-id="artifact-viewer-video" className="flex justify-center p-3">
                {videoUrl ? (
                  <BboxAnnotator kind="video" debugPrefix="artifact-viewer-video" currentMs={videoMs} {...mediaAnnotation}>
                    <video
                      ref={videoRef}
                      data-debug-id="artifact-viewer-video-player"
                      src={videoUrl}
                      controls
                      playsInline
                      preload="metadata"
                      aria-label={isVaultArmored(title) ? 'Video' : title}
                      onTimeUpdate={(event) => setVideoMs(Math.round((event.currentTarget.currentTime || 0) * 1000))}
                      onSeeked={(event) => setVideoMs(Math.round((event.currentTarget.currentTime || 0) * 1000))}
                      className="block h-auto max-h-[calc(var(--app-viewport-height)*0.7)] w-auto max-w-full rounded-xl border border-subtle bg-surface-raised"
                    />
                  </BboxAnnotator>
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
                <TextAnnotationLayer
                  {...textAnnotation}
                  debugPrefix="artifact-viewer"
                  sourceText={textContent}
                  contentKey={`${artifactId}@${shownNo ?? 'head'}:markdown:${textContent.length}`}
                >
                  <MarkdownBody
                    data-debug-id="artifact-viewer-markdown-preview"
                    source={textContent}
                    className="p-4 text-primary"
                    onArtifactClick={onOpenArtifact}
                  />
                </TextAnnotationLayer>
              )
            ) : previewKind === 'json' || previewKind === 'diff' || previewKind === 'text' ? (
              <ArtifactCodePreview artifactId={artifactId} versionNo={shownNo} kind={previewKind} annotation={textAnnotation} {...artifactRequestAuth} />
            ) : (
              <div data-debug-id="artifact-viewer-unsupported-preview" className="rounded-xl border border-subtle bg-surface-raised px-4 py-3 text-sm text-muted">
                Preview is not available for this artifact type{meta.kind ? ` (${meta.kind}${meta.mime || meta.content_type || meta.contentType ? `, ${meta.mime || meta.content_type || meta.contentType}` : ''})` : ''}.
              </div>
            )
          )}
        </div>
        {pending ? (
          <PendingCommentCard
            anchor={pending.anchor}
            quote={pendingQuote}
            body={pendingBody}
            onBodyChange={setPendingBody}
            entities={mentionEntities}
            batchMode={batchMode}
            locked={!vaultUnlocked}
            busy={postState.isLoading}
            error={pendingError}
            compact={compact}
            confirmingDiscard={confirmingDiscard}
            onRequestDiscard={requestDiscardPending}
            onConfirmDiscard={clearPending}
            onKeepEditing={() => setConfirmingDiscard(false)}
            onSubmit={(body, mentions) => void submitPending(body, mentions)}
          />
        ) : null}
        {drawerOpen ? (
          <div id="artifact-thread-drawer" className={compact ? 'contents' : 'flex min-h-0'}>
            <ArtifactThreadDrawer
              threads={threads}
              loading={threadsQuery.isFetching}
              error={threadsQuery.error ? `Couldn't load comments: ${String((threadsQuery.error as any)?.message || 'request failed')}` : ''}
              shownNo={shownNo}
              latestNo={latestNo}
              activeThreadId={activeThreadId}
              compact={compact}
              locked={!vaultUnlocked}
              entities={mentionEntities}
              nameOf={nameOf}
              batchMode={batchMode}
              onBatchModeChange={setBatchMode}
              drafts={drafts}
              draftLabel={draftLabel}
              onRemoveDraft={(draftId) => setDrafts((current) => current.filter((d) => d.draftId !== draftId))}
              onSendDrafts={() => void sendReview()}
              sending={reviewState.isLoading}
              sendError={sendError}
              sendNotice={sendNotice}
              busy={busy}
              onClose={() => { setDrawerOpen(false); setActiveThreadId(''); }}
              onSelectThread={openThread}
              onJumpToVersion={(no) => { setActiveThreadId(''); selectVersion(latestNo != null && no === latestNo ? null : no); }}
              general={general}
              onGeneralChange={setGeneral}
              onAddGeneral={(body, mentions) => addDraft({ kind: 'thread', draftId: nextDraftId(), artifactVersion: commentVersion, anchor: { kind: 'general' }, body, mentions }, setSendError)}
              onReply={(threadId, body, mentions) => addDraft({ kind: 'reply', draftId: nextDraftId(), artifactVersion: commentVersion, threadId, body, mentions }, setSendError)}
              onSetStatus={(threadId, status) => {
                setSendError('');
                setThreadStatus({ artifactId, threadId, status, resolvedInVersion: status === 'resolved' ? (latestNo ?? shownNo) : null, ...artifactRequestAuth })
                  .unwrap()
                  .catch((err: any) => setSendError(`Couldn't ${status === 'resolved' ? 'resolve' : 'reopen'} the comment: ${String(err?.message || 'request failed')}`));
              }}
            />
          </div>
        ) : null}
        </div>
      </div>
    </div>
  );
}
