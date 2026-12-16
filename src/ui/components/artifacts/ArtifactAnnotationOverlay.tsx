/**
 * Anchored annotation overlays for the artifact viewer (REQ-ART-U3):
 *   - PinMarker: the numbered pin shared by every preview kind.
 *   - BboxAnnotator: drag-to-box over an image or video, normalized 0..1 boxes with
 *     numbered pins (a video box also records the playback position).
 *   - TextAnnotationLayer: text selection -> "Comment" popover, plus highlights of
 *     anchored spans (re-anchored on the rendered text of the version on screen).
 *
 * Overlays never touch the content's own DOM: highlights are absolutely positioned
 * boxes computed from Range client rects, so React keeps owning the rendered text.
 */
import React, { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { Button } from '@ui';
import {
  bboxStyle,
  buildTextQuoteAnchor,
  formatTimestamp,
  lineAt,
  normalizeBbox,
  reanchorTextQuote,
  videoPinVisible,
  type ImageBboxAnchor,
  type NormalizedBox,
  type TextQuoteAnchor,
} from '../../utils/artifactAnnotations';

export type PinState = 'open' | 'resolved' | 'draft';

export type MediaPin = { threadId: string; n: number; anchor: ImageBboxAnchor; state: PinState };
export type TextPin = { threadId: string; n: number; anchor: TextQuoteAnchor; state: PinState };

const PIN_FILL: Record<PinState, string> = {
  // Gold marks the anchors you are working with; resolved ones step back to neutral.
  open: 'bg-accent text-accent-fg border-accent',
  draft: 'bg-surface-raised text-accent border-accent border-dashed',
  resolved: 'bg-strong text-primary border-strong',
};

function pinWord(state: PinState) {
  return state === 'draft' ? 'draft comment' : state === 'resolved' ? 'resolved comment' : 'comment';
}

/** A numbered pin: 24px visual inside a 44px hit target. */
export function PinMarker({ n, state, active = false, onClick, debugId, style, className = '' }: {
  n: number;
  state: PinState;
  active?: boolean;
  onClick?: () => void;
  debugId: string;
  style?: React.CSSProperties;
  className?: string;
}) {
  const label = state === 'draft' ? 'Draft' : String(n);
  return (
    <button
      type="button"
      data-debug-id={debugId}
      data-pin-state={state}
      aria-label={`Open ${pinWord(state)} ${state === 'draft' ? '' : n}`.trim()}
      aria-pressed={active}
      onClick={(event) => { event.stopPropagation(); onClick?.(); }}
      onPointerDown={(event) => event.stopPropagation()}
      className={`pointer-events-auto absolute z-[2] flex h-11 w-11 -translate-x-1/2 -translate-y-1/2 items-center justify-center rounded-[var(--radius-pill)] focus-visible:outline-none focus-visible:shadow-focus ${className}`}
      style={style}
    >
      {/* Selected = a larger, solid pin (the focus ring stays reserved for keyboard focus). */}
      <span className={`flex items-center justify-center rounded-[var(--radius-pill)] border px-1.5 text-label font-semibold ${PIN_FILL[active && state === 'resolved' ? 'open' : state]} ${active ? 'h-8 min-w-8 border-2' : 'h-6 min-w-6'}`}>
        {label}
      </span>
    </button>
  );
}

// ---- Image / video boxes -----------------------------------------------------------

type DragState = { start: { x: number; y: number }; current: { x: number; y: number } } | null;

/**
 * Wraps a media element. While `annotate` is on, a transparent layer over the media
 * captures drags and reports a normalized box; pins and their boxes are drawn on top
 * in either mode (when `showPins`). The wrapper takes the media's own size, so the
 * boxes stay aligned through zoom transforms applied to the wrapper.
 */
export function BboxAnnotator({ kind, annotate, showPins, pins, activeThreadId, onCreate, onPinClick, currentMs = 0, children, debugPrefix, className = 'relative inline-block max-h-full max-w-full leading-none', layerStyle, rootStyle }: {
  kind: 'image' | 'video';
  annotate: boolean;
  showPins: boolean;
  pins: MediaPin[];
  activeThreadId: string;
  onCreate: (box: NormalizedBox) => void;
  onPinClick: (threadId: string) => void;
  currentMs?: number;
  children: React.ReactNode;
  debugPrefix: string;
  /** Root classes (default: shrink-wraps the media). */
  className?: string;
  /** Where the media sits inside the root, when the root does not shrink-wrap it. */
  layerStyle?: React.CSSProperties;
  /** Root style (the image viewer's zoom transform, so pins move with the picture). */
  rootStyle?: React.CSSProperties;
}) {
  const layerRef = useRef<HTMLDivElement | null>(null);
  const [drag, setDrag] = useState<DragState>(null);

  function point(event: React.PointerEvent) {
    return { x: event.clientX, y: event.clientY };
  }

  function rect() {
    const r = layerRef.current?.getBoundingClientRect();
    return r ? { left: r.left, top: r.top, width: r.width, height: r.height } : { left: 0, top: 0, width: 0, height: 0 };
  }

  function handlePointerDown(event: React.PointerEvent<HTMLDivElement>) {
    if (!annotate || event.button > 0) return;
    event.preventDefault();
    event.stopPropagation();
    (event.currentTarget as HTMLDivElement).setPointerCapture?.(event.pointerId);
    setDrag({ start: point(event), current: point(event) });
  }

  function handlePointerMove(event: React.PointerEvent<HTMLDivElement>) {
    if (!drag) return;
    event.stopPropagation();
    setDrag({ start: drag.start, current: point(event) });
  }

  function handlePointerUp(event: React.PointerEvent<HTMLDivElement>) {
    if (!drag) return;
    event.stopPropagation();
    const box = normalizeBbox(drag.start, point(event), rect());
    setDrag(null);
    if (box) onCreate(box);
  }

  const preview = drag ? normalizeBbox(drag.start, drag.current, rect(), 0) : null;
  const visiblePins = showPins ? pins.filter((pin) => kind === 'image' || videoPinVisible(pin.anchor, currentMs)) : [];

  return (
    <div data-debug-id={`${debugPrefix}-annotator`} className={className} style={rootStyle}>
      {children}
      <div
        ref={layerRef}
        data-debug-id={`${debugPrefix}-annotate-layer`}
        data-annotating={annotate ? 'true' : 'false'}
        role={annotate ? 'application' : undefined}
        aria-label={annotate ? `Drag on the ${kind} to draw a box and comment on it` : undefined}
        className={`absolute ${layerStyle ? '' : 'inset-0'} ${annotate ? 'cursor-crosshair touch-none' : 'pointer-events-none'}`}
        style={layerStyle}
        onPointerDown={handlePointerDown}
        onPointerMove={handlePointerMove}
        onPointerUp={handlePointerUp}
        onPointerCancel={() => setDrag(null)}
      >
        {preview ? (
          <div data-debug-id={`${debugPrefix}-draft-box`} className="pointer-events-none absolute border-2 border-dashed border-accent bg-accent-soft" style={bboxStyle(preview)} />
        ) : null}
        {visiblePins.map((pin) => {
          const active = pin.threadId === activeThreadId;
          const style = bboxStyle(pin.anchor.bbox);
          return (
            <React.Fragment key={pin.threadId}>
              <div
                data-debug-id={`${debugPrefix}-pin-box-${pin.n}`}
                aria-hidden="true"
                className={`pointer-events-none absolute rounded-[var(--radius-sm)] border-2 ${pin.state === 'resolved' ? 'border-strong' : 'border-accent'} ${pin.state === 'draft' ? 'border-dashed' : ''} ${active ? 'bg-accent-soft' : ''}`}
                style={style}
              />
              <PinMarker
                n={pin.n}
                state={pin.state}
                active={active}
                debugId={`${debugPrefix}-pin-${pin.state === 'draft' ? `draft-${pin.threadId}` : pin.n}`}
                onClick={() => onPinClick(pin.threadId)}
                style={{ left: style.left, top: style.top }}
              />
            </React.Fragment>
          );
        })}
      </div>
    </div>
  );
}

/** Video pins carry their time: "0:12" next to the number in the drawer. */
export function videoPinTime(anchor: ImageBboxAnchor) {
  return anchor.kind === 'video_bbox' ? formatTimestamp(anchor.timestampMs || 0) : '';
}

// ---- Text ---------------------------------------------------------------------------

/** Text of `root` and a mapper from a global offset to (node, offset). */
function textIndex(root: HTMLElement) {
  const doc = root.ownerDocument;
  const walker = doc.createTreeWalker(root, 4 /* NodeFilter.SHOW_TEXT */);
  const nodes: Array<{ node: Text; start: number }> = [];
  let text = '';
  for (let n = walker.nextNode(); n; n = walker.nextNode()) {
    nodes.push({ node: n as Text, start: text.length });
    text += (n as Text).data;
  }
  const locate = (offset: number): { node: Text; offset: number } | null => {
    for (let i = nodes.length - 1; i >= 0; i--) {
      if (nodes[i].start <= offset) return { node: nodes[i].node, offset: Math.min(offset - nodes[i].start, nodes[i].node.data.length) };
    }
    return null;
  };
  // A boundary point (text node or element boundary) as a global offset: the length of
  // the text between the root's start and that point, which is exactly how `text` is built.
  const offsetOf = (node: Node, offset: number): number | null => {
    if (!root.contains(node)) return null;
    const range = doc.createRange();
    range.setStart(root, 0);
    range.setEnd(node, offset);
    return range.toString().length;
  };
  return { text, locate, offsetOf };
}

export type TextResolution = Record<string, boolean>;

type Highlight = {
  threadId: string;
  n: number;
  state: PinState;
  rects: Array<{ left: number; top: number; width: number; height: number }>;
  /** The pin's centre, in the right-hand margin beside the span's first line. */
  pin: { left: number; top: number } | null;
};

/** Width kept free on the right of the text for margin pins. */
const PIN_GUTTER_PX = 32;
const PIN_STEP_PX = 28;

/** Margin pins beside each span's first line; pins on the same line step leftwards. */
function placeMarginPins(highlights: Highlight[], width: number) {
  const placed: Array<{ left: number; top: number }> = [];
  for (const h of highlights) {
    const first = h.rects[0];
    if (!first) continue;
    const top = first.top + first.height / 2;
    // The 44px hit target (half = 22px) stays inside the layer.
    let left = width - 22;
    while (placed.some((p) => Math.abs(p.top - top) < 20 && Math.abs(p.left - left) < 4)) left -= PIN_STEP_PX;
    h.pin = { left, top };
    placed.push(h.pin);
  }
}

/**
 * Wraps rendered text (Markdown / code). With `annotate`, a selection shows a small
 * "Comment" popover that reports a TextQuoteAnchor (lines from `sourceText` when the
 * quote is found there, else from the rendered text). Every text pin is re-anchored on
 * the rendered text and reported through `onResolve` (false = Unanchored); with
 * `showHighlights` the anchored spans are tinted and numbered.
 */
export function TextAnnotationLayer({ annotate, showHighlights, pins, activeThreadId, sourceText, contentKey, onQuote, onPinClick, onResolve, children, debugPrefix }: {
  annotate: boolean;
  showHighlights: boolean;
  pins: TextPin[];
  activeThreadId: string;
  /** The raw text behind the rendering (Markdown source), for line numbers. */
  sourceText?: string;
  /** Changes when the rendered content changes (version, kind), to re-measure. */
  contentKey: string;
  onQuote: (anchor: TextQuoteAnchor) => void;
  onPinClick: (threadId: string) => void;
  onResolve: (resolution: TextResolution) => void;
  children: React.ReactNode;
  debugPrefix: string;
}) {
  const wrapRef = useRef<HTMLDivElement | null>(null);
  const contentRef = useRef<HTMLDivElement | null>(null);
  const [selection, setSelection] = useState<{ anchor: TextQuoteAnchor; top: number; left: number } | null>(null);
  const [highlights, setHighlights] = useState<Highlight[]>([]);
  const [measureTick, setMeasureTick] = useState(0);
  const onResolveRef = useRef(onResolve);
  onResolveRef.current = onResolve;
  const matchCacheRef = useRef<{ text: string; pinKey: string; matches: Map<string, ReturnType<typeof reanchorTextQuote>> }>({ text: '', pinKey: '', matches: new Map() });

  useEffect(() => { if (!annotate) setSelection(null); }, [annotate]);
  useEffect(() => { setSelection(null); }, [contentKey]);

  // Re-measure when the box changes size (wrapping moves every rect).
  useEffect(() => {
    const el = wrapRef.current;
    if (!el || typeof ResizeObserver === 'undefined') return;
    const observer = new ResizeObserver(() => setMeasureTick((t) => t + 1));
    observer.observe(el);
    return () => observer.disconnect();
  }, []);

  const pinKey = useMemo(() => pins.map((p) => `${p.threadId}:${p.n}:${p.state}:${p.anchor.exact.length}:${p.anchor.lineStart}`).join('|'), [pins]);

  useLayoutEffect(() => {
    const wrap = wrapRef.current;
    const content = contentRef.current;
    if (!wrap || !content) return;
    const index = textIndex(content);
    const resolution: TextResolution = {};
    const next: Highlight[] = [];
    const origin = wrap.getBoundingClientRect();
    // Matching (possibly fuzzy) is redone only when the text or the pins change; resizes
    // and re-renders only re-measure rects.
    const cache = matchCacheRef.current;
    if (cache.text !== index.text || cache.pinKey !== pinKey) {
      matchCacheRef.current = { text: index.text, pinKey, matches: new Map() };
    }
    const matches = matchCacheRef.current.matches;
    for (const pin of pins) {
      // A quote this device could not open has nothing to match: unknown, not Unanchored.
      if (!pin.anchor.exact) continue;
      if (!matches.has(pin.threadId)) matches.set(pin.threadId, reanchorTextQuote(index.text, pin.anchor));
      const match = matches.get(pin.threadId) ?? null;
      resolution[pin.threadId] = Boolean(match);
      if (!match || !showHighlights) continue;
      const a = index.locate(match.start);
      const b = index.locate(match.end);
      if (!a || !b) continue;
      const range = content.ownerDocument.createRange();
      range.setStart(a.node, a.offset);
      range.setEnd(b.node, b.offset);
      const rects = typeof range.getClientRects === 'function'
        ? Array.from(range.getClientRects()).filter((r) => r.width > 0 && r.height > 0)
          .map((r) => ({ left: r.left - origin.left, top: r.top - origin.top, width: r.width, height: r.height }))
        : [];
      next.push({ threadId: pin.threadId, n: pin.n, state: pin.state, rects, pin: null });
    }
    placeMarginPins(next, origin.width);
    // Measured on every content render; only a real change re-renders (no loops).
    setHighlights((prev) => (JSON.stringify(prev) === JSON.stringify(next) ? prev : next));
    onResolveRef.current(resolution);
    // `children` re-render (content loaded) also re-measures through contentKey/measureTick.
  }, [pinKey, showHighlights, contentKey, measureTick, children]);

  const readSelection = useCallback(() => {
    if (!annotate) return;
    const content = contentRef.current;
    const wrap = wrapRef.current;
    const doc = content?.ownerDocument;
    const sel = doc?.getSelection?.();
    if (!content || !wrap || !sel || sel.rangeCount === 0 || sel.isCollapsed) { setSelection(null); return; }
    const range = sel.getRangeAt(0);
    if (!content.contains(range.commonAncestorContainer)) { setSelection(null); return; }
    const index = textIndex(content);
    const start = index.offsetOf(range.startContainer, range.startOffset);
    const end = index.offsetOf(range.endContainer, range.endOffset);
    if (start == null || end == null) { setSelection(null); return; }
    const anchor = buildTextQuoteAnchor(index.text, start, end);
    if (!anchor) { setSelection(null); return; }
    if (sourceText) {
      // Lines refer to the source the agent edits, not the rendering.
      const at = sourceText.indexOf(anchor.exact);
      if (at >= 0) { anchor.lineStart = lineAt(sourceText, at); anchor.lineEnd = lineAt(sourceText, at + anchor.exact.length - 1); }
      else { anchor.lineStart = 0; anchor.lineEnd = 0; }
    }
    const box = typeof range.getBoundingClientRect === 'function' ? range.getBoundingClientRect() : null;
    const origin = wrap.getBoundingClientRect();
    const top = box ? Math.max(0, box.bottom - origin.top + 4) : 0;
    const left = box ? Math.max(0, Math.min(box.left - origin.left, Math.max(0, origin.width - 160))) : 0;
    setSelection({ anchor, top, left });
  }, [annotate, sourceText]);

  // Scroll the active thread's highlight into view when it is picked in the drawer.
  useEffect(() => {
    if (!activeThreadId) return;
    const el = wrapRef.current?.querySelector(`[data-thread-highlight="${activeThreadId}"]`) as HTMLElement | null;
    el?.scrollIntoView?.({ block: 'center', behavior: 'smooth' });
  }, [activeThreadId]);

  return (
    <div
      ref={wrapRef}
      data-debug-id={`${debugPrefix}-text-layer`}
      data-annotating={annotate ? 'true' : 'false'}
      className={`relative ${annotate ? 'cursor-text' : ''}`}
      // Scrolling inside the content (a wide code block) moves the spans: re-measure.
      onScrollCapture={() => setMeasureTick((t) => t + 1)}
      onMouseUp={readSelection}
      onKeyUp={(event) => { if (event.shiftKey || event.key === 'Shift') readSelection(); }}
      onTouchEnd={() => window.setTimeout(readSelection, 0)}
    >
      {/* Highlights sit BEHIND the text (z-0 vs z-[1]); the content has no background. */}
      {/* The right gutter (pr-8, PIN_GUTTER_PX) keeps margin pins off the text. */}
      <div ref={contentRef} className="relative z-[1] pr-8">{children}</div>
      {showHighlights ? highlights.map((h) => (
        <React.Fragment key={h.threadId}>
          {h.rects.map((r, i) => (
            <div
              key={i}
              aria-hidden="true"
              data-thread-highlight={i === 0 ? h.threadId : undefined}
              data-debug-id={i === 0 ? `${debugPrefix}-highlight-${h.n}` : undefined}
              className={`pointer-events-none absolute z-0 rounded-[var(--radius-sm)] ${h.state === 'resolved' ? 'bg-neutral-soft' : 'bg-accent-soft'} ${h.threadId === activeThreadId ? 'border-b-2 border-accent' : ''}`}
              style={{ left: r.left, top: r.top, width: r.width, height: r.height }}
            />
          ))}
          {h.pin ? (
            <PinMarker
              n={h.n}
              state={h.state}
              active={h.threadId === activeThreadId}
              debugId={`${debugPrefix}-text-pin-${h.state === 'draft' ? `draft-${h.threadId}` : h.n}`}
              onClick={() => onPinClick(h.threadId)}
              style={{ left: h.pin.left, top: h.pin.top }}
            />
          ) : null}
        </React.Fragment>
      )) : null}
      {annotate && selection ? (
        <div
          data-debug-id={`${debugPrefix}-selection-popover`}
          role="dialog"
          aria-label="Comment on the selected text"
          className="absolute z-dropdown rounded-[var(--radius-lg)] border border-strong bg-surface-raised p-1 shadow-overlay"
          style={{ top: selection.top, left: selection.left }}
          onMouseUp={(event) => event.stopPropagation()}
        >
          {/* The only way to start a text comment on touch: a full 44px target. */}
          <Button
            data-debug-id={`${debugPrefix}-selection-comment-btn`}
            size="md"
            className="min-h-11"
            variant="primary"
            onClick={() => { onQuote(selection.anchor); setSelection(null); }}
          >
            Comment
          </Button>
        </div>
      ) : null}
    </div>
  );
}
