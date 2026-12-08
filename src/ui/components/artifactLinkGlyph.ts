/**
 * The small glyph in front of an artifact link in rendered Markdown, by what the
 * artifact is. Plain SVG strings (the Markdown renderer emits HTML, not React), drawn
 * like the `@ui` Icon set: 24 box, currentColor, 1.7 stroke.
 */
import { isAudioArtifact } from '../utils/audioArtifact';
import { isVideoArtifact } from '../utils/videoArtifact';

export type ArtifactGlyphKind = 'file' | 'image' | 'video' | 'audio' | 'page' | 'table';

const PATHS: Record<ArtifactGlyphKind, string> = {
  file: '<path d="M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8z"></path><path d="M14 3v5h5"></path>',
  image: '<rect x="3" y="4" width="18" height="16" rx="2"></rect><circle cx="9" cy="10" r="1.6"></circle><path d="m21 16-5-5-9 9"></path>',
  video: '<rect x="3" y="4" width="18" height="16" rx="2"></rect><path d="M7 4v16M17 4v16M3 9h4M3 15h4M17 9h4M17 15h4"></path>',
  audio: '<path d="M9 18V5l11-2v13"></path><circle cx="6.5" cy="18" r="2.5"></circle><circle cx="17.5" cy="16" r="2.5"></circle>',
  page: '<rect x="3" y="4" width="18" height="16" rx="2"></rect><path d="M3 9h18M7 6.5h.01M10 6.5h.01"></path>',
  table: '<rect x="3" y="4" width="18" height="16" rx="2"></rect><path d="M3 10h18M3 15h18M10 4v16"></path>',
};

export function artifactGlyphSvg(kind: ArtifactGlyphKind = 'file'): string {
  return `<svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false">${PATHS[kind] || PATHS.file}</svg>`;
}

type GlyphMeta = { kind?: string; mime?: string; content_type?: string; ext?: string; name?: string } | null | undefined;

export function artifactGlyphKind(meta: GlyphMeta): ArtifactGlyphKind {
  if (!meta) return 'file';
  const kind = String(meta.kind || '').toLowerCase();
  const mime = String(meta.mime || meta.content_type || '').toLowerCase();
  if (isVideoArtifact(meta as any)) return 'video';
  if (isAudioArtifact(meta as any)) return 'audio';
  if (['png', 'jpeg', 'jpg', 'gif', 'webp', 'svg', 'image'].includes(kind) || mime.startsWith('image/')) return 'image';
  if (kind === 'html' || mime === 'text/html') return 'page';
  if (kind === 'csv' || mime === 'text/csv') return 'table';
  return 'file';
}
