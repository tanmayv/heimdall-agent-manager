import { useEffect, useMemo, useRef } from 'react';
import { useDispatch, useSelector } from 'react-redux';
import { artifactsApi } from '../api/endpoints/artifacts';
import { highlightCode, getActiveShikiTheme } from '../utils/codeHighlight';
import { DiagramSyntaxError, diagramImageUrl, diagrams } from './diagramFrame';
import { escapeHtml, normalizeMarkdownSource, renderCardMarkdown, renderMarkdown } from './markdownRender';
import { useStreamReveal, type StreamRevealOptions } from './chat/streamReveal';
import { artifactGlyphKind, artifactGlyphSvg } from './artifactLinkGlyph';
import { openArtifactPage } from '../utils/artifactPage';
import { parseArtifactVersion } from '../utils/artifactRef';
import { externalLinkAuxContent, resolveMarkdownLink } from './markdownLinks';
import { useMarkdownAuxOpener } from './markdownLinkContext';
import { containsVaultArmored, decryptEmbeddedVaultTokens, maskVaultArmored } from '../utils/vaultContent';

export {
  ARTIFACT_ID_PATTERN,
  RESOURCE_ID_PREFIXES,
  RESOURCE_TYPE_CONFIG,
  artifactIdFromPageUrl,
  artifactIdFromUri,
  artifactRefFromPageUrl,
  artifactRefFromUri,
  artifactRefFromText,
  autolinkResourceIds,
  escapeHtml,
  renderMarkdown,
} from './markdownRender';
export type { ArtifactRef, ResourceIdPrefix } from './markdownRender';

export type MarkdownTextSelection = {
  selectedText: string;
  rect?: { left: number; bottom: number };
};

export type MarkdownBodyProps = {
  source: string;
  className?: string;
  compact?: boolean;
  variant?: 'conversation';
  copyAll?: boolean;
  'data-debug-id'?: string;
  /**
   * Overrides where an artifact link opens. Without it an artifact opens in the
   * surrounding side panel, or else its page in this tab (see markdownLinks.ts).
   */
  /** `versionNo` is the pinned version of an `artifact://<id>@vN` link, or null for latest. */
  onArtifactClick?: (artifactId: string, versionNo?: number | null) => void;
  onTextSelectionChange?: (selection: MarkdownTextSelection | null) => void;
  /** Word-by-word reveal of a live reply (chat/streamReveal.ts). Omit to render instantly. */
  reveal?: StreamRevealOptions;
  /** Inside an attention card: IDs are never shown (these are the card's own). See renderCardMarkdown. */
  cardRefs?: readonly string[];
};

function csvEscape(value: string): string {
  const normalized = String(value || '').replace(/\r?\n/g, ' ').trim();
  if (/[",\n]/.test(normalized)) return `"${normalized.replace(/"/g, '""')}"`;
  return normalized;
}

function tableToCsv(table: HTMLTableElement): string {
  return Array.from(table.querySelectorAll('tr')).map((row) => (
    Array.from(row.querySelectorAll('th,td')).map((cell) => csvEscape(cell.textContent || '')).join(',')
  )).join('\n');
}

export function readMarkdownSelection(root: HTMLElement): MarkdownTextSelection | null {
  const selection = window.getSelection?.() || document.getSelection?.();
  if (!selection || selection.rangeCount !== 1 || selection.isCollapsed) return null;
  const range = selection.getRangeAt(0);
  const commonAncestor = range.commonAncestorContainer;
  if (!root.contains(commonAncestor)) return null;
  if (selection.anchorNode && !root.contains(selection.anchorNode)) return null;
  if (selection.focusNode && !root.contains(selection.focusNode)) return null;
  const excluded = 'button, input, textarea, select, [contenteditable="true"], [data-quote-exclude]';
  const element = (node: Node | null) => node?.nodeType === 1 ? node as Element : node?.parentElement;
  if (element(selection.anchorNode)?.closest(excluded) || element(selection.focusNode)?.closest(excluded)) return null;
  if (Array.from(root.querySelectorAll(excluded)).some(node => range.intersectsNode(node))) return null;
  const selectedText = selection.toString();
  if (!selectedText.trim()) return null;
  const rect = range.getBoundingClientRect?.();
  return { selectedText, rect: rect ? { left: rect.left, bottom: rect.bottom } : undefined };
}

export async function renderMermaidElement(
  container: HTMLElement,
  isCancelled: () => boolean = () => false
): Promise<boolean> {
  const block = container.closest('.mermaid-block') as HTMLElement | null;
  const code = block?.getAttribute('data-mermaid-code') || container.textContent || '';
  if (!code.trim()) return false;
  try {
    const theme = document.documentElement.dataset.appearance === 'light' ? 'default' : 'dark';
    const { svg, width, height } = await diagrams.draw(code, theme);
    const image = document.createElement('img');
    image.src = diagramImageUrl(svg);
    image.width = Math.ceil(width);
    image.height = Math.ceil(height);
    image.alt = `Diagram: ${code.replace(/\s+/g, ' ').trim().slice(0, 500)}`;
    image.draggable = false;
    // An SVG that is not valid XML is a broken image: show the source instead.
    await image.decode();
    if (isCancelled()) return false;
    container.replaceChildren(image);
    container.setAttribute('data-mermaid-rendered', 'true');
    return true;
  } catch (err) {
    if (isCancelled()) return false;
    const reason = err instanceof DiagramSyntaxError ? 'Invalid diagram syntax' : 'This diagram could not be drawn';
    container.setAttribute('data-mermaid-rendered', 'error');
    container.innerHTML = `<div class="mb-2 flex items-center gap-1.5 rounded-md border border-warning/40 bg-warning-soft px-2.5 py-1 text-xs text-warning" data-debug-id="mermaid-syntax-error-indicator"><span>${reason}</span></div><pre class="font-mono text-[12px] leading-relaxed text-primary overflow-x-auto w-full" data-lang="mermaid"><code>${escapeHtml(code)}</code></pre>`;
    return false;
  }
}

export default function MarkdownBody({ source, className, compact, variant, copyAll = true, 'data-debug-id': dataDebugId, onArtifactClick, onTextSelectionChange, reveal, cardRefs }: MarkdownBodyProps) {
  const rootRef = useRef<HTMLDivElement | null>(null);
  const openInAux = useMarkdownAuxOpener();
  const refsKey = cardRefs?.join('\n');
  const html = useMemo(() => refsKey === undefined ? renderMarkdown(source || '', copyAll) : renderCardMarkdown(source || '', refsKey.split('\n')),
    [source, copyAll, refsKey]);
  useStreamReveal(rootRef, html, reveal);
  // Compact (chat) spacing lives in `.markdown-compact` (styles.css): a `space-y-*`
  // utility out-specifies the heading/paragraph margins and collapses every gap to 4px.
  const spacing = compact ? 'markdown-compact' : 'space-y-3';
  const dispatch = useDispatch<any>();
  const session = useSelector((state: any) => state.chat?.session || {});
  const clientToken = session?.clientToken || '';

  // Resolve artifact names from metadata and swap them into the rendered links, with
  // the glyph for the artifact's kind. Uses textContent (auto-escaped) so no untrusted
  // HTML is injected; a sealed name is decrypted, or keeps the ID fallback when this
  // device cannot read it, as does a link whose metadata is unavailable (UIART-5).
  useEffect(() => {
    const root = rootRef.current;
    if (!root) return undefined;
    const chips = Array.from(root.querySelectorAll('[data-artifact-id]')) as HTMLElement[];
    if (chips.length === 0) return undefined;
    let cancelled = false;
    const applyMeta = async (artifactId: string, artifact: any) => {
      const raw = String(artifact?.name || '');
      let name = raw;
      if (containsVaultArmored(raw)) {
        name = await decryptEmbeddedVaultTokens(raw).catch(() => '');
        if (containsVaultArmored(name) || name === maskVaultArmored(raw)) name = '';
      }
      if (cancelled) return;
      const glyph = artifactGlyphSvg(artifactGlyphKind(artifact));
      const nodes = Array.from(root.querySelectorAll(`[data-artifact-id="${artifactId}"]`)) as HTMLElement[];
      nodes.forEach((node) => {
        const icon = node.querySelector('[data-artifact-glyph="true"]') as HTMLElement | null;
        if (icon && artifact) icon.innerHTML = glyph;
        const label = node.querySelector('[data-artifact-label="true"]') as HTMLElement | null;
        // A link written with its own words keeps them; an ID reads as the artifact's name.
        if (label && name && (label.textContent === artifactId || label.hasAttribute('data-artifact-placeholder'))) {
          label.textContent = name;
          label.removeAttribute('data-artifact-placeholder');
        }
      });
    };
    chips.forEach((chip) => {
      const artifactId = chip.getAttribute('data-artifact-id') || '';
      if (!artifactId) return;
      if (!clientToken) return; // leave ID fallback in place
      const request = dispatch(artifactsApi.endpoints.fetchArtifactMeta.initiate({ artifactId }, { subscribe: false }));
      request.unwrap()
        .then((data: any) => applyMeta(artifactId, data?.artifact))
        .catch(() => undefined)
        .finally(() => { request.unsubscribe?.(); });
    });
    return () => { cancelled = true; };
  }, [html, clientToken, dispatch]);

  useEffect(() => {
    const root = rootRef.current;
    if (!root) return undefined;
    const containers = Array.from(root.querySelectorAll('.mermaid-block [data-mermaid-rendered="false"]')) as HTMLElement[];
    if (containers.length === 0) return undefined;

    let cancelled = false;

    containers.forEach((container) => { void renderMermaidElement(container, () => cancelled); });

    return () => {
      cancelled = true;
    };
  }, [html]);

  useEffect(() => {
    const root = rootRef.current;
    if (!root) return undefined;
    const containers = Array.from(root.querySelectorAll('[data-shiki-rendered="false"]')) as HTMLElement[];
    if (containers.length === 0) return undefined;

    let cancelled = false;
    // Keep chat syntax colors consistent across app themes to match the chat reference.
    const activeTheme = variant === 'conversation'
      ? { light: 'catppuccin-latte', dark: 'catppuccin-mocha' }
      : getActiveShikiTheme();

    containers.forEach(async (container) => {
      const code = container.getAttribute('data-code-raw') ?? container.querySelector('pre code')?.textContent ?? container.textContent ?? '';
      const lang = container.getAttribute('data-code-lang') || '';
      if (!code.trim() || !lang.trim()) {
        container.setAttribute('data-shiki-rendered', 'fallback');
        return;
      }

      try {
        const highlighted = await highlightCode(code, lang, activeTheme);
        if (cancelled) return;
        if (highlighted) {
          container.innerHTML = highlighted;
          container.setAttribute('data-shiki-rendered', 'true');
        } else {
          container.setAttribute('data-shiki-rendered', 'fallback');
        }
      } catch {
        if (cancelled) return;
        container.setAttribute('data-shiki-rendered', 'fallback');
      }
    });

    return () => {
      cancelled = true;
    };
  }, [html, variant]);

  useEffect(() => {
    const root = rootRef.current;
    if (!root) return undefined;
    const onClick = async (event: MouseEvent) => {
      const target = event.target as HTMLElement | null;
      // A modified or non-primary click keeps the browser's own behaviour (e.g. Cmd+click opens a new tab).
      const plainClick = !(event.defaultPrevented || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey);
      // An artifact link opens in the side panel, or its page in this window, never a new one.
      const artifactLink = target?.closest?.('[data-artifact-id]') as HTMLElement | null;
      if (artifactLink) {
        if (!plainClick && artifactLink.tagName === 'A') return;
        event.preventDefault();
        const artifactId = String(artifactLink.getAttribute('data-artifact-id') || '');
        if (!artifactId) return;
        // `artifact://<id>@vN` links open exactly version N; others open the latest.
        const versionNo = parseArtifactVersion(artifactLink.getAttribute('data-artifact-version'));
        if (onArtifactClick) onArtifactClick(artifactId, versionNo);
        else if (openInAux) openInAux({ type: 'artifact', artifactId, versionNo });
        else openArtifactPage(artifactId, versionNo);
        return;
      }
      const button = target?.closest?.('[data-markdown-copy-code="true"],[data-markdown-copy-table="true"],[data-markdown-copy-all="true"]') as HTMLButtonElement | null;
      if (button) {
        let text = '';
        if (button.matches('[data-markdown-copy-all="true"]')) {
          text = button.getAttribute('data-markdown-source') || normalizeMarkdownSource(source || '');
        } else if (button.matches('[data-markdown-copy-code="true"]')) {
          const wrapper = button.closest('.group');
          text = wrapper?.getAttribute('data-mermaid-code')
            || wrapper?.querySelector('[data-code-raw]')?.getAttribute('data-code-raw')
            || wrapper?.getAttribute('data-code-raw')
            || wrapper?.querySelector('pre code')?.textContent
            || wrapper?.querySelector('pre')?.textContent
            || '';
        } else {
          const wrapper = button.closest('.markdown-table');
          const table = wrapper?.querySelector('table') as HTMLTableElement | null;
          text = table ? tableToCsv(table) : '';
        }
        if (!text) return;
        await navigator.clipboard?.writeText(text).catch(() => undefined);
        if (button.matches('[data-markdown-copy-all="true"]')) {
          // The glyph is an inline SVG from the icon set, so the "copied" feedback
          // swaps MARKUP, not text — assigning textContent here would wipe the icon.
          const iconSpan = (button.querySelector('span') || button) as HTMLElement;
          const prevMarkup = iconSpan.innerHTML;
          const prevTitle = button.getAttribute('title') || 'Copy entire markdown';
          iconSpan.innerHTML = `<svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="m5 13 4 4L19 7"></path></svg>`;
          button.setAttribute('title', 'Copied!');
          window.setTimeout(() => {
            iconSpan.innerHTML = prevMarkup;
            button.setAttribute('title', prevTitle);
          }, 1200);
          return;
        }
        const previous = button.getAttribute('data-original-text') || button.textContent || 'Copy';
        if (!button.getAttribute('data-original-text')) {
          button.setAttribute('data-original-text', previous);
        }
        button.textContent = 'Copied';
        window.setTimeout(() => { button.textContent = previous; }, 1200);
        return;
      }

      const anchor = target?.closest?.('a[href]') as HTMLAnchorElement | null;
      if (!anchor || !plainClick || anchor.hasAttribute('download')) return;
      const link = resolveMarkdownLink(anchor.getAttribute('href') || '', window.location.origin);
      if (!link) return;
      const followRoute = (hash: string) => {
        event.preventDefault();
        const targetHash = hash.startsWith('#') ? hash.slice(1) : hash;
        if (window.location.hash === `#${targetHash}`) {
          window.dispatchEvent(new Event('hashchange'));
        } else {
          window.location.hash = targetHash;
        }
      };
      if (link.kind === 'route') {
        followRoute(link.hash);
      } else if (link.kind === 'aux') {
        if (link.content.type === 'artifact' && onArtifactClick) {
          event.preventDefault();
          onArtifactClick(link.content.artifactId, link.content.versionNo ?? null);
        } else if (openInAux) {
          event.preventDefault();
          openInAux(link.content, link.title);
        } else if (link.fallbackHash) {
          followRoute(link.fallbackHash);
        }
      } else if (openInAux) {
        // A web page opens in a Browser tab of the side panel. Without a panel the
        // link keeps its own target (a new tab): following it here would unload the app.
        event.preventDefault();
        const { content, title } = externalLinkAuxContent(link.url);
        openInAux(content, title);
      }
    };
    root.addEventListener('click', onClick);
    return () => root.removeEventListener('click', onClick);
  }, [html, source, onArtifactClick, openInAux]);

  useEffect(() => {
    const root = rootRef.current;
    if (!root || !onTextSelectionChange) return undefined;
    const emitSelection = () => onTextSelectionChange(readMarkdownSelection(root));
    root.addEventListener('mouseup', emitSelection);
    root.addEventListener('keyup', emitSelection);
    root.addEventListener('touchend', emitSelection);
    document.addEventListener('selectionchange', emitSelection);
    return () => {
      root.removeEventListener('mouseup', emitSelection);
      root.removeEventListener('keyup', emitSelection);
      root.removeEventListener('touchend', emitSelection);
      document.removeEventListener('selectionchange', emitSelection);
    };
  }, [html, onTextSelectionChange]);

  return (
    <div
      ref={rootRef}
      data-debug-id={dataDebugId}
      className={`markdown min-w-0 max-w-full overflow-hidden break-words [overflow-wrap:anywhere] ${spacing} text-sm text-primary ${variant === 'conversation' ? 'conversation-markdown' : ''} ${className || ''}`}
      dangerouslySetInnerHTML={{ __html: html }}
    />
  );
}
