// Anchored artifact annotations (REQ-ART-U3/U4, docs/plans/artifact-versioning-annotations.md).
//
// Three anchor families, each resilient across versions:
//   - TextQuoteAnchor (Markdown / text / json / diff): W3C-style exact quote with
//     prefix/suffix context and a fallback line range, re-anchored fuzzily.
//   - ImageBboxAnchor (image / video): a normalized 0..1 box (+ timestampMs on video).
//   - HtmlNodeAnchor (html-bundle): page path + semantic selector + text quote, with a
//     normalized bbox and the viewport width as the last resort.
//
// Vault boundary: quote fields (exact / prefix / suffix and the html textQuote) are
// sealed by the caller before they leave the browser; this module only shapes the
// plaintext objects and the wire form (see anchorToWire / anchorFromWire).

export type TextQuoteAnchor = {
  kind: 'text';
  exact: string;
  prefix: string;
  suffix: string;
  /** 1-based, inclusive; 0 when unknown. */
  lineStart: number;
  lineEnd: number;
};

export type NormalizedBox = { x: number; y: number; w: number; h: number };

export type ImageBboxAnchor = {
  kind: 'image_bbox' | 'video_bbox';
  bbox: NormalizedBox;
  /** Video only: the playback position the box was drawn at. */
  timestampMs?: number;
};

export type HtmlNodeAnchor = {
  kind: 'html_node';
  /** The bundle page (relative path, e.g. `index.html`). */
  pagePath: string;
  /** Semantic CSS selector, preferring `#id` and `[data-*]`. */
  selector: string;
  /** The element's visible text (sealed on the wire). */
  textQuote: string;
  /** Fallback: the element's box normalized to the document size. */
  bbox?: NormalizedBox;
  viewportWidth?: number;
};

export type GeneralAnchor = { kind: 'general' };

export type ArtifactAnchor = TextQuoteAnchor | ImageBboxAnchor | HtmlNodeAnchor | GeneralAnchor;
export type ArtifactAnchorKind = ArtifactAnchor['kind'];

/** Characters of context kept on either side of a quote. */
export const TEXT_QUOTE_CONTEXT_CHARS = 32;
/** Quotes longer than this are truncated (the Hub caps sealed quote fields at 8 KiB). */
export const TEXT_QUOTE_MAX_CHARS = 2000;
/** Minimum similarity (0..1) for a fuzzy re-anchor to count. */
export const FUZZY_MIN_SIMILARITY = 0.75;
/**
 * Upper bound on edit-distance work per fuzzy search (cells = quote length x text length),
 * so huge texts stay cheap. Above it (e.g. about 200 KB of text for a 20-character quote)
 * there is no fuzzy fallback: an edited quote in a very large text shows as Unanchored.
 */
export const FUZZY_MAX_CELLS = 4_000_000;
/** Shorter quotes are matched exactly (or reflowed) only: a fuzzy hit would be noise. */
export const FUZZY_MIN_QUOTE_CHARS = 8;
/** Share of the kept prefix/suffix that must still surround a fuzzy match (0..1). */
export const FUZZY_MIN_CONTEXT = 0.25;
/** Exact occurrences scored per re-anchor (a one-letter quote in a huge text). */
export const REANCHOR_MAX_OCCURRENCES = 10_000;
/** Smallest box side (normalized) a drag must cover to count as a box, not a click. */
export const BBOX_MIN_SIDE = 0.01;

// ---- Text quotes ------------------------------------------------------------------

/** 1-based line number of `offset` in `text`. */
export function lineAt(text: string, offset: number): number {
  let line = 1;
  const end = Math.max(0, Math.min(offset, text.length));
  for (let i = 0; i < end; i++) if (text.charCodeAt(i) === 10) line++;
  return line;
}

/**
 * Builds a text quote for `text.slice(start, end)`: trims surrounding whitespace, keeps
 * TEXT_QUOTE_CONTEXT_CHARS of prefix/suffix and the covered line range. Null when the
 * selection is only whitespace.
 */
export function buildTextQuoteAnchor(text: string, start: number, end: number, contextChars = TEXT_QUOTE_CONTEXT_CHARS): TextQuoteAnchor | null {
  let s = Math.max(0, Math.min(start, end, text.length));
  let e = Math.min(text.length, Math.max(start, end));
  while (s < e && /\s/.test(text[s])) s++;
  while (e > s && /\s/.test(text[e - 1])) e--;
  if (e <= s) return null;
  if (e - s > TEXT_QUOTE_MAX_CHARS) e = s + TEXT_QUOTE_MAX_CHARS;
  return {
    kind: 'text',
    exact: text.slice(s, e),
    prefix: text.slice(Math.max(0, s - contextChars), s),
    suffix: text.slice(e, e + contextChars),
    lineStart: lineAt(text, s),
    lineEnd: lineAt(text, e - 1),
  };
}

export type TextMatch = { start: number; end: number; exact: boolean; similarity: number };

function commonSuffixLength(a: string, b: string): number {
  let n = 0;
  while (n < a.length && n < b.length && a[a.length - 1 - n] === b[b.length - 1 - n]) n++;
  return n;
}

function commonPrefixLength(a: string, b: string): number {
  let n = 0;
  while (n < a.length && n < b.length && a[n] === b[n]) n++;
  return n;
}

/** How well the text around [start, end) matches the anchor's prefix/suffix (0..1). */
function contextScore(text: string, start: number, end: number, anchor: Pick<TextQuoteAnchor, 'prefix' | 'suffix'>): number {
  const total = anchor.prefix.length + anchor.suffix.length;
  if (total === 0) return 1;
  const before = text.slice(Math.max(0, start - anchor.prefix.length), start);
  const after = text.slice(end, end + anchor.suffix.length);
  return (commonSuffixLength(before, anchor.prefix) + commonPrefixLength(after, anchor.suffix)) / total;
}

/**
 * Approximate substring match (Sellers' algorithm): the window of `text` with the
 * smallest edit distance to `pattern`, ending anywhere. Returns null when the work
 * would exceed FUZZY_MAX_CELLS.
 */
function bestApproximateMatch(text: string, pattern: string): { start: number; end: number; distance: number } | null {
  const m = pattern.length;
  const n = text.length;
  if (m === 0 || n === 0 || m * n > FUZZY_MAX_CELLS) return null;
  // prev[i] = distance of pattern[0..i) ending at text position j; starts[i] tracks where it began.
  let prev = new Array<number>(m + 1);
  let prevStart = new Array<number>(m + 1);
  let cur = new Array<number>(m + 1);
  let curStart = new Array<number>(m + 1);
  for (let i = 0; i <= m; i++) { prev[i] = i; prevStart[i] = 0; }
  let best = { start: 0, end: 0, distance: m };
  for (let j = 1; j <= n; j++) {
    cur[0] = 0;
    curStart[0] = j;
    const tc = text.charCodeAt(j - 1);
    for (let i = 1; i <= m; i++) {
      const cost = pattern.charCodeAt(i - 1) === tc ? 0 : 1;
      let d = prev[i - 1] + cost; let st = prevStart[i - 1];
      if (prev[i] + 1 < d) { d = prev[i] + 1; st = prevStart[i]; }
      if (cur[i - 1] + 1 < d) { d = cur[i - 1] + 1; st = curStart[i - 1]; }
      cur[i] = d; curStart[i] = st;
    }
    if (cur[m] < best.distance) best = { start: cur[m] === m ? j : curStart[m], end: j, distance: cur[m] };
    [prev, cur] = [cur, prev];
    [prevStart, curStart] = [curStart, prevStart];
  }
  return best.distance < m ? best : null;
}

/**
 * Finds a text quote in `text` (possibly a newer version): every exact occurrence is
 * scored by its prefix/suffix context (then by distance from the old line); without an
 * exact hit a whitespace-insensitive match, then an approximate match of similarity at
 * least FUZZY_MIN_SIMILARITY, is accepted. Null means the anchor is gone (Unanchored).
 */
export function reanchorTextQuote(text: string, anchor: Pick<TextQuoteAnchor, 'exact' | 'prefix' | 'suffix' | 'lineStart'>): TextMatch | null {
  const exact = anchor.exact;
  if (!exact || !text) return null;
  let best: TextMatch | null = null;
  let bestScore = -1;
  // Linear in the text: the line number is carried forward between hits (counting only
  // the newlines since the previous hit), and at most REANCHOR_MAX_OCCURRENCES hits are
  // scored, so a one-character quote in a megabyte log stays cheap.
  let line = 1;
  let lineFrom = 0;
  let scored = 0;
  for (let at = text.indexOf(exact); at >= 0 && scored < REANCHOR_MAX_OCCURRENCES; at = text.indexOf(exact, at + 1), scored++) {
    let score = contextScore(text, at, at + exact.length, anchor);
    if (anchor.lineStart > 0) {
      for (let i = lineFrom; i < at; i++) if (text.charCodeAt(i) === 10) line++;
      lineFrom = at;
      score -= Math.min(Math.abs(line - anchor.lineStart), 1000) / 1_000_000;
    }
    if (score > bestScore) { bestScore = score; best = { start: at, end: at + exact.length, exact: true, similarity: 1 }; }
  }
  if (best) return best;

  // Whitespace-insensitive: the same words reflowed.
  const words = exact.trim().split(/\s+/).filter(Boolean).map((w) => w.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'));
  if (words.length > 0 && words.length <= 400) {
    const re = new RegExp(words.join('\\s+'), 'g');
    let hit: RegExpExecArray | null;
    let bestWs: TextMatch | null = null;
    let bestWsScore = -1;
    while ((hit = re.exec(text))) {
      const score = contextScore(text, hit.index, hit.index + hit[0].length, anchor);
      if (score > bestWsScore) { bestWsScore = score; bestWs = { start: hit.index, end: hit.index + hit[0].length, exact: false, similarity: 1 }; }
      if (hit[0].length === 0) re.lastIndex++;
    }
    if (bestWs) return bestWs;
  }

  // Approximate match: only for quotes long enough to be distinctive, and only where the
  // surrounding context still partly agrees, so a short quote never jumps to an
  // unrelated spot. (Disabled above FUZZY_MAX_CELLS: such anchors show as Unanchored.)
  if (exact.length < FUZZY_MIN_QUOTE_CHARS) return null;
  const approx = bestApproximateMatch(text, exact);
  if (!approx) return null;
  const similarity = 1 - approx.distance / exact.length;
  if (similarity < FUZZY_MIN_SIMILARITY) return null;
  if (anchor.prefix.length + anchor.suffix.length > 0 && contextScore(text, approx.start, approx.end, anchor) < FUZZY_MIN_CONTEXT) return null;
  return { start: approx.start, end: approx.end, exact: false, similarity };
}

// ---- Bounding boxes ---------------------------------------------------------------

function clamp01(v: number): number {
  return Number.isFinite(v) ? Math.min(1, Math.max(0, v)) : 0;
}

/** Rounds to 4 decimals (0.01% of the media), enough precision and stable JSON. */
function round4(v: number): number {
  return Math.round(v * 10_000) / 10_000;
}

/**
 * The normalized box spanned by two pointer positions (client coordinates) over a
 * media element whose on-screen rectangle is `rect`. Points outside are clamped to the
 * media. Null when the drag is smaller than BBOX_MIN_SIDE on either side.
 */
export function normalizeBbox(a: { x: number; y: number }, b: { x: number; y: number }, rect: { left: number; top: number; width: number; height: number }, minSide = BBOX_MIN_SIDE): NormalizedBox | null {
  if (!(rect.width > 0) || !(rect.height > 0)) return null;
  const x1 = clamp01((Math.min(a.x, b.x) - rect.left) / rect.width);
  const x2 = clamp01((Math.max(a.x, b.x) - rect.left) / rect.width);
  const y1 = clamp01((Math.min(a.y, b.y) - rect.top) / rect.height);
  const y2 = clamp01((Math.max(a.y, b.y) - rect.top) / rect.height);
  if (x2 - x1 < minSide || y2 - y1 < minSide) return null;
  const box = { x: round4(x1), y: round4(y1), w: round4(x2 - x1), h: round4(y2 - y1) };
  // Rounding can push x+w a hair past 1; the Hub rejects boxes outside 0..1.
  if (box.x + box.w > 1) box.w = round4(1 - box.x);
  if (box.y + box.h > 1) box.h = round4(1 - box.y);
  return box;
}

/** True when `box` is a valid normalized box (positive size, inside 0..1). */
export function isNormalizedBox(box: any): box is NormalizedBox {
  if (!box || typeof box !== 'object') return false;
  const { x, y, w, h } = box;
  return [x, y, w, h].every((v) => typeof v === 'number' && Number.isFinite(v) && v >= 0 && v <= 1)
    && w > 0 && h > 0 && x + w <= 1.0001 && y + h <= 1.0001;
}

/** CSS percentages for an absolutely positioned overlay box. */
export function bboxStyle(box: NormalizedBox): { left: string; top: string; width: string; height: string } {
  const pct = (v: number) => `${round4(v * 100)}%`;
  return { left: pct(box.x), top: pct(box.y), width: pct(box.w), height: pct(box.h) };
}

/** A video pin shows while playback is within this window of its timestamp. */
export const VIDEO_PIN_WINDOW_MS = 1500;

export function videoPinVisible(anchor: ImageBboxAnchor, currentMs: number): boolean {
  if (anchor.kind !== 'video_bbox' || anchor.timestampMs == null) return true;
  return Math.abs(currentMs - anchor.timestampMs) <= VIDEO_PIN_WINDOW_MS;
}

/** `m:ss` (or `h:mm:ss`) for a playback position. */
export function formatTimestamp(ms: number): string {
  const total = Math.max(0, Math.floor(ms / 1000));
  const h = Math.floor(total / 3600);
  const m = Math.floor((total % 3600) / 60);
  const s = String(total % 60).padStart(2, '0');
  return h > 0 ? `${h}:${String(m).padStart(2, '0')}:${s}` : `${m}:${s}`;
}

// ---- HTML nodes -------------------------------------------------------------------

/** Escapes an identifier for a CSS selector (CSS.escape is missing in some test DOMs). */
export function cssEscape(value: string): string {
  const native = (globalThis as any).CSS?.escape;
  if (typeof native === 'function') return native(value);
  const out = value.replace(/[^a-zA-Z0-9_\u00A0-\uFFFF-]/g, (c) => `\\${c}`);
  // An identifier cannot start with a digit (or "-digit"): escape it as a code point.
  if (/^\d/.test(out)) return `\\3${out[0]} ${out.slice(1)}`;
  if (/^-\d/.test(out)) return `-\\3${out[1]} ${out.slice(2)}`;
  return out;
}

/** data-* attributes stable enough to anchor on (framework noise excluded). */
const SEMANTIC_DATA_ATTRS = ['data-testid', 'data-test', 'data-id', 'data-section', 'data-anchor', 'data-name', 'data-key'];

function uniqueIn(doc: Document, selector: string, el: Element): boolean {
  try {
    const hits = doc.querySelectorAll(selector);
    return hits.length === 1 && hits[0] === el;
  } catch {
    return false;
  }
}

function semanticStep(el: Element): string | null {
  if (el.id) return `#${cssEscape(el.id)}`;
  for (const attr of SEMANTIC_DATA_ATTRS) {
    const v = el.getAttribute(attr);
    if (v) return `${el.tagName.toLowerCase()}[${attr}="${v.replace(/["\\]/g, '\\$&')}"]`;
  }
  for (const attr of Array.from(el.attributes)) {
    if (attr.name.startsWith('data-') && attr.value && attr.value.length <= 80) {
      return `${el.tagName.toLowerCase()}[${attr.name}="${attr.value.replace(/["\\]/g, '\\$&')}"]`;
    }
  }
  return null;
}

function nthStep(el: Element): string {
  const tag = el.tagName.toLowerCase();
  const parent = el.parentElement;
  if (!parent) return tag;
  const same = Array.from(parent.children).filter((c) => c.tagName === el.tagName);
  return same.length === 1 ? tag : `${tag}:nth-of-type(${same.indexOf(el) + 1})`;
}

/**
 * A unique CSS selector for `el` in its document: `#id` or a semantic `[data-*]` when
 * that alone is unique, else the shortest path of `tag:nth-of-type` steps up to the
 * nearest uniquely identified ancestor (or `body`).
 */
export function buildSemanticSelector(el: Element): string {
  const doc = el.ownerDocument;
  const own = semanticStep(el);
  if (own && uniqueIn(doc, own, el)) return own;
  const steps: string[] = [nthStep(el)];
  let node = el.parentElement;
  while (node && node.tagName.toLowerCase() !== 'html') {
    const sem = semanticStep(node);
    if (sem && uniqueIn(doc, sem, node)) {
      const candidate = `${sem} > ${steps.join(' > ')}`;
      if (uniqueIn(doc, candidate, el)) return candidate;
    }
    if (node.tagName.toLowerCase() === 'body') { steps.unshift('body'); break; }
    steps.unshift(nthStep(node));
    node = node.parentElement;
  }
  return steps.join(' > ');
}

/** Visible text of an element, whitespace-collapsed and capped. */
export function elementQuote(el: Element, max = 280): string {
  return String(el.textContent || '').replace(/\s+/g, ' ').trim().slice(0, max);
}

/** The element itself, or the nearest ancestor worth anchoring (skips html/body/head). */
export function pickableElement(el: Element | null): Element | null {
  if (!el) return null;
  const tag = el.tagName.toLowerCase();
  if (tag === 'html' || tag === 'body' || tag === 'head') return null;
  return el;
}

/**
 * The element of a same-origin frame document under a host client point. `frameRect` is
 * the on-screen box of the frame (or of the overlay that exactly covers it): the point
 * is translated into the frame's viewport and read synchronously with elementFromPoint,
 * so nothing runs or listens inside the frame (Safari ignores host listeners there).
 */
export function frameElementAt(doc: Document | null, frameRect: { left: number; top: number }, clientX: number, clientY: number): Element | null {
  if (!doc || typeof doc.elementFromPoint !== 'function') return null;
  return pickableElement(doc.elementFromPoint(clientX - frameRect.left, clientY - frameRect.top));
}

/** Builds the anchor for `el` in an html-bundle page. */
export function buildHtmlNodeAnchor(el: Element, pagePath: string): HtmlNodeAnchor {
  const doc = el.ownerDocument;
  const view = doc.defaultView;
  const rect = el.getBoundingClientRect();
  const scrollX = view?.scrollX || 0;
  const scrollY = view?.scrollY || 0;
  const docW = Math.max(doc.documentElement?.scrollWidth || 0, view?.innerWidth || 0, 1);
  const docH = Math.max(doc.documentElement?.scrollHeight || 0, view?.innerHeight || 0, 1);
  const bbox = normalizeBbox(
    { x: rect.left + scrollX, y: rect.top + scrollY },
    { x: rect.right + scrollX, y: rect.bottom + scrollY },
    { left: 0, top: 0, width: docW, height: docH },
    0.0001,
  );
  const anchor: HtmlNodeAnchor = { kind: 'html_node', pagePath, selector: buildSemanticSelector(el), textQuote: elementQuote(el) };
  if (bbox) anchor.bbox = bbox;
  const vw = Math.round(view?.innerWidth || 0);
  if (vw > 0) anchor.viewportWidth = vw;
  return anchor;
}

export type HtmlResolution = { element: Element | null; via: 'selector' | 'text' | 'bbox' | null };

/**
 * Finds an html anchor in `doc`: the selector when it still matches (and, when a quote
 * was kept, its text still overlaps), then an element whose text equals the quote, then
 * the fallback bbox's centre. `via: null` means Unanchored.
 */
export function resolveHtmlNodeAnchor(doc: Document, anchor: HtmlNodeAnchor): HtmlResolution {
  const quote = anchor.textQuote ? anchor.textQuote.replace(/\s+/g, ' ').trim() : '';
  if (anchor.selector) {
    try {
      const el = doc.querySelector(anchor.selector);
      if (el && (!quote || elementQuote(el, 100_000).includes(quote.slice(0, 60)))) return { element: el, via: 'selector' };
    } catch { /* invalid selector: fall through */ }
  }
  if (quote) {
    const all = Array.from(doc.body?.querySelectorAll('*') || []);
    // Deepest element whose text is the quote (descendants before ancestors).
    for (let i = all.length - 1; i >= 0; i--) {
      if (elementQuote(all[i], quote.length + 1) === quote) return { element: all[i], via: 'text' };
    }
  }
  if (anchor.bbox && typeof doc.elementFromPoint === 'function') {
    const view = doc.defaultView;
    const docW = Math.max(doc.documentElement?.scrollWidth || 0, view?.innerWidth || 0, 1);
    const docH = Math.max(doc.documentElement?.scrollHeight || 0, view?.innerHeight || 0, 1);
    const cx = (anchor.bbox.x + anchor.bbox.w / 2) * docW - (view?.scrollX || 0);
    const cy = (anchor.bbox.y + anchor.bbox.h / 2) * docH - (view?.scrollY || 0);
    const el = pickableElement(doc.elementFromPoint(cx, cy));
    if (el) return { element: el, via: 'bbox' };
  }
  return { element: null, via: null };
}

// ---- Wire form --------------------------------------------------------------------

type Seal = (plain: string) => Promise<string>;
type Open = (sealed: string) => Promise<string | null>;

/**
 * The Hub's anchor object for `anchor` (snake_case, plaintext structure), with every
 * quote field passed through `seal`. General anchors have no object (null).
 */
export async function anchorToWire(anchor: ArtifactAnchor, seal: Seal): Promise<Record<string, unknown> | null> {
  switch (anchor.kind) {
    case 'general':
      return null;
    case 'text': {
      const wire: Record<string, unknown> = { kind: 'text', text_quote: await seal(anchor.exact) };
      if (anchor.prefix) wire.prefix = await seal(anchor.prefix);
      if (anchor.suffix) wire.suffix = await seal(anchor.suffix);
      if (anchor.lineStart > 0) wire.line_start = anchor.lineStart;
      if (anchor.lineEnd > 0 && anchor.lineEnd >= anchor.lineStart) wire.line_end = anchor.lineEnd;
      return wire;
    }
    case 'image_bbox':
      return { kind: 'image_bbox', bbox: { ...anchor.bbox } };
    case 'video_bbox':
      return { kind: 'video_bbox', bbox: { ...anchor.bbox }, timestamp_ms: Math.max(0, Math.round(anchor.timestampMs || 0)) };
    case 'html_node': {
      const wire: Record<string, unknown> = { kind: 'html_node', page_path: anchor.pagePath, selector: anchor.selector };
      if (anchor.textQuote) wire.text_quote = await seal(anchor.textQuote);
      if (anchor.bbox) wire.bbox = { ...anchor.bbox };
      if (anchor.viewportWidth && anchor.viewportWidth > 0) wire.viewport_width = Math.round(anchor.viewportWidth);
      return wire;
    }
  }
}

function num(v: unknown): number {
  const n = Number(v);
  return Number.isFinite(n) ? n : 0;
}

/**
 * The anchor of a thread read from the Hub, quote fields opened with `open`. `locked`
 * is true when a sealed quote could not be opened on this device (the structure is
 * still usable: line range, boxes, selectors).
 */
export async function anchorFromWire(kind: string, wire: any, open: Open): Promise<{ anchor: ArtifactAnchor; locked: boolean }> {
  const obj = wire && typeof wire === 'object' ? wire : {};
  let locked = false;
  const opened = async (value: unknown) => {
    if (typeof value !== 'string' || !value) return '';
    const plain = await open(value);
    if (plain == null) { locked = true; return ''; }
    return plain;
  };
  switch (kind) {
    case 'text': {
      const anchor: TextQuoteAnchor = {
        kind: 'text',
        exact: await opened(obj.text_quote),
        prefix: await opened(obj.prefix),
        suffix: await opened(obj.suffix),
        lineStart: num(obj.line_start),
        lineEnd: num(obj.line_end) || num(obj.line_start),
      };
      return { anchor, locked };
    }
    case 'image_bbox':
    case 'video_bbox': {
      if (!isNormalizedBox(obj.bbox)) return { anchor: { kind: 'general' }, locked };
      const anchor: ImageBboxAnchor = { kind, bbox: { x: num(obj.bbox.x), y: num(obj.bbox.y), w: num(obj.bbox.w), h: num(obj.bbox.h) } };
      if (kind === 'video_bbox') anchor.timestampMs = num(obj.timestamp_ms);
      return { anchor, locked };
    }
    case 'html_node': {
      const anchor: HtmlNodeAnchor = {
        kind: 'html_node',
        pagePath: String(obj.page_path || ''),
        selector: String(obj.selector || ''),
        textQuote: await opened(obj.text_quote),
      };
      if (isNormalizedBox(obj.bbox)) anchor.bbox = { x: num(obj.bbox.x), y: num(obj.bbox.y), w: num(obj.bbox.w), h: num(obj.bbox.h) };
      if (num(obj.viewport_width) > 0) anchor.viewportWidth = num(obj.viewport_width);
      return { anchor, locked };
    }
    default:
      return { anchor: { kind: 'general' }, locked };
  }
}

/** A short, human label for where a thread points ("Line 12", "0:14 · box", "#pricing"). */
export function anchorLabel(anchor: ArtifactAnchor): string {
  switch (anchor.kind) {
    case 'general': return 'General comment';
    case 'text': return anchor.lineStart > 0 ? (anchor.lineEnd > anchor.lineStart ? `Lines ${anchor.lineStart}–${anchor.lineEnd}` : `Line ${anchor.lineStart}`) : 'Text selection';
    case 'image_bbox': return 'Image region';
    case 'video_bbox': return `Video region at ${formatTimestamp(anchor.timestampMs || 0)}`;
    case 'html_node': return `${anchor.pagePath || 'Page'} · ${anchor.selector || 'element'}`;
  }
}

// ---- @mentions --------------------------------------------------------------------

export type ArtifactMention = { kind: 'instance' | 'agent' | 'user'; id: string };

/** A target the composer can mention: `token` is what follows `@` in the text. */
export type MentionTarget = ArtifactMention & { token: string };

/** Mention ids the Hub accepts (plaintext routing tokens). */
const MENTION_TOKEN = /(^|[^A-Za-z0-9_@:-])@([A-Za-z0-9_:-][A-Za-z0-9_:@-]{0,127})/g;

/** Hub cap on mentions per comment (ARTIFACT_MENTIONS_PER_COMMENT_MAX). */
export const MENTIONS_PER_COMMENT_MAX = 20;

/**
 * Plaintext routing metadata for a comment body (REQ-ART-C4): each `@token` that names
 * a known target, de-duplicated in order. Unknown `@words` stay prose and are never
 * sent as mentions. Only ids leave the browser in plaintext; the body is sealed.
 */
export function extractMentions(body: string, targets: MentionTarget[]): ArtifactMention[] {
  const byToken = new Map<string, MentionTarget>();
  for (const t of targets) if (t.token && !byToken.has(t.token.toLowerCase())) byToken.set(t.token.toLowerCase(), t);
  const out: ArtifactMention[] = [];
  const seen = new Set<string>();
  for (const match of String(body || '').matchAll(MENTION_TOKEN)) {
    // Trailing punctuation that ids never end with ("@worker," / "@user:").
    const token = match[2].replace(/[:@-]+$/, '');
    const target = byToken.get(token.toLowerCase());
    if (!target) continue;
    const key = `${target.kind}:${target.id}`;
    if (seen.has(key)) continue;
    seen.add(key);
    out.push({ kind: target.kind, id: target.id });
    if (out.length >= MENTIONS_PER_COMMENT_MAX) break;
  }
  return out;
}

/** The `@query` being typed just before the caret, or null. */
export function activeMentionQuery(text: string, caret: number): string | null {
  const before = text.slice(0, Math.max(0, caret));
  const m = /(^|\s)@([^\s@]*)$/.exec(before);
  return m ? m[2] : null;
}

/** Replaces the `@query` before the caret with `@token `; returns the text and new caret. */
export function insertMention(text: string, caret: number, token: string): { text: string; caret: number } {
  const before = text.slice(0, Math.max(0, caret));
  const after = text.slice(Math.max(0, caret));
  const replaced = before.replace(/@([^\s@]*)$/, `@${token} `);
  return { text: replaced + after.replace(/^ /, ''), caret: replaced.length };
}

// ---- Clipboard --------------------------------------------------------------------

export async function copyTextToClipboard(text: string) {
  if (navigator.clipboard?.writeText) {
    try {
      await navigator.clipboard.writeText(text);
      return;
    } catch {
      // Fall through to the textarea fallback; Electron/Chromium can expose the
      // Clipboard API while rejecting writes for permission/focus reasons.
    }
  }

  const textarea = document.createElement('textarea');
  try {
    textarea.value = text;
    textarea.setAttribute('readonly', '');
    textarea.style.position = 'fixed';
    textarea.style.left = '-9999px';
    textarea.style.opacity = '0';
    document.body.appendChild(textarea);
    textarea.select();
    if (!document.execCommand('copy')) {
      throw new Error('Copy command was not accepted');
    }
  } finally {
    textarea.remove();
  }
}
