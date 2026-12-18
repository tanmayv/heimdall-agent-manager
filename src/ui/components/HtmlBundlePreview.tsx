import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { Select, Spinner } from '@ui';
import { HtmlBundleError, HtmlBundleRenderer, parseHtmlBundleNavHash, readHtmlBundle, type HtmlBundle } from '../utils/htmlBundle';
import { buildHtmlNodeAnchor, frameElementAt, pickableElement, resolveHtmlNodeAnchor, type HtmlNodeAnchor } from '../utils/artifactAnnotations';
import { PinMarker, type PinState } from './artifacts/ArtifactAnnotationOverlay';

// REQ-BUNDLE-3/4/5: renders a decrypted html-bundle artifact in an isolated iframe.
//
// Isolation: `sandbox="allow-same-origin"` WITHOUT allow-scripts, allow-forms,
// allow-popups or allow-top-navigation, plus the CSP meta every compiled page carries
// (no network, no scripts). Without script the frame cannot reach the app's DOM, storage
// or credentials; allow-same-origin only lets THIS component read the frame's location,
// scroll it and check its URL. Never add allow-scripts here: with allow-same-origin it
// would void the sandbox entirely.
//
// Page links: a link to another page navigates the frame natively to
// about:srcdoc#hb-page=… and the host polls the frame's location.hash to switch pages.
// WebKit (Safari) never runs host-registered listeners (click, hashchange, …) in a
// script-disabled frame, so polling is the only mechanism that works in every engine.
//
// Annotate mode (REQ-ART-U3): for the same reason no listener is ever added INSIDE the
// frame. A transparent host-side overlay over the iframe takes the pointer, and every
// read is a synchronous parent-side call on the same-origin document:
// `contentDocument.elementFromPoint(x, y)` to find the node under the pointer and
// `getBoundingClientRect()` to outline it. Wheel events on the overlay scroll the
// frame's window from the host. Pins are positioned the same way (polled, not observed).

export type HtmlPin = { threadId: string; n: number; anchor: HtmlNodeAnchor; state: PinState };

export type HtmlAnnotationProps = {
  /** Annotate mode: the overlay captures the pointer and picks HTML nodes. */
  annotate?: boolean;
  /** Draw the pins of the current page. */
  showPins?: boolean;
  pins?: HtmlPin[];
  activeThreadId?: string;
  onPickNode?: (anchor: HtmlNodeAnchor) => void;
  onPinClick?: (threadId: string) => void;
  /** Whether each pin of the CURRENT page still finds its element (false = Unanchored). */
  onResolve?: (resolution: Record<string, boolean>) => void;
  /** Ask the preview to show a page (bump `nonce` to repeat the same page). */
  navigateRequest?: { page: string; nonce: number } | null;
  onPageChange?: (page: string) => void;
};

type Box = { left: number; top: number; width: number; height: number };

function sameBox(a: Box | null, b: Box | null) {
  return a === b || Boolean(a && b && a.left === b.left && a.top === b.top && a.width === b.width && a.height === b.height);
}

const PIN_POLL_MS = 150;

type Status =
  | { kind: 'loading' }
  | { kind: 'error'; code: string; message: string }
  | { kind: 'ready'; bundle: HtmlBundle; renderer: HtmlBundleRenderer };

type Location = { page: string; fragment: string };

const NAV_POLL_MS = 100;

const ERROR_TITLES: Record<string, string> = {
  malformed: 'This HTML bundle is malformed',
  unsafe: 'This HTML bundle was rejected',
  too_large: 'This HTML bundle is too large to preview',
  missing_entry: 'The bundle entry page is missing',
};

export default function HtmlBundlePreview({
  blob,
  locked,
  lockReason = 'locked',
  annotate = false,
  showPins = false,
  pins = [],
  activeThreadId = '',
  onPickNode,
  onPinClick,
  onResolve,
  navigateRequest = null,
  onPageChange,
}: { blob: Blob | null; locked: boolean; lockReason?: '' | 'locked' | 'other_vault' } & HtmlAnnotationProps) {
  const [status, setStatus] = useState<Status>({ kind: 'loading' });
  const [location, setLocation] = useState<Location>({ page: '', fragment: '' });
  // Bumped to remount the iframe when it escaped about:srcdoc (see handleLoad).
  const [frameKey, setFrameKey] = useState(0);
  const [navigationBlocked, setNavigationBlocked] = useState(false);
  const iframeRef = useRef<HTMLIFrameElement | null>(null);
  const locationRef = useRef(location);
  locationRef.current = location;
  // The document loaded for the current location and the last hash the poll handled in
  // it. Null from a page switch until the new page loads, so a stale document (old page,
  // old version, escaped frame) is never read.
  const frameDocRef = useRef<{ doc: Document; hash: string } | null>(null);

  useEffect(() => {
    if (!blob || locked) {
      setStatus({ kind: 'loading' });
      return;
    }
    let cancelled = false;
    let renderer: HtmlBundleRenderer | null = null;
    frameDocRef.current = null;
    setStatus({ kind: 'loading' });
    setNavigationBlocked(false);
    blob.arrayBuffer()
      .then((buffer) => readHtmlBundle(new Uint8Array(buffer)))
      .then((bundle) => {
        if (cancelled) return;
        renderer = new HtmlBundleRenderer(bundle);
        setLocation({ page: bundle.entry, fragment: '' });
        setStatus({ kind: 'ready', bundle, renderer });
      })
      .catch((err) => {
        if (cancelled) return;
        const code = err instanceof HtmlBundleError ? err.code : 'malformed';
        setStatus({ kind: 'error', code, message: String(err?.message || err) });
      });
    // Close, version change and vault lock all replace or drop `blob`: every blob: URL
    // and the parsed archive are released here. Nothing is persisted.
    return () => {
      cancelled = true;
      frameDocRef.current = null;
      renderer?.dispose();
    };
  }, [blob, locked]);

  const compiled = useMemo(() => {
    if (status.kind !== 'ready' || !location.page) return null;
    try {
      return { ...status.renderer.compilePage(location.page), error: '' };
    } catch (err) {
      return { html: '', missing: [] as string[], inertScripts: 0, error: String((err as Error)?.message || err) };
    }
  }, [status, location.page]);

  const scrollToFragment = useCallback((fragment: string) => {
    const doc = iframeRef.current?.contentDocument;
    if (!doc) return;
    if (!fragment) {
      doc.defaultView?.scrollTo(0, 0);
      return;
    }
    const target = doc.getElementById(fragment) || doc.getElementsByName(fragment)[0];
    target?.scrollIntoView();
  }, []);

  const navigate = useCallback((next: Location) => {
    if (next.page === locationRef.current.page) {
      scrollToFragment(next.fragment);
    } else {
      frameDocRef.current = null;
    }
    setLocation(next);
  }, [scrollToFragment]);

  const handleLoad = useCallback(() => {
    frameDocRef.current = null;
    const doc = iframeRef.current?.contentDocument;
    // Backstop for sanitizer gaps: every compiled page is same-origin about:srcdoc, so an
    // unreachable document (cross-origin) or any other URL means the frame navigated
    // away. Remount it on the current page instead of leaving foreign content shown.
    if (!doc || !doc.URL.startsWith('about:srcdoc')) {
      setNavigationBlocked(true);
      setFrameKey((key) => key + 1);
      return;
    }
    if (status.kind !== 'ready') return;
    frameDocRef.current = { doc, hash: doc.location?.hash || '' };
    scrollToFragment(location.fragment);
  }, [status, location, scrollToFragment]);

  // Follow page links (see the header comment). The timer runs only while a bundle is
  // ready and unlocked; a version change, close or lock also clears frameDocRef in the
  // same commit that releases the old renderer, so the poll never acts on a stale one.
  useEffect(() => {
    if (status.kind !== 'ready' || locked) return;
    const { renderer } = status;
    const timer = window.setInterval(() => {
      const loaded = frameDocRef.current;
      if (!loaded) return;
      let hash = '';
      try {
        if (iframeRef.current?.contentDocument !== loaded.doc) return;
        hash = loaded.doc.location?.hash || '';
      } catch {
        return;
      }
      if (hash === loaded.hash) return;
      loaded.hash = hash;
      const target = parseHtmlBundleNavHash(hash);
      if (target && renderer.hasPage(target.page)) navigate(target);
    }, NAV_POLL_MS);
    return () => window.clearInterval(timer);
  }, [status, locked, navigate]);

  // ---- Annotations (host overlay; see the header comment) ----------------------------

  const [hoverBox, setHoverBox] = useState<Box | null>(null);
  const [pinBoxes, setPinBoxes] = useState<Record<string, Box>>({});
  const hoverElementRef = useRef<Element | null>(null);
  const overlayRef = useRef<HTMLDivElement | null>(null);
  const onResolveRef = useRef(onResolve);
  onResolveRef.current = onResolve;
  const lastResolutionRef = useRef('');

  useEffect(() => { onPageChange?.(location.page); }, [location.page, onPageChange]);

  useEffect(() => {
    if (!navigateRequest || status.kind !== 'ready') return;
    if (status.renderer.hasPage(navigateRequest.page)) navigate({ page: navigateRequest.page, fragment: '' });
    // Only a new request (nonce) navigates; status/navigate changes alone do not.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [navigateRequest?.nonce, navigateRequest?.page, status.kind]);

  // The outline belongs to one element of one document: drop it when annotate mode ends,
  // the page changes or the frame is remounted, until the pointer moves again.
  useEffect(() => {
    setHoverBox(null);
    hoverElementRef.current = null;
  }, [annotate, location.page, frameKey]);

  /** The loaded, current document, or null (never a stale page or escaped frame). */
  const currentDoc = useCallback((): Document | null => {
    const loaded = frameDocRef.current;
    try {
      if (!loaded || iframeRef.current?.contentDocument !== loaded.doc) return null;
    } catch {
      return null;
    }
    return loaded.doc;
  }, []);

  const pagePins = useMemo(() => {
    if (status.kind !== 'ready') return [] as HtmlPin[];
    return pins.filter((pin) => (pin.anchor.pagePath || status.bundle.entry) === location.page);
  }, [pins, status, location.page]);

  // Measure pins (and report which still resolve) on a timer while any are shown.
  const measurePins = useCallback(() => {
    const doc = currentDoc();
    if (!doc) return;
    const next: Record<string, Box> = {};
    const resolution: Record<string, boolean> = {};
    for (const pin of pagePins) {
      const { element } = resolveHtmlNodeAnchor(doc, pin.anchor);
      resolution[pin.threadId] = Boolean(element);
      if (!element) continue;
      const r = element.getBoundingClientRect();
      next[pin.threadId] = { left: r.left, top: r.top, width: r.width, height: r.height };
    }
    setPinBoxes((prev) => {
      const keys = Object.keys(next);
      if (keys.length === Object.keys(prev).length && keys.every((k) => sameBox(prev[k] || null, next[k]))) return prev;
      return next;
    });
    const key = JSON.stringify(resolution);
    if (key !== lastResolutionRef.current) {
      lastResolutionRef.current = key;
      onResolveRef.current?.(resolution);
    }
  }, [currentDoc, pagePins]);

  useEffect(() => {
    lastResolutionRef.current = '';
    if (status.kind !== 'ready' || locked || pagePins.length === 0) { setPinBoxes({}); return; }
    measurePins();
    const timer = window.setInterval(measurePins, PIN_POLL_MS);
    return () => window.clearInterval(timer);
  }, [status, locked, pagePins, measurePins, frameKey]);

  // Bring the picked thread's element into view inside the frame.
  useEffect(() => {
    if (!activeThreadId) return;
    const pin = pagePins.find((p) => p.threadId === activeThreadId);
    const doc = currentDoc();
    if (!pin || !doc) return;
    resolveHtmlNodeAnchor(doc, pin.anchor).element?.scrollIntoView?.({ block: 'center' });
    measurePins();
  }, [activeThreadId, pagePins, currentDoc, measurePins]);

  /** The element under a client point, read synchronously from the frame document. */
  const elementAt = useCallback((clientX: number, clientY: number): Element | null => {
    const overlay = overlayRef.current;
    if (!overlay) return null;
    return frameElementAt(currentDoc(), overlay.getBoundingClientRect(), clientX, clientY);
  }, [currentDoc]);

  function outline(el: Element | null) {
    hoverElementRef.current = el;
    if (!el) { setHoverBox(null); return; }
    const r = el.getBoundingClientRect();
    const box = { left: r.left, top: r.top, width: r.width, height: r.height };
    setHoverBox((prev) => (sameBox(prev, box) ? prev : box));
  }

  function pick(el: Element | null) {
    if (!el || !onPickNode) return;
    onPickNode(buildHtmlNodeAnchor(el, location.page));
  }

  function handleOverlayWheel(event: React.WheelEvent<HTMLDivElement>) {
    // The overlay sits over the frame, so scroll the frame's window from the host.
    currentDoc()?.defaultView?.scrollBy?.(event.deltaX, event.deltaY);
    outline(elementAt(event.clientX, event.clientY));
  }

  function handleOverlayKeyDown(event: React.KeyboardEvent<HTMLDivElement>) {
    const doc = currentDoc();
    if (!doc) return;
    // Keyboard picking: arrows walk the element tree from the outlined node, Enter picks.
    const current = hoverElementRef.current;
    let next: Element | null = null;
    if (event.key === 'ArrowDown') next = current ? (current.nextElementSibling || current.firstElementChild) : doc.body?.firstElementChild || null;
    else if (event.key === 'ArrowUp') next = current ? (current.previousElementSibling || pickableElement(current.parentElement)) : null;
    else if (event.key === 'ArrowRight') next = current?.firstElementChild || null;
    else if (event.key === 'ArrowLeft') next = current ? pickableElement(current.parentElement) : null;
    else if (event.key === 'Enter' || event.key === ' ') {
      event.preventDefault();
      pick(current);
      return;
    } else return;
    event.preventDefault();
    if (next) {
      next.scrollIntoView?.({ block: 'nearest' });
      outline(next);
    }
  }

  const hoverLabel = hoverElementRef.current ? hoverElementRef.current.tagName.toLowerCase() : '';

  if (locked) {
    return (
      <div data-debug-id="artifact-viewer-html-bundle-locked" className="rounded-xl border border-subtle bg-surface-raised px-4 py-6 text-center text-sm text-muted">
        {lockReason === 'other_vault'
          ? 'This HTML bundle was encrypted by a previous vault and cannot be opened with the current one.'
          : 'This HTML bundle is encrypted. Unlock the vault to preview it.'}
      </div>
    );
  }
  if (status.kind === 'loading') {
    return (
      <div data-debug-id="artifact-viewer-html-bundle-loading" className="grid min-h-[calc(var(--app-viewport-height)*0.4)] place-items-center rounded-2xl border border-subtle bg-surface-raised">
        <Spinner size="lg" label="Preparing HTML preview…" className="text-accent" />
      </div>
    );
  }
  if (status.kind === 'error') {
    return (
      <div data-debug-id="artifact-viewer-html-bundle-error" data-error-code={status.code} className="rounded-xl border border-warning/30 bg-warning-soft px-4 py-3 text-sm text-warning">
        <div className="font-medium">{ERROR_TITLES[status.code] || ERROR_TITLES.malformed}</div>
        <div className="mt-1 break-words">{status.message}</div>
      </div>
    );
  }

  return (
    <div data-debug-id="artifact-viewer-html-bundle" className="flex flex-col gap-2">
      {status.bundle.pages.length > 1 && (
        <div className="px-3 pt-3">
          <Select
            data-debug-id="artifact-viewer-html-bundle-page-select"
            aria-label="Bundle page"
            value={location.page}
            onChange={(next) => navigate({ page: String(next), fragment: '' })}
          >
            {status.bundle.pages.map((page) => (
              <option key={page} value={page}>{page === status.bundle.entry ? `${page} (entry)` : page}</option>
            ))}
          </Select>
        </div>
      )}
      {compiled?.error ? (
        <div data-debug-id="artifact-viewer-html-bundle-page-error" className="rounded-xl border border-warning/30 bg-warning-soft px-4 py-3 text-sm text-warning">{compiled.error}</div>
      ) : null}
      {navigationBlocked ? (
        <div data-debug-id="artifact-viewer-html-bundle-navigation-blocked" className="rounded-xl border border-warning/30 bg-warning-soft px-4 py-2 text-xs text-warning">
          The page tried to navigate outside the bundle; the preview was reset.
        </div>
      ) : null}
      {compiled && compiled.missing.length > 0 ? (
        <div data-debug-id="artifact-viewer-html-bundle-resource-warning" className="rounded-xl border border-warning/30 bg-warning-soft px-4 py-2 text-xs text-warning">
          {compiled.missing.length} resource{compiled.missing.length === 1 ? '' : 's'} could not be loaded (missing, remote or unsupported): {compiled.missing.slice(0, 5).join(', ')}{compiled.missing.length > 5 ? ', …' : ''}
        </div>
      ) : null}
      {compiled && compiled.inertScripts > 0 ? (
        <div data-debug-id="artifact-viewer-html-bundle-scripts-inert" className="rounded-xl border border-subtle bg-surface-raised px-4 py-2 text-xs text-muted">
          JavaScript does not run in the preview ({compiled.inertScripts} script{compiled.inertScripts === 1 ? '' : 's'} on this page). Scripts stay in the downloaded ZIP but are never executed here.
        </div>
      ) : null}
      <div data-debug-id="artifact-viewer-html-bundle-stage" className="relative">
        <iframe
          // One frame element per page: every switch loads a fresh document, even when two
          // pages compile to identical text, and the old document (with any route left in
          // its hash) goes away with its element.
          key={`${frameKey}:${location.page}`}
          ref={iframeRef}
          data-debug-id="artifact-viewer-html-bundle-frame"
          title={location.page}
          sandbox="allow-same-origin"
          referrerPolicy="no-referrer"
          allow=""
          srcDoc={compiled?.html || ''}
          onLoad={handleLoad}
          className="block h-[calc(var(--app-viewport-height)*0.65)] w-full border-0 bg-white"
        />
        {/* Pins of this page, positioned from parent-side rect reads (never in-frame listeners). */}
        {showPins && pagePins.length > 0 ? (
          // Above the annotate overlay (z-[2] over z-[1]): pins stay clickable to open their
          // thread in annotate mode; everything else in this layer lets the pointer through.
          <div data-debug-id="artifact-viewer-html-bundle-pins" className="pointer-events-none absolute inset-0 z-[2] overflow-hidden">
            {pagePins.map((pin) => {
              const box = pinBoxes[pin.threadId];
              if (!box) return null;
              const active = pin.threadId === activeThreadId;
              return (
                <React.Fragment key={pin.threadId}>
                  <div
                    aria-hidden="true"
                    data-debug-id={`artifact-viewer-html-bundle-pin-box-${pin.n}`}
                    className={`absolute rounded-[var(--radius-sm)] border-2 ${pin.state === 'resolved' ? 'border-strong' : 'border-accent'} ${pin.state === 'draft' ? 'border-dashed' : ''} ${active ? 'bg-accent-soft' : ''}`}
                    style={{ left: box.left, top: box.top, width: box.width, height: box.height }}
                  />
                  <PinMarker
                    n={pin.n}
                    state={pin.state}
                    active={active}
                    debugId={`artifact-viewer-html-bundle-pin-${pin.state === 'draft' ? `draft-${pin.threadId}` : pin.n}`}
                    onClick={() => onPinClick?.(pin.threadId)}
                    style={{ left: Math.max(12, box.left), top: Math.max(12, box.top) }}
                  />
                </React.Fragment>
              );
            })}
          </div>
        ) : null}
        {annotate ? (
          <div
            ref={overlayRef}
            data-debug-id="artifact-viewer-html-bundle-annotate-overlay"
            role="application"
            tabIndex={0}
            aria-label="Pick an element to comment on. Point at it and click, or use the arrow keys to move between elements and Enter to pick."
            aria-describedby="artifact-viewer-html-bundle-annotate-hint"
            className="absolute inset-0 z-[1] cursor-crosshair focus-visible:outline-none focus-visible:shadow-focus"
            onPointerMove={(event) => outline(elementAt(event.clientX, event.clientY))}
            onPointerLeave={() => outline(null)}
            onClick={(event) => pick(elementAt(event.clientX, event.clientY))}
            onWheel={handleOverlayWheel}
            onKeyDown={handleOverlayKeyDown}
          >
            {hoverBox ? (
              <div
                data-debug-id="artifact-viewer-html-bundle-hover-box"
                aria-hidden="true"
                className="pointer-events-none absolute rounded-[var(--radius-sm)] border-2 border-accent bg-accent-soft"
                style={{ left: hoverBox.left, top: hoverBox.top, width: hoverBox.width, height: hoverBox.height }}
              >
                <span className="absolute -top-6 left-0 rounded-[var(--radius-sm)] bg-accent px-1.5 text-caption text-accent-fg">{hoverLabel}</span>
              </div>
            ) : null}
            <span id="artifact-viewer-html-bundle-annotate-hint" className="sr-only">Annotate mode is on. The page does not scroll by touch while picking; use the wheel or turn commenting off.</span>
          </div>
        ) : null}
      </div>
    </div>
  );
}
