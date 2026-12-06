// Video artifacts (kind `video`, e.g. `ham-ctl browser record stop --artifact`): detection
// and the media type for playback. Pure module (no React, no DOM) so it is unit-testable.

/** The kind agents give a recorded video. */
export const VIDEO_ARTIFACT_KIND = 'video';

/** Extensions that are video. `.webm`/`.mp4` count as video here; audio needs kind or mime. */
const VIDEO_EXT_MIME: Record<string, string> = {
  mp4: 'video/mp4',
  m4v: 'video/mp4',
  webm: 'video/webm',
  mov: 'video/quicktime',
};

export type VideoArtifactMeta = {
  kind?: string;
  type?: string;
  mime?: string;
  content_type?: string;
  contentType?: string;
  ext?: string;
  extension?: string;
  name?: string;
};

function lower(value: unknown): string {
  return String(value ?? '').trim().toLowerCase();
}

function metaMime(meta: VideoArtifactMeta): string {
  return lower(meta.mime || meta.content_type || meta.contentType).split(';')[0].trim();
}

function metaExt(meta: VideoArtifactMeta): string {
  const explicit = lower(meta.ext || meta.extension).replace(/^\./, '');
  if (explicit) return explicit;
  const name = lower(meta.name);
  const dot = name.lastIndexOf('.');
  return dot >= 0 ? name.slice(dot + 1) : '';
}

/** True for kind `video`, any `video/*` mime, or a video extension with no other explicit mime. */
export function isVideoArtifact(meta: VideoArtifactMeta | null | undefined): boolean {
  if (!meta) return false;
  const kind = lower(meta.kind || meta.type);
  if (kind === VIDEO_ARTIFACT_KIND) return true;
  // Audio kinds keep their audio player even when the container is MP4 or WebM.
  if (kind === 'audio' || kind === 'voice') return false;
  const mime = metaMime(meta);
  if (mime.startsWith('video/')) return true;
  if (mime && mime !== 'application/octet-stream') return false;
  return Boolean(VIDEO_EXT_MIME[metaExt(meta)]);
}

/**
 * The media type to give the decrypted blob. Vault payloads come back as
 * `application/octet-stream`; a typed blob lets <video> pick a decoder.
 */
export function videoMimeForArtifact(meta: VideoArtifactMeta | null | undefined): string {
  if (!meta) return '';
  const mime = metaMime(meta);
  if (mime.startsWith('video/')) return mime;
  return VIDEO_EXT_MIME[metaExt(meta)] || (isVideoArtifact(meta) ? 'video/mp4' : '');
}

/** Status line for video content that is not playable (yet): loading, locked, failed. */
export function videoContentStatus(state: { loading: boolean; error: string; locked: boolean; lockReason?: string; blob: Blob | null }): string {
  if (state.locked) {
    return state.lockReason === 'other_vault'
      ? 'Encrypted by a previous vault. This video cannot be opened.'
      : 'Encrypted video. Unlock the vault to play it.';
  }
  if (state.error) return 'Video unavailable.';
  if (state.loading || !state.blob) return 'Loading video…';
  return '';
}
