import { useEffect, useMemo, useState } from 'react';
import { useSelector } from 'react-redux';
import { VaultText, useDecryptedText } from './vault/VaultText';
import { selectIsVaultUnlocked } from '../store/vaultSlice';
import { containsVaultArmored, getActiveVaultKey } from '../utils/vaultContent';
import { openArtifactContentBlob, safeArtifactAltText, type ArtifactLockReason } from '../utils/artifactContentVault';
import { isAudioArtifact } from '../utils/audioArtifact';
import { isVideoArtifact } from '../utils/videoArtifact';
import { ArtifactAudioPreview, ArtifactVideoPreview } from './ArtifactAudioPreview';

export type ArtifactPreviewMeta = {
  artifact_id?: string;
  artifactId?: string;
  id?: string;
  name?: string;
  kind?: string;
  mime?: string;
  content_type?: string;
  contentType?: string;
  ext?: string;
  size_bytes?: number;
  sizeBytes?: number;
};

type ArtifactPreviewSession = {
  daemonUrl?: string;
  clientToken?: string;
};

type ArtifactPreviewState = {
  id: string;
  meta: ArtifactPreviewMeta | null;
  isImage: boolean;
  contentUrl: string;
  loadingMeta: boolean;
  loadingContent: boolean;
  error: string;
  /** The content is vault-sealed and this device cannot open it now; `contentUrl` stays empty. */
  locked: boolean;
  lockReason: ArtifactLockReason;
};

function artifactIdOf(row: ArtifactPreviewMeta | null | undefined, fallback = ''): string {
  return String(row?.artifact_id || row?.artifactId || row?.id || fallback || '');
}

function artifactName(row: ArtifactPreviewMeta | null | undefined, fallback: string): string {
  return String(row?.name || fallback || 'artifact');
}

function artifactMime(row: ArtifactPreviewMeta | null | undefined): string {
  return String(row?.mime || row?.content_type || row?.contentType || '').toLowerCase();
}

function artifactExt(row: ArtifactPreviewMeta | null | undefined): string {
  const explicit = String(row?.ext || '').toLowerCase().replace(/^\./, '');
  if (explicit) return explicit;
  const name = String(row?.name || '').toLowerCase();
  // A sealed name's "extension" is base64 ciphertext, not a file type.
  if (containsVaultArmored(name)) return '';
  const dot = name.lastIndexOf('.');
  return dot >= 0 ? name.slice(dot + 1) : '';
}

export function isArtifactImage(row: ArtifactPreviewMeta | null | undefined): boolean {
  const kind = String(row?.kind || '').toLowerCase();
  const mime = artifactMime(row);
  const ext = artifactExt(row);
  return kind === 'image' || kind === 'png' || kind === 'jpeg' || kind === 'jpg' || mime.startsWith('image/') || ext === 'png' || ext === 'jpg' || ext === 'jpeg' || ext === 'gif' || ext === 'webp';
}

function normalizeSession(sessionProp: ArtifactPreviewSession | undefined, storeSession: any): ArtifactPreviewSession {
  return sessionProp || storeSession || {};
}

function authToken(session: ArtifactPreviewSession): string {
  const token = String(session?.clientToken || '').trim();
  // The v1 shell passes a sentinel token while relying on Authentik/cookie auth.
  // Do not send it as a bearer token; Hub rejects unsupported Authorization.
  return token && token !== 'v1' ? token : '';
}

function joinArtifactUrl(daemonUrl: string | undefined, path: string): string {
  const base = String(daemonUrl || '').replace(/\/$/, '');
  return base ? `${base}${path}` : path;
}

async function fetchArtifactJson(url: string, token: string, signal: AbortSignal): Promise<any> {
  const response = await fetch(url, {
    credentials: 'include',
    signal,
    headers: token ? { Authorization: `Bearer ${token}` } : undefined,
  });
  if (!response.ok) throw new Error(`Artifact metadata failed (${response.status})`);
  const body = await response.json();
  return body?.artifact || body?.data || body;
}

async function fetchArtifactBlob(url: string, token: string, signal: AbortSignal): Promise<Blob> {
  const response = await fetch(url, {
    credentials: 'include',
    signal,
    headers: token ? { Authorization: `Bearer ${token}` } : undefined,
  });
  if (!response.ok) throw new Error(`Artifact image failed (${response.status})`);
  return response.blob();
}

/** Placeholder for an image preview that has no displayable URL yet. Never ciphertext. */
export function artifactPreviewStatusText(preview: Pick<ArtifactPreviewState, 'locked' | 'lockReason' | 'loadingContent' | 'loadingMeta'>): string {
  if (preview.locked) return preview.lockReason === 'other_vault' ? 'Encrypted by a previous vault' : 'Encrypted — unlock vault to view';
  if (preview.loadingContent || preview.loadingMeta) return 'Loading image…';
  return 'Image unavailable';
}

/** Accessible name for an artifact image: the decrypted name, else `fallback` (never ciphertext). */
export function useArtifactAltText(name: string | null | undefined, fallback: string): string {
  const decrypted = useDecryptedText(name || '');
  return safeArtifactAltText(decrypted.text, fallback);
}

export function useArtifactPreview({ artifactId = '', artifact = null, session: sessionProp }: { artifactId?: string; artifact?: ArtifactPreviewMeta | null; session?: ArtifactPreviewSession }): ArtifactPreviewState {
  const storeSession = useSelector((state: any) => state.chat?.session);
  const session = normalizeSession(sessionProp, storeSession);
  const token = authToken(session);
  const id = artifactId || artifactIdOf(artifact);
  const propMeta = artifact || null;
  const [fetchedMeta, setFetchedMeta] = useState<ArtifactPreviewMeta | null>(null);
  const [loadingMeta, setLoadingMeta] = useState(false);
  const [contentUrl, setContentUrl] = useState('');
  const [loadingContent, setLoadingContent] = useState(false);
  const [error, setError] = useState('');
  const [lockReason, setLockReason] = useState<ArtifactLockReason>('');
  const isUnlocked = useSelector(selectIsVaultUnlocked);

  useEffect(() => {
    setFetchedMeta(null);
    setError('');
    if (!id || propMeta) return;
    let cancelled = false;
    const abort = new AbortController();
    setLoadingMeta(true);
    fetchArtifactJson(joinArtifactUrl(session.daemonUrl, `/api/v1/artifacts/${encodeURIComponent(id)}`), token, abort.signal)
      .then((meta) => { if (!cancelled) setFetchedMeta(meta || null); })
      .catch((err) => { if (!cancelled) setError(String(err?.message || err || 'Artifact metadata failed')); })
      .finally(() => { if (!cancelled) setLoadingMeta(false); });
    return () => { cancelled = true; abort.abort(); };
  }, [id, propMeta, session.daemonUrl, token]);

  const meta = propMeta || fetchedMeta;
  const image = isArtifactImage(meta);

  // `isUnlocked` re-runs this so a sealed image appears on unlock and is dropped on lock.
  useEffect(() => {
    setContentUrl('');
    setLockReason('');
    if (!id || !image) return;
    let cancelled = false;
    const abort = new AbortController();
    let nextUrl = '';
    setLoadingContent(true);
    fetchArtifactBlob(joinArtifactUrl(session.daemonUrl, `/api/v1/artifacts/${encodeURIComponent(id)}/content`), token, abort.signal)
      // The active CryptoKey is a module-level ref, so it is read when the bytes arrive.
      .then((blob) => openArtifactContentBlob(blob, isUnlocked ? getActiveVaultKey() : null))
      .then((opened) => {
        if (cancelled) return;
        // Never make an object URL from ciphertext: the <img> would fail and paint its alt.
        if (opened.locked) {
          setLockReason(opened.lockReason || 'locked');
          return;
        }
        nextUrl = URL.createObjectURL(opened.blob);
        setContentUrl(nextUrl);
      })
      .catch((err) => { if (!cancelled) setError(String(err?.message || err || 'Artifact image failed')); })
      .finally(() => { if (!cancelled) setLoadingContent(false); });
    return () => {
      cancelled = true;
      abort.abort();
      if (nextUrl) URL.revokeObjectURL(nextUrl);
    };
  }, [id, image, session.daemonUrl, token, isUnlocked]);

  return useMemo(() => ({
    id,
    meta,
    isImage: image,
    contentUrl,
    loadingMeta,
    loadingContent,
    error,
    locked: lockReason !== '',
    lockReason,
  }), [id, meta, image, contentUrl, loadingMeta, loadingContent, error, lockReason]);
}

export function ArtifactImagePreview({
  artifactId,
  artifact,
  session,
  debugId,
  alt,
  className = 'h-full w-full object-cover',
  placeholderClassName = 'grid h-full w-full place-items-center text-xs text-faint',
}: {
  artifactId?: string;
  artifact?: ArtifactPreviewMeta | null;
  session?: ArtifactPreviewSession;
  debugId: string;
  alt?: string;
  className?: string;
  placeholderClassName?: string;
}) {
  const preview = useArtifactPreview({ artifactId, artifact, session });
  const altText = useArtifactAltText(alt || preview.meta?.name, 'Artifact image');
  if (!preview.isImage) return <span className={placeholderClassName}>No preview</span>;
  if (!preview.contentUrl) return <span className={placeholderClassName}>{artifactPreviewStatusText(preview)}</span>;
  return <img data-debug-id={debugId} src={preview.contentUrl} alt={altText} loading="lazy" className={className} />;
}

export function ArtifactAttachmentPreview({
  artifactId,
  artifact,
  session,
  debugId,
  href,
}: {
  artifactId: string;
  artifact?: ArtifactPreviewMeta | null;
  session?: ArtifactPreviewSession;
  debugId: string;
  href?: string;
}) {
  const preview = useArtifactPreview({ artifactId, artifact, session });
  const id = preview.id || artifactId;
  const label = artifactName(preview.meta, id);
  const altText = useArtifactAltText(preview.meta?.name, 'Artifact image');
  const target = href || `#/library/artifacts/${encodeURIComponent(id)}`;

  // REQ-VOICE-3: audio plays inline from vault-decrypted content (useArtifactContentState).
  if (isAudioArtifact(preview.meta)) {
    return <ArtifactAudioPreview artifactId={id} meta={preview.meta} session={session} debugId={debugId} href={target} label={label} />;
  }

  if (isVideoArtifact(preview.meta)) {
    return <ArtifactVideoPreview artifactId={id} meta={preview.meta} session={session} debugId={debugId} href={target} label={label} />;
  }

  if (preview.isImage) {
    // The picture itself at its own shape, rounded, opening the artifact; the name is its
    // alt text and tooltip. A placeholder holds room while it loads; the list keeps the
    // reader's place when the picture replaces it (ChatMessageList REQ-SCROLL-3/4).
    return (
      <a data-debug-id={`${debugId}-link`} href={target} title={altText}
        className="block w-fit max-w-[min(360px,100%)] min-w-0 rounded-xl focus-visible:outline-none focus-visible:shadow-focus">
        {preview.contentUrl ? (
          <img data-debug-id={`${debugId}-image`} src={preview.contentUrl} alt={altText} loading="lazy"
            className="block max-h-80 w-auto max-w-full rounded-xl border border-subtle object-contain transition-opacity hover:opacity-90" />
        ) : (
          <span className="grid h-40 w-[min(360px,100%)] place-items-center rounded-xl bg-neutral-soft px-3 text-xs text-faint">{artifactPreviewStatusText(preview)}</span>
        )}
      </a>
    );
  }

  return (
    <a data-debug-id={`${debugId}-link`} href={target} className="flex min-w-0 max-w-full items-center gap-1 rounded bg-info-soft px-2 py-1 text-caption text-accent hover:bg-neutral-soft">
      <span className="opacity-70">▣</span>
      <span className="truncate">{preview.loadingMeta ? id : <VaultText value={label} fallback={id} />}</span>
    </a>
  );
}
