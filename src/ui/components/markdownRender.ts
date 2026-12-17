/**
 * Pure markdown -> HTML renderer used by MarkdownBody (no React / DOM), so its
 * parsing rules can be executed directly by tests.
 */
import { artifactGlyphSvg } from './artifactLinkGlyph';
import {
  ARTIFACT_VERSION_SUFFIX_PATTERN,
  artifactPageHash,
  artifactVersionFromSearch,
  parseArtifactVersion,
  type ArtifactRef,
} from '../utils/artifactRef';

export type { ArtifactRef } from '../utils/artifactRef';

export const ARTIFACT_ID_PATTERN = 'art_[0-9A-Za-z][0-9A-Za-z_]*';
// `artifact://<id>` resolves to the latest version; `artifact://<id>@vN` pins N (REQ-ART-V5).
const ARTIFACT_URI_PATTERN = `artifact://(${ARTIFACT_ID_PATTERN})(?:${ARTIFACT_VERSION_SUFFIX_PATTERN})?`;
// The (?![\w@]) keeps a malformed suffix (`@v0`, `@v01`, `@vx`) from linking the
// artifact while leaving the rest as text, which would silently open "latest".
const ARTIFACT_TOKEN_RE = new RegExp(`(^|[^"'>])(${ARTIFACT_URI_PATTERN})(?![\\w@])`, 'g');
const ARTIFACT_MARKDOWN_LINK_RE = new RegExp(`\\[([^\\]\\n]+)\\]\\((${ARTIFACT_URI_PATTERN})\\)`, 'g');
const ARTIFACT_URI_ONLY_RE = new RegExp(`^${ARTIFACT_URI_PATTERN}$`);
// The app's own artifact page, on any host and with or without hash routing:
// `https://host/#/library/artifacts/art_x`, `https://host/library/artifacts/art_x`, `#/library/artifacts/art_x`.
// A `?v=N` query pins the version.
const ARTIFACT_PAGE_URL_RE = new RegExp(`^(?:https?://[^\\s/]+(?:/[^\\s#]*)?)?(?:#)?/library/artifacts/(${ARTIFACT_ID_PATTERN})/?(\\?[^\\s#]*)?(?:#[^\\s]*)?$`);
// A bare artifact ID as the Hub issues it (`art_` and hex), so snake_case words like `art_history` stay text.
// `art_<hex>@vN` (the ham-ctl id argument form) pins the version too.
const BARE_ARTIFACT_ID_RE = new RegExp(`(^|[^\\w/:#-])(art_[0-9a-f]{12,32})(?:${ARTIFACT_VERSION_SUFFIX_PATTERN})?(?![\\w@-])`, 'g');
const BARE_ARTIFACT_ID_ONLY_RE = new RegExp(`^(art_[0-9a-f]{12,32})(?:${ARTIFACT_VERSION_SUFFIX_PATTERN})?$`);

function refOf(artifactId: string, version: string | undefined): ArtifactRef {
  return { artifactId, versionNo: parseArtifactVersion(version) };
}

/** The artifact (and pinned version, from `?v=N`) of a link to the app's artifact page. */
export function artifactRefFromPageUrl(url: string): ArtifactRef | null {
  const match = String(url || '').match(ARTIFACT_PAGE_URL_RE);
  if (!match?.[1]) return null;
  return { artifactId: match[1], versionNo: artifactVersionFromSearch(match[2] || '') };
}

export function artifactIdFromPageUrl(url: string): string {
  return artifactRefFromPageUrl(url)?.artifactId || '';
}

export const RESOURCE_ID_PREFIXES = ['agt_', 'iss_', 'inst_', 'mem_', 'proj_', 'chain_', 'act_', 'sh_'] as const;
export type ResourceIdPrefix = typeof RESOURCE_ID_PREFIXES[number];

export const RESOURCE_TYPE_CONFIG: Record<ResourceIdPrefix, { route: string; type: string }> = {
  agt_: { route: 'agents', type: 'agent' },
  iss_: { route: 'issues', type: 'issue' },
  inst_: { route: 'conversations', type: 'conversation' },
  mem_: { route: 'memory', type: 'memory' },
  proj_: { route: 'projects', type: 'project' },
  chain_: { route: 'chains', type: 'chain' },
  act_: { route: 'actions', type: 'action' },
  sh_: { route: 'shells', type: 'shell' },
};

const RESOURCE_ID_RE = /(^|[^A-Za-z0-9_])((?:agt_|iss_|inst_|mem_|proj_|chain_|act_|sh_)[A-Za-z0-9_-]+)(?=[^A-Za-z0-9_-]|$)/g;

export function autolinkResourceIds(html: string): string {
  if (!html) return '';
  const tokens = html.split(/(<[^>]+>)/g);
  let inAnchor = 0;
  let inButton = 0;
  let inCode = 0;
  let inPre = 0;

  return tokens.map((token) => {
    if (token.startsWith('<') && token.endsWith('>')) {
      const isClosing = token.startsWith('</');
      const isSelfClosing = token.endsWith('/>');
      const tagMatch = token.match(/^<\/?\s*([a-zA-Z0-9]+)/);
      const tag = tagMatch ? tagMatch[1].toLowerCase() : '';

      if (isClosing) {
        if (tag === 'a') inAnchor = Math.max(0, inAnchor - 1);
        else if (tag === 'button') inButton = Math.max(0, inButton - 1);
        else if (tag === 'code') inCode = Math.max(0, inCode - 1);
        else if (tag === 'pre') inPre = Math.max(0, inPre - 1);
      } else if (!isSelfClosing) {
        if (tag === 'a') inAnchor++;
        else if (tag === 'button') inButton++;
        else if (tag === 'code') inCode++;
        else if (tag === 'pre') inPre++;
      }
      return token;
    }

    if (inAnchor > 0 || inButton > 0 || inCode > 0 || inPre > 0) {
      return token;
    }

    return token.replace(RESOURCE_ID_RE, (_full, prefixChar, id) => {
      const prefix = (RESOURCE_ID_PREFIXES as readonly string[]).find((p) => id.startsWith(p)) as ResourceIdPrefix | undefined;
      if (!prefix) return _full;
      const { route, type } = RESOURCE_TYPE_CONFIG[prefix];
      return `${prefixChar}<a href="#/${route}/${id}" data-resource-id="${id}" data-resource-type="${type}" class="font-mono text-accent underline decoration-accent/40 hover:decoration-accent">${id}</a>`;
    });
  }).join('');
}

/** `artifact://<id>` (latest) or `artifact://<id>@vN` (pinned); null for anything else. */
export function artifactRefFromUri(value: string): ArtifactRef | null {
  const match = String(value || '').trim().match(ARTIFACT_URI_ONLY_RE);
  return match?.[1] ? refOf(match[1], match[2]) : null;
}

export function artifactIdFromUri(value: string): string {
  return artifactRefFromUri(value)?.artifactId || '';
}

/**
 * Any written artifact reference: `artifact://<id>[@vN]`, a link to the artifact page
 * (`?v=N` pins), or a bare Hub ID (`art_<hex>[@vN]`).
 */
export function artifactRefFromText(value: string): ArtifactRef | null {
  const ref = String(value || '').trim();
  const bare = ref.match(BARE_ARTIFACT_ID_ONLY_RE);
  return artifactRefFromUri(ref) || artifactRefFromPageUrl(ref) || (bare ? refOf(bare[1], bare[2]) : null);
}

export function escapeHtml(value: string): string {
  return value
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

/**
 * Some senders deliver a whole message on one line with literal `\n` escapes; only
 * then are those expanded. A message that already has real newlines keeps its
 * literal `\n` (e.g. `printf("a\n")` inside code).
 */
export function normalizeMarkdownSource(source: string): string {
  const text = String(source || '');
  return text.includes('\n') ? text : text.replace(/\\n/g, '\n');
}

/**
 * An artifact reference as an inline link: a glyph for its kind, then its name (the ID
 * until MarkdownBody loads the name). It opens the artifact page in this window or app.
 */
function createArtifactLinkHtml(ref: ArtifactRef, initialLabelHtml = '', placeholder = false): string {
  const id = escapeHtml(ref.artifactId);
  const version = ref.versionNo;
  const label = placeholder ? `<span data-artifact-label="true" data-artifact-placeholder="true">Open</span>` : `<span data-artifact-label="true">${initialLabelHtml || id}</span>`;
  // A pinned link says which version it opens; the badge sits outside the label, so the
  // name lookup in MarkdownBody (which replaces an ID label) never drops it.
  const versionBadge = version != null ? `<span data-artifact-version-badge="true" class="ml-1 font-mono text-[0.85em] text-muted">v${version}</span>` : '';
  const versionAttr = version != null ? ` data-artifact-version="${version}"` : '';
  const debugId = `artifact-link-${id}${version != null ? `-v${version}` : ''}${placeholder ? '-code' : ''}`;
  const title = version != null ? `Open artifact version ${version}` : 'Open artifact';
  return `<a href="${escapeHtml(artifactPageHash({ artifactId: ref.artifactId, versionNo: version }))}" data-artifact-id="${id}"${versionAttr} data-artifact-link="true" data-debug-id="${debugId}" title="${title}" class="artifact-link ${LINK_CLASS}">`
    + `<span data-artifact-glyph="true" aria-hidden="true" class="mr-1 inline-block align-[-2px]">${artifactGlyphSvg('file')}</span>${label}${versionBadge}</a>`;
}

/**
 * A code span that is exactly an artifact reference stays code (the ID shows as written)
 * and gets a link right after it, reading "Open" until the artifact's name loads.
 */
function codeArtifactLink(code: string): string {
  const ref = artifactRefFromText(code);
  if (!ref) return '';
  return ' ' + createArtifactLinkHtml(ref, '', true);
}

// Inline placeholders: `\u0000<n>\u0000` stands for already-rendered HTML (code
// spans, escapes, links, URLs) so later emphasis/quote rules can never reach
// inside it. Restored at the end of renderInline.
const STASH_RE = /\u0000(\d+)\u0000/g;
const INLINE_TOKEN_RE = /\\([\\`*_{}[\]()#+\-.!~|<>'"])|`([^`\n]+)`/g;
const LINK_CLASS = 'text-accent underline decoration-accent/40 hover:decoration-accent';
const QUOTE_HTML = (inner: string) => `‘<span class="text-accent font-medium">${inner}</span>’`;

/** Trims sentence punctuation and an unbalanced `)` off an autolinked URL. */
function splitUrlTail(url: string): { url: string; tail: string } {
  let end = url.length;
  const entity = url.search(/&(?:lt|gt|quot|#39);/);
  if (entity >= 0) end = entity;
  let core = url.slice(0, end);
  for (;;) {
    const last = core.slice(-1);
    if (/[.,;:!?*_~]/.test(last)) { core = core.slice(0, -1); continue; }
    if (last === ')' && (core.match(/\(/g) || []).length < (core.match(/\)/g) || []).length) { core = core.slice(0, -1); continue; }
    break;
  }
  return { url: core, tail: url.slice(core.length) };
}

function renderEmphasis(text: string): string {
  let s = text;
  s = s.replace(/\*\*\*(?![\s*])([^*\n]*?[^\s*])\*\*\*/g, '<strong><em>$1</em></strong>');
  s = s.replace(/(^|[^A-Za-z0-9_])___(?![\s_])([^_\n]*?[^\s_])___(?![A-Za-z0-9_])/g, '$1<strong><em>$2</em></strong>');
  s = s.replace(/\*\*(?![\s*])([^*\n]*?[^\s*])\*\*/g, '<strong>$1</strong>');
  s = s.replace(/(^|[^A-Za-z0-9_])__(?![\s_])([^_\n]*?[^\s_])__(?![A-Za-z0-9_])/g, '$1<strong>$2</strong>');
  s = s.replace(/(^|[^*])\*(?![\s*])([^*\n]*?[^\s*])\*(?!\*)/g, '$1<em>$2</em>');
  s = s.replace(/(^|[^A-Za-z0-9_])_(?![\s_])([^_\n]*?[^\s_])_(?![A-Za-z0-9_])/g, '$1<em>$2</em>');
  s = s.replace(/~~(?!\s)([^~\n]*?\S)~~/g, '<del>$1</del>');
  return s;
}

function renderInline(text: string): string {
  const stash: string[] = [];
  const keep = (html: string) => `\u0000${stash.push(html) - 1}\u0000`;

  // 1. Backslash escapes and code spans, on the RAW text and in one left-to-right
  //    pass, so a backslash inside code stays literal and `\`` is not a code span.
  let s = text.replace(INLINE_TOKEN_RE, (_m, escapedChar: string | undefined, code: string | undefined) => (
    escapedChar !== undefined
      ? keep(escapeHtml(escapedChar))
      : keep(`<code class="font-mono text-[0.85em] font-medium text-accent">${escapeHtml(code || '')}</code>${codeArtifactLink(code || '')}`)
  ));
  s = escapeHtml(s);

  // 2. Artifact links/tokens, markdown links, then bare URLs — all stashed whole so
  //    `_` / `*` inside a URL can never become emphasis.
  //    A link or URL to the app's own artifact page is an artifact link too, so it opens here.
  s = s.replace(ARTIFACT_MARKDOWN_LINK_RE, (_m, label, _link, artifactId, version) => keep(createArtifactLinkHtml(refOf(artifactId, version), renderEmphasis(label))));
  s = s.replace(ARTIFACT_TOKEN_RE, (_m, prefix, _link, artifactId, version) => `${prefix}${keep(createArtifactLinkHtml(refOf(artifactId, version)))}`);
  // URLs were HTML-escaped above (`&` -> `&amp;`), so a page link's query is unescaped
  // before its `?v=N` is read.
  const pageRef = (url: string) => artifactRefFromPageUrl(url.replace(/&amp;/g, '&'));
  s = s.replace(/\[([^\]\n]+)\]\(((?:https?:\/\/|#|\/(?![\/\\]))(?:[^\s()]|\([^\s()]*\))+)\)/g, (_m, label: string, url: string) => {
    const ref = pageRef(url);
    if (ref) return keep(createArtifactLinkHtml(ref, renderEmphasis(label)));
    const targetRel = /^https?:\/\//i.test(url) ? ' target="_blank" rel="noreferrer"' : '';
    return keep(`<a href="${url}"${targetRel} class="${LINK_CLASS}">${renderEmphasis(label)}</a>`);
  });
  s = s.replace(/(^|[^\w/])(https?:\/\/[^\s\u0000]+)/g, (_m, prefix: string, raw: string) => {
    const { url, tail } = splitUrlTail(raw);
    if (!/^https?:\/\/[^/]/.test(url)) return `${prefix}${raw}`;
    const ref = pageRef(url);
    if (ref) return `${prefix}${keep(createArtifactLinkHtml(ref))}${tail}`;
    return `${prefix}${keep(`<a href="${url}" target="_blank" rel="noreferrer" class="${LINK_CLASS}">${url}</a>`)}${tail}`;
  });

  s = s.replace(BARE_ARTIFACT_ID_RE, (_m, prefix: string, artifactId: string, version: string | undefined) => `${prefix}${keep(createArtifactLinkHtml(refOf(artifactId, version)))}`);

  // 3. Quotations. Only an OPENING ‘ (U+2018) starts a curly quote and the closing ’
  //    must not run into a letter, so typographic apostrophes (I’m, I’ll, workers’)
  //    are never paired up. Straight quotes need a word boundary on both sides.
  s = s.replace(/(^|[\s([{“"—–-])‘(?!\s)([^‘’\n]+?)(?<!\s)’(?![\p{L}\p{N}])/gu, (_m, prefix, inner) => `${prefix}${QUOTE_HTML(inner)}`);
  s = s.replace(/(^|[\s([{]|&lt;)&#39;(?!\s)((?:(?!&#39;)[^‘’\n])+?)(?<!\s)&#39;(?=[\]})\s.,;:!?]|&gt;|$)/g, (_m, prefix, inner) => `${prefix}${QUOTE_HTML(inner)}`);

  // 4. Emphasis, then restore stashed HTML (stash entries may nest).
  s = renderEmphasis(s);
  for (let guard = 0; guard < 4 && s.includes('\u0000'); guard += 1) {
    s = s.replace(STASH_RE, (_m, index) => stash[Number(index)] ?? '');
  }
  return autolinkResourceIds(s);
}

function splitTableRow(line: string): string[] {
  let trimmed = line.trim();
  if (trimmed.startsWith('|')) trimmed = trimmed.slice(1);
  if (trimmed.endsWith('|')) trimmed = trimmed.slice(0, -1);
  const cells: string[] = [];
  let current = '';
  let escaped = false;
  for (const ch of trimmed) {
    if (escaped) {
      current += ch;
      escaped = false;
      continue;
    }
    if (ch === '\\') {
      escaped = true;
      continue;
    }
    if (ch === '|') {
      cells.push(current.trim());
      current = '';
    } else {
      current += ch;
    }
  }
  cells.push(current.trim());
  return cells;
}

function isTableSeparator(line: string): boolean {
  const cells = splitTableRow(line);
  return cells.length > 0 && cells.every((cell) => /^:?-{3,}:?$/.test(cell.trim()));
}

function isLikelyTableHeader(line: string, next?: string): boolean {
  return Boolean(next && line.includes('|') && isTableSeparator(next));
}

function renderTable(lines: string[], start: number): { html: string; nextIndex: number } {
  const headers = splitTableRow(lines[start]);
  const aligns = splitTableRow(lines[start + 1]).map((cell) => {
    const trimmed = cell.trim();
    if (trimmed.startsWith(':') && trimmed.endsWith(':')) return 'text-center';
    if (trimmed.endsWith(':')) return 'text-right';
    return 'text-left';
  });
  const rows: string[][] = [];
  let i = start + 2;
  while (i < lines.length && lines[i].trim() !== '' && lines[i].includes('|') && !/^```/.test(lines[i])) {
    rows.push(splitTableRow(lines[i]));
    i += 1;
  }
  const head = headers.map((cell, idx) => `<th class="whitespace-nowrap border-b border-subtle px-3 py-2 ${aligns[idx] || 'text-left'} font-semibold text-primary">${renderInline(cell)}</th>`).join('');
  const body = rows.map((row) => `<tr>${headers.map((_h, idx) => `<td class="whitespace-nowrap border-b border-subtle px-3 py-2 align-top ${aligns[idx] || 'text-left'}">${renderInline(row[idx] || '')}</td>`).join('')}</tr>`).join('');
  return {
    html: `<div class="markdown-table my-2 overflow-hidden rounded-xl border border-subtle"><div class="flex items-center justify-between border-b border-subtle bg-surface-raised px-3 py-1.5 text-caption text-muted"><span>table</span><button type="button" data-markdown-copy-table="true" class="rounded-md bg-neutral-soft px-2 py-1 text-xs text-primary opacity-80 hover:bg-surface-raised hover:opacity-100">Copy CSV</button></div><div class="overflow-x-auto"><table class="min-w-full border-collapse text-left text-sm"><thead class="bg-surface-raised"><tr>${head}</tr></thead><tbody>${body}</tbody></table></div></div>`,
    nextIndex: i,
  };
}

const HEADING_STYLES: Record<number, { tag: string; className: string }> = {
  1: { tag: 'h1', className: 'mt-3 text-xl font-bold text-accent' },
  2: { tag: 'h2', className: 'mt-2.5 text-lg font-semibold text-primary' },
  3: { tag: 'h3', className: 'mt-2 text-base font-medium text-muted' },
  4: { tag: 'h4', className: 'mt-1.5 text-sm font-medium text-muted' },
  5: { tag: 'h5', className: 'mt-1 text-xs font-medium text-muted' },
  6: { tag: 'h6', className: 'mt-1 text-xs font-medium text-muted' },
};

const LIST_ITEM_RE = /^(\s*)([-*+]|\d{1,9}[.)])\s+(.*)$/;
const FENCE_OPEN_RE = /^\s{0,3}(`{3,}|~{3,})\s*([\w+#.-]*)[^`]*$/;
const HR_RE = /^\s{0,3}([-*_])(?:\s*\1){2,}\s*$/;
// A line that starts a new block, so it can't continue a paragraph or list item.
const BLOCK_START_RE = /^(?:#{1,6}\s|\s{0,3}>|\s{0,3}(?:```|~~~)|\s*(?:[-*+]|\d{1,9}[.)])\s)/;

const indentOf = (line: string) => (line.match(/^\s*/)?.[0] || '').replace(/\t/g, '    ').length;
const isOrderedMarker = (marker: string) => /\d/.test(marker);

/** One list (and its nested lists), with blank lines between items allowed. */
function renderList(lines: string[], start: number): { html: string; nextIndex: number } {
  const first = lines[start].match(LIST_ITEM_RE)!;
  const indent = indentOf(lines[start]);
  const ordered = isOrderedMarker(first[2]);
  const startNumber = ordered ? parseInt(first[2], 10) : 1;
  const items: string[] = [];
  let i = start;
  while (i < lines.length) {
    const item = lines[i].match(LIST_ITEM_RE);
    if (!item || Math.abs(indentOf(lines[i]) - indent) > 1 || isOrderedMarker(item[2]) !== ordered) break;
    let text = item[3];
    const children: string[] = [];
    i += 1;
    while (i < lines.length) {
      const line = lines[i];
      if (line.trim() === '') {
        // Blank line: the list continues only into another item or indented content.
        let j = i;
        while (j < lines.length && lines[j].trim() === '') j += 1;
        if (j >= lines.length) { i = j; break; }
        const next = lines[j].match(LIST_ITEM_RE);
        const nextIndent = indentOf(lines[j]);
        const sameList = next && Math.abs(nextIndent - indent) <= 1 && isOrderedMarker(next[2]) === ordered;
        if (sameList || nextIndent > indent + 1) { i = j; continue; }
        break;
      }
      const lineIndent = indentOf(line);
      if (LIST_ITEM_RE.test(line)) {
        if (lineIndent > indent + 1) {
          const nested = renderList(lines, i);
          children.push(nested.html);
          i = nested.nextIndex;
          continue;
        }
        break; // sibling (or a different list) at this level
      }
      if (lineIndent > indent || !BLOCK_START_RE.test(line)) {
        text += ` ${line.trim()}`; // continuation of this item
        i += 1;
        continue;
      }
      break;
    }
    items.push(`<li>${renderInline(text)}${children.join('')}</li>`);
  }
  const html = ordered
    ? `<ol${startNumber !== 1 ? ` start="${startNumber}"` : ''} class="my-1 list-decimal space-y-0.5 pl-5">${items.join('')}</ol>`
    : `<ul class="my-1 list-disc space-y-0.5 pl-5">${items.join('')}</ul>`;
  return { html, nextIndex: i };
}

function renderBlocks(source: string): string {
  const lines = normalizeMarkdownSource(source).replace(/\r\n?/g, '\n').split('\n');
  const out: string[] = [];
  let i = 0;
  while (i < lines.length) {
    const line = lines[i];
    const fence = line.match(FENCE_OPEN_RE);
    if (fence) {
      const lang = fence[2] || '';
      const closeRe = new RegExp(`^\\s{0,3}${fence[1][0] === '`' ? '`' : '~'}{${fence[1].length},}\\s*$`);
      const body: string[] = [];
      i += 1;
      while (i < lines.length && !closeRe.test(lines[i])) {
        body.push(lines[i]);
        i += 1;
      }
      if (i < lines.length) i += 1;
      const escapedCode = escapeHtml(body.join('\n'));
      const langLabel = escapeHtml(lang || 'code');
      if (/^(?:mermaid|mermedai)$/i.test((lang || '').trim())) {
        out.push(`<div class="group my-2 overflow-hidden rounded-xl border border-subtle bg-surface mermaid-block" data-mermaid-code="${escapedCode}"><div class="flex items-center justify-between border-b border-subtle px-3 py-1.5 text-caption text-muted"><span class="font-mono">mermaid</span><button type="button" data-markdown-copy-code="true" data-debug-id="markdown-copy-code-btn" class="rounded-md bg-neutral-soft px-2 py-1 text-xs text-primary opacity-80 hover:bg-surface-raised hover:opacity-100">Copy</button></div><div class="mermaid-diagram-container p-3 overflow-x-auto flex flex-col items-center justify-center bg-surface-raised" data-mermaid-rendered="false"><pre class="font-mono text-[12px] leading-relaxed text-primary text-left w-full" data-lang="mermaid"><code>${escapedCode}</code></pre></div></div>`);
        continue;
      }
      out.push(`<div class="group my-2 overflow-hidden rounded-xl border border-subtle bg-surface" data-code-block="true"><div class="flex items-center justify-between border-b border-subtle px-3 py-1.5 text-caption text-muted"><span class="font-mono">${langLabel}</span><button type="button" data-markdown-copy-code="true" data-debug-id="markdown-copy-code-btn" class="rounded-md bg-neutral-soft px-2 py-1 text-xs text-primary opacity-80 hover:bg-surface-raised hover:opacity-100">Copy</button></div><div class="code-container" data-shiki-rendered="false" data-code-raw="${escapedCode}" data-code-lang="${escapeHtml(lang)}"><pre class="overflow-x-auto p-3 font-mono text-[12px] leading-relaxed text-primary" data-lang="${escapeHtml(lang)}"><code>${escapedCode}</code></pre></div></div>`);
      continue;
    }
    if (line.trim() === '') { i += 1; continue; }
    const heading = line.match(/^(#{1,6})\s+(.*?)(?:\s+#+)?\s*$/);
    if (heading) {
      const level = heading[1].length;
      const headingStyle = HEADING_STYLES[level] || HEADING_STYLES[6];
      out.push(`<${headingStyle.tag} class="${headingStyle.className}">${renderInline(heading[2])}</${headingStyle.tag}>`);
      i += 1;
      continue;
    }
    if (isLikelyTableHeader(line, lines[i + 1])) {
      const table = renderTable(lines, i);
      out.push(table.html);
      i = table.nextIndex;
      continue;
    }
    if (/^\s{0,3}>/.test(line)) {
      // Consecutive `>` lines form one quote; an empty `>` line is a paragraph break.
      const paragraphs: string[][] = [[]];
      while (i < lines.length && /^\s{0,3}>/.test(lines[i])) {
        const content = lines[i].replace(/^\s{0,3}>\s?/, '');
        if (content.trim() === '') paragraphs.push([]);
        else paragraphs[paragraphs.length - 1].push(content);
        i += 1;
      }
      const body = paragraphs.filter((p) => p.length > 0).map((p) => renderInline(p.join(' '))).join('<br /><br />');
      out.push(`<blockquote class="my-1 border-l-2 border-accent/40 pl-3 text-muted">${body}</blockquote>`);
      continue;
    }
    if (HR_RE.test(line)) {
      out.push('<hr class="my-2 border-subtle" />');
      i += 1;
      continue;
    }
    if (LIST_ITEM_RE.test(line)) {
      const list = renderList(lines, i);
      out.push(list.html);
      i = list.nextIndex;
      continue;
    }
    const paragraph: string[] = [line];
    i += 1;
    while (i < lines.length && lines[i].trim() !== '' && !isLikelyTableHeader(lines[i], lines[i + 1]) && !BLOCK_START_RE.test(lines[i]) && !HR_RE.test(lines[i])) {
      paragraph.push(lines[i]);
      i += 1;
    }
    out.push(`<p class="my-3 leading-relaxed">${paragraph.map((chunk) => renderInline(chunk)).join('<br />')}</p>`);
  }
  return out.join('');
}

export function renderMarkdown(source: string, copyAll = true): string {
  if (!source) return '';
  const raw = normalizeMarkdownSource(source);
  if (!raw.trim()) return '';
  if (!copyAll) return renderBlocks(source);
  const escapedSource = escapeHtml(raw);
  const copyBtn = `<div class="mb-1 flex items-center justify-end"><button type="button" data-markdown-copy-all="true" data-debug-id="markdown-copy-all-btn" data-markdown-source="${escapedSource}" title="Copy entire markdown" class="inline-flex h-6 w-6 items-center justify-center rounded-md border border-subtle bg-surface text-muted opacity-60 transition hover:bg-surface-raised hover:text-primary hover:opacity-100"><span aria-hidden="true" class="inline-flex"><svg viewBox=\"0 0 24 24\" width=\"14\" height=\"14\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.7\" stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\"><rect x=\"9\" y=\"9\" width=\"11\" height=\"11\" rx=\"2\"></rect><path d=\"M5 15V6a2 2 0 0 1 2-2h8\"></path></svg></span></button></div>`;
  return copyBtn + renderBlocks(source);
}

/** Inline Markdown only: emphasis, code, links. For one-line texts; `show` sees the text the reader would, never an address. */
export function renderInlineMarkdown(source: string, show: (text: string) => string = (text) => text): string {
  return showIdsAsNames(renderInline(source.replace(/\u0000/g, '')))
    .split(/(<[^>]+>)/g).map((token) => token.startsWith('<') ? token : show(token)).join('');
}

/** A Hub ID (prefix and long hex) or a commit hash. Snake case words such as `task_list` are not. */
const OPAQUE_ID_RE = /\b[a-z][a-z0-9_]*_[a-f0-9]{8,}\b|\b(?=[a-f0-9]{7,}\b)(?=[a-f0-9]*[a-f])(?=[a-f0-9]*[0-9])[a-f0-9]+\b/gi;
const ID_CHAR = '[A-Za-z0-9_-]';

function idMatcher(refs: readonly string[]): RegExp {
  const known = refs.filter((ref) => ref.length >= 5).map((ref) => `(?<!${ID_CHAR})${ref.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}(?!${ID_CHAR})`);
  return known.length ? new RegExp(`${known.join('|')}|${OPAQUE_ID_RE.source}`, 'gi') : OPAQUE_ID_RE;
}

/**
 * Rendered HTML for a surface that never shows a raw ID: a resource link reads as
 * its type and an artifact as "Artifact" until their names load; any other ID or
 * hash is masked, in code and diagrams too.
 */
function showIdsAsNames(html: string, refs: readonly string[] = []): string {
  const ids = idMatcher(refs);
  const isId = (text: string) => text.replace(ids, '') !== text;
  // The resource link being read: its type, or '' when it is not really an ID.
  let link: string | null = null;
  let artifactLabel = false;
  return html.split(/(<[^>]+>)/g).map((token) => {
    if (token.startsWith('<') && token.endsWith('>')) {
      const resource = token.match(/^<a [^>]*data-resource-id="([^"]*)" data-resource-type="([^"]*)"/);
      if (resource) {
        link = isId(resource[1]) ? resource[2] : '';
        return link ? token : '';
      }
      if (token === '</a>' && link !== null) {
        const open = link !== '';
        link = null;
        return open ? token : '';
      }
      artifactLabel = token.includes('data-artifact-label="true"');
      return token
        .replace(/ data-code-raw="[^"]*"/, (attr) => attr.replace(ids, '[id]'))
        // A bracket would change the diagram, and a colour is not a hash.
        .replace(/ data-mermaid-code="[^"]*"/, (attr) => attr.replace(ids, (id, ...rest) => {
          const at = rest.find((value) => typeof value === 'number') as number;
          return attr[at - 1] === '#' ? id : 'ref';
        }));
    }
    if (link) return `<span data-resource-label="true">${link[0].toUpperCase()}${link.slice(1)}</span>`;
    if (artifactLabel && isId(token)) return 'Artifact';
    return token.replace(ids, '[id]');
  }).join('');
}

const DIAGRAM_HEADER = '<span class="font-mono">mermaid</span>';
const ENLARGE_BUTTON = '<button type="button" data-diagram-enlarge="true" class="ml-auto mr-2 rounded-md bg-neutral-soft px-2 py-1 text-xs text-primary opacity-80 hover:bg-surface-raised hover:opacity-100">Enlarge</button>';

/** Markdown inside an attention card: no raw IDs (`refs` are the card's own), no copy-all, diagrams can be enlarged. */
export function renderCardMarkdown(source: string, refs: readonly string[] = []): string {
  return showIdsAsNames(renderMarkdown(source, false), refs).replaceAll(DIAGRAM_HEADER, DIAGRAM_HEADER + ENLARGE_BUTTON);
}
