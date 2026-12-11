import React, { useEffect, useId, useMemo, useRef, useState, type FormEvent } from 'react';
import { Badge, Button, Icon, IconButton, Link, Panel, Spinner, Tab, Tabs, TabsList, TabsPanel, Text } from '@ui';
import { useAuxTabActions, type AuxTabAction } from '../auxiliary/auxTabActions';
import { SharedTabSecureForms } from '../chat/SecureForm';
import { useStreamControl } from '../streams/useStreamControl.ts';
import {
  BrowserApiError,
  closeBrowserSession,
  getBridgeBrowserConfig,
  listBrowserBridges,
  listBrowserSessions,
  type BrowserBacking,
  type BrowserBridge,
  type BrowserSession,
} from './browserApi.ts';
import {
  agentCursorColors,
  chooseBrowserBacking,
  coveredByFloatingUi,
  desktopBrowserHost,
  desktopViewPlacement,
  localBrowserBridges,
  noteDesktopBrowserView,
  openBrowserPage,
  placementKey,
  takeDesktopOpeningUrl,
  type DesktopBrowserHost,
} from './desktopBrowserHost.ts';
import {
  BROWSER_INPUT_LIMITS,
  browserControlIndicatorLabel,
  browserControlLabel,
  browserEndedMessage,
  browserErrorMessage,
  browserTabLink,
  browserTabTitle,
  containSize,
  normalizeBrowserUrl,
  type Box,
} from './browserProtocol.ts';
import {
  BRIDGE_OS_LABELS,
  BRIDGE_OS_ORDER,
  browserSetupGuide,
  normalizeBridgeOs,
  type BridgeOs,
} from './browserSetupGuide.ts';
import { BrowserPathField, BrowserSetupSteps } from './BrowserSetupSteps.tsx';
import { buildRouteHash } from '../../utils/appLocation';
import { useBrowserSession } from './useBrowserSession.ts';
import { useFocusControl } from './useFocusControl.ts';

/** The refusal that means the bridge has no usable Chromium: the setup card's trigger. */
const BROWSER_UNAVAILABLE = 'browser_unavailable';

export interface BrowserAuxTabProps {
  /** The bound session, or undefined while the tab still shows the picker. */
  sessionId?: string;
  /** Bridge preselected in the picker. */
  bridgeId?: string;
  /** The person switched this tab to the stream: pages it opens are never desktop views. */
  preferStream?: boolean;
  /**
   * A page to open as soon as a bridge is chosen (a link followed from rendered
   * markdown). Only an unbound tab uses it.
   */
  initialUrl?: string;
  isMobile?: boolean;
  /** Binds this tab to a session (an opened or an existing one). */
  onBindSession: (sessionId: string, bridgeId: string, title?: string, options?: { preferStream?: boolean }) => void;
  /** Returns this tab to the picker (after its session ended or was closed). */
  onReset: () => void;
  /** The page title changed: the tab strip follows it. */
  onTitle: (title: string) => void;
}

/** A Browser aux tab: a picker until it is bound to a session, then the live shared browser. */
export function BrowserAuxTab(props: BrowserAuxTabProps) {
  return props.sessionId ? <BrowserSessionView {...props} sessionId={props.sessionId} /> : <BrowserSessionPicker {...props} />;
}

function useElementBox(ref: React.RefObject<HTMLElement | null>): Box | undefined {
  const [box, setBox] = useState<Box>();
  useEffect(() => {
    const node = ref.current;
    if (!node) return;
    const measure = () => {
      const { width, height } = node.getBoundingClientRect();
      setBox((current) => (current?.width === width && current.height === height ? current : { width, height }));
    };
    measure();
    if (typeof ResizeObserver === 'undefined') return;
    const observer = new ResizeObserver(measure);
    observer.observe(node);
    return () => observer.disconnect();
  }, [ref]);
  return box;
}

function usePageVisible(): boolean {
  const [visible, setVisible] = useState(() => typeof document === 'undefined' || document.visibilityState !== 'hidden');
  useEffect(() => {
    const update = () => setVisible(document.visibilityState !== 'hidden');
    document.addEventListener('visibilitychange', update);
    return () => document.removeEventListener('visibilitychange', update);
  }, []);
  return visible;
}

/**
 * Whether this window can show a bridge's pages in a desktop view: the desktop
 * app's host, the bridge running on this machine and advertising desktop
 * sessions. undefined while that is being checked.
 */
function useDesktopAvailability(host: DesktopBrowserHost | null, bridgeId: string): { local?: boolean; desktop?: boolean } {
  const [state, setState] = useState<{ local?: boolean; desktop?: boolean }>({});
  useEffect(() => {
    if (!host || !bridgeId) {
      setState(host ? {} : { local: false, desktop: false });
      return;
    }
    let cancelled = false;
    const abort = new AbortController();
    Promise.all([
      localBrowserBridges(host),
      listBrowserBridges(abort.signal).catch(() => [] as BrowserBridge[]),
    ]).then(([local, bridges]) => {
      if (cancelled) return;
      setState({ local: local.has(bridgeId), desktop: Boolean(bridges.find((bridge) => bridge.bridgeId === bridgeId)?.desktop) });
    });
    return () => { cancelled = true; abort.abort(); };
  }, [host, bridgeId]);
  return state;
}

function BrowserSessionView({ sessionId, isMobile = false, preferStream = false, onReset, onTitle, onBindSession }: BrowserAuxTabProps & { sessionId: string }) {
  const areaRef = useRef<HTMLDivElement | null>(null);
  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const box = useElementBox(areaRef);
  const visible = usePageVisible();
  const session = useBrowserSession(sessionId, canvasRef, { box, visible });
  const { status, tab, frameSize, cursor } = session;
  const youControl = session.control === 'you';
  const host = useMemo(desktopBrowserHost, []);
  const desktop = session.backing === 'desktop';
  const availability = useDesktopAvailability(host, session.bridgeId);
  // This window shows the page in its own native view; a desktop session
  // anywhere else (web UI, phone, another computer) cannot be shown here.
  const hostsHere = desktop && Boolean(host) && availability.local === true;
  const elsewhere = desktop && (!host || availability.local === false);
  const [desktopError, setDesktopError] = useState('');
  // A switch refused with browser_unavailable: the setup card for the bridge's OS.
  const [switchSetup, setSwitchSetup] = useState<{ desktop: boolean; machineOs?: string }>();
  const [switching, setSwitching] = useState(false);
  // Pages the person opened (never an agent's) can switch between the stream
  // and the desktop view, when this window can host one.
  const canSwitch = !session.instance && status !== 'ended' && Boolean(session.backing) &&
    (desktop || (Boolean(host) && availability.local === true && availability.desktop === true));
  const control = useStreamControl(youControl && status === 'live' && !desktop, areaRef, canvasRef, session.sendInput, BROWSER_INPUT_LIMITS);
  const [address, setAddress] = useState('');
  const [editing, setEditing] = useState(false);
  const [addressError, setAddressError] = useState('');
  const takeFocus = useRef<boolean | undefined>(undefined);
  const wasActive = useRef(false);
  const rootRef = useRef<HTMLDivElement | null>(null);
  const live = status === 'live';
  // Control follows focus: focusing the page takes it, focus leaving the tab
  // (or the window, or the tab closing) gives it back after a short pause.
  const focusControl = useFocusControl({
    root: rootRef,
    sessionId,
    live,
    youControl,
    control: session.control,
    take: (keyboard) => {
      takeFocus.current = keyboard;
      session.takeControl();
    },
    // Stops local input (key-ups first) and sends the release here, not from
    // the control.active effect, which does not run when the tab unmounts.
    release: () => {
      wasActive.current = false;
      if (control.active) control.disable();
      session.releaseControl();
    },
    nativeHost: hostsHere ? host : null,
  });
  // Each time the viewer is live again, recheck the agent's pending secure forms.
  const [formRefresh, setFormRefresh] = useState(0);
  useEffect(() => {
    if (status === 'live') setFormRefresh((n) => n + 1);
  }, [status]);

  // The URL bar shows the page's address unless the person is typing in it.
  useEffect(() => {
    if (!editing) setAddress(tab?.url && tab.url !== 'about:blank' ? tab.url : '');
  }, [editing, tab?.url]);

  const title = browserTabTitle(tab);
  useEffect(() => {
    if (tab) onTitle(title);
    // onTitle is a fresh closure on every render of the dock.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [title, Boolean(tab)]);

  // Input flows only once the Hub confirms this viewer holds control.
  useEffect(() => {
    if (youControl && status === 'live' && !control.active) {
      const focus = takeFocus.current ?? false;
      takeFocus.current = undefined;
      control.enable(focus);
      if (focus) control.input.current?.focus({ preventScroll: true });
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [youControl, status]);

  // Leaving control locally (Escape) gives it back to everyone else.
  useEffect(() => {
    if (wasActive.current && !control.active && youControl) session.releaseControl();
    wasActive.current = control.active;
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [control.active]);

  const ended = status === 'ended';
  const actions = useMemo<AuxTabAction[]>(() => [
    { id: 'browser-reload', label: 'Reload page', icon: 'refresh', disabled: ended, onSelect: () => session.history('reload') },
    {
      id: 'browser-close-session',
      label: ended ? 'Open another page' : 'Close browser session',
      icon: ended ? 'plus' : 'trash',
      tone: ended ? undefined : 'danger',
      onSelect: () => {
        if (ended) {
          onReset();
          return;
        }
        void closeBrowserSession(sessionId).catch(() => undefined).finally(onReset);
      },
    },
    // eslint-disable-next-line react-hooks/exhaustive-deps
  ], [ended, sessionId]);
  useAuxTabActions(actions);

  // Reopens this tab's page with the other backing and closes the old session
  // (its desktop view, if any, goes when no tab shows it any more).
  const switchBacking = async (target: BrowserBacking) => {
    if (switching || !session.bridgeId) return;
    setSwitching(true);
    setDesktopError('');
    setSwitchSetup(undefined);
    const url = tab?.url || 'about:blank';
    try {
      const next = await openBrowserPage(session.bridgeId, url, target, host);
      if (target === 'desktop' && next.backing !== 'desktop') {
        void closeBrowserSession(next.sessionId).catch(() => undefined);
        setDesktopError('This page could not be shown in the desktop view.');
        setSwitching(false);
        return;
      }
      void closeBrowserSession(sessionId).catch(() => undefined);
      onBindSession(next.sessionId, session.bridgeId, browserTabTitle(tab), { preferStream: target === 'stream' });
    } catch (failure) {
      const code = failure instanceof BrowserApiError ? failure.code : '';
      setDesktopError(code ? browserErrorMessage(code) : 'The page could not be reopened.');
      setSwitching(false);
      if (code === BROWSER_UNAVAILABLE) {
        const bridgeId = session.bridgeId;
        setSwitchSetup({ desktop: target === 'desktop' });
        // The bridge's OS picks the first tab; the card shows Linux until it is known.
        listBrowserBridges()
          .then((rows) => {
            const machineOs = rows.find((row) => row.bridgeId === bridgeId)?.machineOs;
            setSwitchSetup((current) => (current ? { ...current, machineOs } : current));
          })
          .catch(() => undefined);
      }
    }
  };

  const submitAddress = (event: FormEvent) => {
    event.preventDefault();
    const url = normalizeBrowserUrl(address);
    if (!url) {
      setAddressError('Enter a web address (http or https).');
      return;
    }
    setAddressError('');
    setEditing(false);
    setAddress(url);
    session.navigate(url);
    (document.activeElement as HTMLElement | null)?.blur?.();
  };

  const toggleControl = (event: React.MouseEvent<HTMLButtonElement>) => {
    if (control.active) {
      // The control.active effect sends the release once.
      control.disable(true);
      return;
    }
    if (youControl) {
      session.releaseControl();
      return;
    }
    // A mouse click or keyboard press gets the hidden keyboard field focused;
    // a touch does not, so the on-screen keyboard stays closed until a tap.
    takeFocus.current = event.detail === 0 || (event.nativeEvent as PointerEvent).pointerType === 'mouse';
    focusControl.noteTake();
    session.takeControl();
  };

  const drawn = box && frameSize ? containSize(box, frameSize) : undefined;
  const iconSize = isMobile ? 'md' : 'sm';
  const busy = Boolean(tab?.loading);

  // The root has tabIndex -1: a click on a part of the tab that is not itself
  // focusable (toolbar gaps, the status row, the frame around a desktop view)
  // focuses the tab rather than the document body, so control is kept.
  return (
    <div ref={rootRef} tabIndex={-1} data-debug-id="browser-aux-tab" className="flex h-full min-h-0 w-full min-w-0 flex-col bg-canvas text-primary outline-none" onBlur={focusControl.onRootBlur}>
      <div data-debug-id="browser-toolbar" className="flex flex-wrap items-center gap-1 border-b border-subtle bg-surface px-2 py-1.5">
        <IconButton icon="arrow-left" label="Back" size={iconSize} disabled={!live || !tab?.canGoBack}
          onClick={() => session.history('back')} data-debug-id="browser-back" />
        <IconButton icon="arrow-right" label="Forward" size={iconSize} disabled={!live || !tab?.canGoForward}
          onClick={() => session.history('forward')} data-debug-id="browser-forward" />
        <IconButton icon="refresh" label={busy ? 'Loading, reload' : 'Reload'} size={iconSize} disabled={!live}
          loading={busy} onClick={() => session.history('reload')} data-debug-id="browser-reload" />
        <form onSubmit={submitAddress} className="order-last flex min-w-0 basis-full items-center gap-1 sm:order-none sm:basis-0 sm:flex-1">
          <label className="flex min-h-9 min-w-0 flex-1 items-center gap-2 rounded-[var(--radius-md)] border border-subtle bg-surface-raised px-2 focus-within:border-accent focus-within:shadow-focus">
            <span className="sr-only">Web address</span>
            <Icon name={busy ? 'clock' : 'search'} size="sm" className="shrink-0 text-muted" />
            <input
              type="text"
              inputMode="url"
              enterKeyHint="go"
              autoComplete="off"
              autoCapitalize="off"
              spellCheck={false}
              value={address}
              disabled={ended}
              placeholder="Enter a web address"
              data-debug-id="browser-url"
              aria-invalid={addressError ? true : undefined}
              onFocus={(event) => { setEditing(true); event.currentTarget.select(); }}
              onBlur={() => setEditing(false)}
              onChange={(event) => { setAddress(event.target.value); setAddressError(''); setSwitchSetup(undefined); }}
              onKeyDown={(event) => {
                if (event.key === 'Escape') {
                  setAddress(tab?.url && tab.url !== 'about:blank' ? tab.url : '');
                  event.currentTarget.blur();
                }
              }}
              className="min-w-0 flex-1 bg-transparent py-1.5 font-mono text-[length:var(--text-code-sm-size)] text-primary outline-none placeholder:font-sans placeholder:text-muted"
            />
          </label>
          {/* Beside the address it names; on a phone the address row has the room. */}
          <CopyTabLinkButton sessionId={sessionId} size={iconSize} />
        </form>
        {canSwitch ? (
          <IconButton
            icon={desktop ? 'globe' : 'device'}
            label={desktop ? 'Show as stream' : 'Show in desktop view'}
            size={iconSize}
            loading={switching}
            onClick={() => void switchBacking(desktop ? 'stream' : 'desktop')}
            data-debug-id="browser-backing-toggle"
          />
        ) : null}
        {/* Who has control, as an icon; clicking it still takes or releases by hand. */}
        <IconButton
          ref={control.toggle}
          icon={session.control === 'agent' ? 'bot' : 'pointer'}
          pressed={youControl}
          label={browserControlIndicatorLabel(session.control)}
          size={iconSize}
          disabled={!live}
          onClick={toggleControl}
          onKeyDown={(event) => { if (event.key === 'Escape' && control.active) control.disable(true); }}
          data-debug-id="browser-control-toggle"
          data-control={session.control || 'none'}
          className="ml-auto"
        />
      </div>
      <div className="flex min-h-7 items-center gap-2 border-b border-subtle px-3 py-1" data-debug-id="browser-status-row">
        <Text role="caption" tone="muted" data-debug-id="browser-control-state" aria-live="polite">
          {live || session.control ? browserControlLabel(session.control) : ''}
        </Text>
        {session.instance ? <Badge tone="info">Agent session</Badge> : null}
        {desktop ? <Badge tone="neutral" data-debug-id="browser-backing-desktop">Desktop view</Badge> : null}
        {addressError || session.notice || desktopError ? (
          <Text role="caption" tone="danger" className="ml-auto truncate" data-debug-id="browser-notice" aria-live="polite">
            {addressError || session.notice || desktopError}
          </Text>
        ) : null}
      </div>
      {switchSetup ? (
        <div className="max-h-[60%] shrink-0 overflow-y-auto border-b border-subtle bg-canvas p-2 sm:p-3">
          <BrowserSetupCard
            bridgeId={session.bridgeId}
            machineOs={switchSetup.machineOs}
            desktop={switchSetup.desktop}
            onDismiss={() => { setSwitchSetup(undefined); setDesktopError(''); }}
          />
        </div>
      ) : null}
      <div className="relative min-h-0 flex-1 overflow-hidden bg-surface">
        {hostsHere && host ? (
          <DesktopBrowserViewport
            host={host}
            sessionId={sessionId}
            bridgeId={session.bridgeId}
            url={tab?.url}
            live={live}
            pageVisible={visible}
            viewer={session.viewer}
            cursor={cursor}
            control={session.control}
            onError={setDesktopError}
          />
        ) : null}
        {elsewhere && status !== 'ended' ? (
          <div className="absolute inset-0 z-10 grid place-items-center bg-surface p-4 text-center" data-debug-id="browser-desktop-elsewhere">
            <div className="flex max-w-sm flex-col items-center gap-3 rounded-[var(--radius-lg)] border border-subtle bg-surface-raised p-4">
              <Icon name="device" size="lg" className="text-muted" />
              <Text role="body-sm" tone="muted">
                This page is open in the desktop app on the bridge's computer, so it is not streamed here.
              </Text>
              {canSwitch ? (
                <Button size="sm" variant="secondary" loading={switching} onClick={() => void switchBacking('stream')} data-debug-id="browser-show-as-stream">
                  Show here as a stream
                </Button>
              ) : null}
            </div>
          </div>
        ) : null}
        <div
          ref={areaRef}
          data-debug-id="browser-viewport"
          data-mobile-swipe-ignore={control.active ? 'true' : undefined}
          // Focusable so that clicking or tabbing into the page takes control.
          tabIndex={live && !desktop && !control.active ? 0 : -1}
          role={desktop ? undefined : 'group'}
          aria-label={desktop ? undefined : 'Shared browser page'}
          className={`absolute inset-0 grid place-items-center overflow-hidden outline-none ${control.active ? 'touch-none cursor-default' : ''}`}
          onFocus={desktop ? undefined : focusControl.onPageFocus}
          onPointerDown={(event) => {
            if (control.active) control.onPointer(event, 'down');
            else if (!desktop) focusControl.onPagePointerDown(event);
          }}
          onPointerMove={(event) => { if (control.active) control.onPointer(event, 'move'); }}
          onPointerUp={(event) => { if (control.active) control.onPointer(event, 'up'); }}
          onPointerCancel={(event) => { if (control.active) control.release(event); }}
          onLostPointerCapture={(event) => { if (control.active) control.release(event); }}
          onContextMenu={(event) => { if (control.active) event.preventDefault(); }}
        >
          <div
            className={desktop ? 'hidden' : 'relative'}
            style={drawn ? { width: drawn.width, height: drawn.height } : { width: 0, height: 0 }}
          >
            <canvas
              ref={canvasRef}
              data-debug-id="browser-canvas"
              role="img"
              aria-label={tab?.title ? `Shared browser: ${tab.title}` : 'Shared browser'}
              className={`block h-full w-full select-none ${control.active ? 'outline outline-1 outline-accent' : ''}`}
            />
            {cursor && drawn ? <AgentCursor x={cursor.x} y={cursor.y} clicks={cursor.clicks} /> : null}
          </div>
        </div>
        {!live ? (
          // While reconnecting the last frame stays visible behind a card; any
          // other state covers it, so a stale page never reads as live.
          <div
            className={`absolute inset-0 grid place-items-center p-4 text-center ${status === 'reconnecting' ? '' : 'bg-surface'}`}
            data-debug-id={`browser-state-${status}`}
          >
            <div className="flex max-w-sm flex-col items-center gap-3 rounded-[var(--radius-lg)] border border-subtle bg-surface-raised p-4" aria-live="polite">
              {status === 'ended' ? (
                <>
                  <Text role="body-sm" tone="muted">{browserEndedMessage(session.endedReason)}</Text>
                  <Button size="sm" variant="secondary" onClick={onReset} data-debug-id="browser-open-another">Open another page</Button>
                </>
              ) : status === 'offline' ? (
                <Text role="body-sm" tone="muted">The bridge is offline. This page comes back when it reconnects.</Text>
              ) : (
                <>
                  <Spinner size="md" label={status === 'reconnecting' ? 'Reconnecting to the shared browser' : 'Connecting to the shared browser'} />
                  <Text role="body-sm" tone="muted" aria-hidden="true">{status === 'reconnecting' ? 'Reconnecting to the shared browser' : 'Connecting to the shared browser'}</Text>
                </>
              )}
            </div>
          </div>
        ) : null}
        <textarea
          ref={control.input}
          aria-label="Shared browser keyboard input"
          tabIndex={control.active ? 0 : -1}
          autoComplete="off"
          autoCapitalize="off"
          spellCheck={false}
          className="pointer-events-none absolute left-1/2 top-1/2 h-px w-px opacity-0"
          onBlur={control.blur}
          onKeyDown={(event) => { if (control.active) control.onKey(event, 'down'); }}
          onKeyUp={(event) => { if (control.active) control.onKey(event, 'up'); }}
          onInput={(event) => { if (control.active) control.commitText(event); }}
          onCompositionStart={control.compositionStart}
          onCompositionEnd={control.compositionEnd}
          aria-describedby={control.active ? `browser-control-hint-${sessionId}` : undefined}
        />
        {control.active ? (
          <div id={`browser-control-hint-${sessionId}`} className="pointer-events-none absolute inset-x-0 bottom-0 border-t border-subtle bg-canvas px-3 py-1.5 text-center">
            <Text role="caption" tone="muted">You have control. Press Esc to release. Use secure forms for passwords.</Text>
          </div>
        ) : null}
        {/* An agent's shared tab: its secure forms (passwords) are filled in here, never typed into the page. */}
        {session.instance && status !== 'ended' ? <SharedTabSecureForms sessionId={sessionId} reconnect={formRefresh} /> : null}
      </div>
    </div>
  );
}

const requestFrame = (callback: () => void): number =>
  typeof window !== 'undefined' && typeof window.requestAnimationFrame === 'function'
    ? window.requestAnimationFrame(callback)
    : (setTimeout(callback, 50) as unknown as number);
const cancelFrame = (handle: number) => {
  if (typeof window !== 'undefined' && typeof window.cancelAnimationFrame === 'function') window.cancelAnimationFrame(handle);
  clearTimeout(handle);
};

/**
 * Copies this tab's link (<origin>/#/streams/<id>), for a person to hand the
 * exact tab to an agent or open it on another device. Icon-only; the icon and
 * tooltip read "Copied" for a moment after a copy.
 */
function CopyTabLinkButton({ sessionId, size }: { sessionId: string; size: 'sm' | 'md' }) {
  // The time of the last copy: a second copy restarts the 2 s feedback.
  const [copiedAt, setCopiedAt] = useState(0);
  const copied = copiedAt > 0;
  useEffect(() => {
    if (!copiedAt) return;
    const timer = setTimeout(() => setCopiedAt(0), 2000);
    return () => clearTimeout(timer);
  }, [copiedAt]);
  return (
    <IconButton
      type="button"
      icon={copied ? 'check' : 'link'}
      label={copied ? 'Copied' : 'Copy link'}
      size={size}
      data-debug-id="browser-copy-link"
      onClick={() => {
        void navigator.clipboard?.writeText(browserTabLink(sessionId, window.location.origin))
          .then(() => setCopiedAt(Date.now()), () => undefined);
      }}
    />
  );
}

/**
 * The page area of a desktop-backed session shown in this window: the desktop
 * app's native view is created (once per session) and kept over this element
 * each frame (pane resizes and moves, tab switches, window zoom). It hides
 * while the element has no size, the window is hidden, the session is not live
 * or a menu or dialog overlaps it, and when this tab unmounts; it is destroyed
 * only once no tab shows the session (retainDesktopBrowserViews). The control
 * state frames it, and the agent cursor is drawn over it by the app.
 */
function DesktopBrowserViewport({ host, sessionId, bridgeId, url, live, pageVisible, viewer, cursor, control, onError }: {
  host: DesktopBrowserHost;
  sessionId: string;
  bridgeId: string;
  url?: string;
  live: boolean;
  pageVisible: boolean;
  viewer: string;
  cursor?: { x: number; y: number; clicks: number };
  control?: string;
  onError: (message: string) => void;
}) {
  const ref = useRef<HTMLDivElement | null>(null);
  const [attached, setAttached] = useState(false);
  const state = useRef({ live, pageVisible });
  state.current = { live, pageVisible };
  const hasUrl = url !== undefined;

  useEffect(() => {
    if (!hasUrl) return;
    let cancelled = false;
    noteDesktopBrowserView(sessionId, bridgeId);
    host.attach(sessionId, bridgeId, takeDesktopOpeningUrl(sessionId, url)).then((reply) => {
      if (cancelled) return;
      if (reply?.ok) setAttached(true);
      else onError(reply?.error || 'The desktop view could not be opened.');
    }, () => { if (!cancelled) onError('The desktop view could not be opened.'); });
    return () => { cancelled = true; };
    // The view is created once per session; later URLs come from the page itself.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [host, sessionId, bridgeId, hasUrl]);

  useEffect(() => {
    if (!attached) return;
    let frame = 0;
    let last = '';
    let bounds = { x: 0, y: 0, width: 0, height: 0 };
    const tick = () => {
      const node = ref.current;
      const rect = node?.getBoundingClientRect();
      const covered = rect ? coveredByFloatingUi(rect, node?.ownerDocument) : false;
      const placement = desktopViewPlacement(rect, { ...state.current, covered });
      const key = placementKey(placement);
      if (key !== last) {
        last = key;
        bounds = placement.bounds;
        void host.setBounds(sessionId, placement.bounds, placement.visible).catch(() => undefined);
      }
      frame = requestFrame(tick);
    };
    tick();
    return () => {
      cancelFrame(frame);
      // Leaving the tab hides the view; closing the tab destroys it.
      void host.setBounds(sessionId, bounds, false).catch(() => undefined);
    };
  }, [attached, host, sessionId]);

  useEffect(() => {
    if (attached) void host.update(sessionId, { viewer }).catch(() => undefined);
  }, [attached, host, sessionId, viewer]);

  useEffect(() => {
    if (!attached) return;
    void host.update(sessionId, { cursor: cursor ? { x: cursor.x, y: cursor.y, clicks: cursor.clicks, ...agentCursorColors() } : null })
      .catch(() => undefined);
  }, [attached, host, sessionId, cursor?.x, cursor?.y, cursor?.clicks, Boolean(cursor)]);

  const frameTone = control === 'you' ? 'border-accent' : control === 'agent' ? 'border-info' : 'border-subtle';
  return (
    <div className={`absolute inset-0 border-2 ${frameTone}`} data-debug-id="browser-desktop-view" data-control={control || 'none'}>
      <div ref={ref} className="h-full w-full" data-debug-id="browser-desktop-area" />
    </div>
  );
}

/** Where the agent points in the shared browser, with a pulse on each click. */
function AgentCursor({ x, y, clicks }: { x: number; y: number; clicks: number }) {
  return (
    <div
      data-debug-id="browser-agent-cursor"
      aria-hidden="true"
      className="pointer-events-none absolute transition-[left,top] duration-fast ease-standard motion-reduce:transition-none"
      style={{ left: `${x * 100}%`, top: `${y * 100}%` }}
    >
      {clicks > 0 ? (
        <span
          key={clicks}
          data-debug-id="browser-agent-click"
          className="absolute -left-3 -top-3 h-6 w-6 rounded-full border-2 border-info animate-ping motion-reduce:animate-none"
          style={{ animationIterationCount: 1 }}
        />
      ) : null}
      <span className="absolute -left-1 -top-0.5 text-info drop-shadow">
        <Icon name="pointer" size="md" />
      </span>
      <span className="absolute left-3 top-4 rounded-[var(--radius-sm)] bg-info px-1.5 text-[length:var(--text-caption-size)] font-medium text-accent-fg">
        Agent
      </span>
    </div>
  );
}

/**
 * How to enable the shared browser on a bridge after browser_unavailable: one
 * segmented tab per OS (starting on the bridge's own, Linux when unknown) with
 * the install and find-path steps, then the path field that saves it on the
 * bridge. No config.toml edit or restart. Mirrors docs/shared-browser.md,
 * "Enabling the shared browser".
 */
export function BrowserSetupCard({ bridgeId, machineOs, desktop = false, onDismiss }: {
  bridgeId: string;
  /** The bridge's OS as the Hub reports it; undefined when unknown. */
  machineOs?: string;
  /** The refused open asked for a desktop view. */
  desktop?: boolean;
  onDismiss?: () => void;
}) {
  const [chosen, setChosen] = useState<BridgeOs>();
  const titleId = useId();
  const bridgeOs = normalizeBridgeOs(machineOs);
  const selected = chosen ?? bridgeOs;
  const troubleshooting = browserSetupGuide(bridgeOs, { desktop }).troubleshooting;
  // The path the bridge holds now, so a wrong saved path shows in the field.
  // A bridge too old to report it leaves the field empty; saving says why.
  const [configured, setConfigured] = useState('');
  useEffect(() => {
    let active = true;
    setConfigured('');
    getBridgeBrowserConfig(bridgeId).then((config) => { if (active) setConfigured(config.configuredBinary); }, () => undefined);
    return () => { active = false; };
  }, [bridgeId]);
  return (
    <Panel padding="none" data-debug-id="browser-setup-guide" aria-labelledby={titleId} className="p-3 sm:p-4">
      <div className="flex items-start gap-2">
        <Icon name="info" size="md" className="mt-0.5 shrink-0 text-muted" />
        <div className="min-w-0 flex-1 space-y-1">
          <Text as="h4" role="title" id={titleId}>Set up the shared browser on this bridge</Text>
          <Text role="body-sm" tone="muted">
            The bridge needs a Chromium-based browser it can start. Install one if needed, find its executable path,
            and save it below. Then open the page again.
          </Text>
        </div>
        {onDismiss ? <IconButton icon="close" label="Hide setup steps" size="sm" onClick={onDismiss} data-debug-id="browser-setup-dismiss" /> : null}
      </div>
      <Tabs value={selected} onChange={(value) => setChosen(normalizeBridgeOs(value))} variant="segmented" className="mt-3 space-y-3">
        <TabsList label="Bridge operating system" className="max-w-full overflow-x-auto">
          {BRIDGE_OS_ORDER.map((os) => (
            <Tab key={os} value={os} data-debug-id={`browser-setup-tab-${os}`}>
              {BRIDGE_OS_LABELS[os]}{os === bridgeOs && machineOs ? <span className="sr-only"> (this bridge)</span> : null}
            </Tab>
          ))}
        </TabsList>
        {BRIDGE_OS_ORDER.map((os) => (
          <TabsPanel key={os} value={os} className="outline-none focus-visible:shadow-focus">
            <BrowserSetupSteps guide={browserSetupGuide(os, { desktop })} idPrefix={`browser-setup-${os}`} />
          </TabsPanel>
        ))}
      </Tabs>
      <div className="mt-3 space-y-2 border-t border-subtle pt-3">
        <Text role="label" className="block">3. Save the path on this bridge</Text>
        <BrowserPathField
          bridgeId={bridgeId}
          configuredBinary={configured}
          placeholder={browserSetupGuide(selected).pathPlaceholder}
          debugId="browser-setup-path"
        />
        <Text role="body-sm" tone="muted">
          You can also change it later in{' '}
          <Link href={buildRouteHash('/settings/bridges', `bridge=${encodeURIComponent(bridgeId)}`)} data-debug-id="browser-setup-settings-link">
            Bridge settings
          </Link>
          .
        </Text>
      </div>
      <div className="mt-3 space-y-1.5 border-t border-subtle pt-3" data-debug-id="browser-setup-troubleshooting">
        <Text role="label" className="block">Still not available?</Text>
        <ul className="list-disc space-y-1 pl-5">
          {troubleshooting.map((note) => (
            <li key={note}><Text role="body-sm" tone="muted">{note}</Text></li>
          ))}
        </ul>
      </div>
    </Panel>
  );
}

function BrowserSessionPicker({ bridgeId: preferredBridgeId, initialUrl, isMobile = false, preferStream = false, onBindSession }: BrowserAuxTabProps) {
  const host = useMemo(desktopBrowserHost, []);
  const [local, setLocal] = useState<ReadonlySet<string>>(new Set());
  const [bridges, setBridges] = useState<BrowserBridge[]>();
  const [sessions, setSessions] = useState<BrowserSession[]>([]);
  const [loadError, setLoadError] = useState('');
  const [bridgeId, setBridgeId] = useState('');
  const followUrl = initialUrl ? normalizeBrowserUrl(initialUrl) : undefined;
  const [address, setAddress] = useState(followUrl || '');
  const autoOpened = useRef(false);
  const [error, setError] = useState('');
  // The refusal code behind `error` (browser_unavailable shows the setup card)
  // and whether that open asked for a desktop view.
  const [errorCode, setErrorCode] = useState('');
  const [errorDesktop, setErrorDesktop] = useState(false);
  const [opening, setOpening] = useState(false);
  const [reload, setReload] = useState(0);
  const inputRef = useRef<HTMLInputElement | null>(null);
  const [closing, setClosing] = useState<ReadonlySet<string>>(new Set());

  // Closing an aux tab leaves its session running, so open pages can be closed here.
  const closeSession = (sessionId: string) => {
    setClosing((current) => new Set(current).add(sessionId));
    closeBrowserSession(sessionId)
      .then(() => setSessions((current) => current.filter((row) => row.sessionId !== sessionId)))
      .catch((failure) => {
        setError(failure instanceof BrowserApiError && failure.code ? browserErrorMessage(failure.code) : 'The page could not be closed.');
        setErrorCode('');
      })
      .finally(() => setClosing((current) => {
        const next = new Set(current);
        next.delete(sessionId);
        return next;
      }));
  };

  useEffect(() => {
    const abort = new AbortController();
    setLoadError('');
    Promise.all([listBrowserBridges(abort.signal), listBrowserSessions(abort.signal), localBrowserBridges(host)])
      .then(([bridgeRows, sessionRows, localIds]) => {
        if (abort.signal.aborted) return;
        setBridges(bridgeRows);
        setSessions(sessionRows);
        setLocal(localIds);
      })
      .catch(() => {
        if (!abort.signal.aborted) setLoadError('Could not load your bridges.');
      });
    return () => abort.abort();
  }, [reload]);

  const usable = useMemo(() => (bridges || []).filter((bridge) => bridge.online && bridge.supported), [bridges]);
  useEffect(() => {
    if (usable.some((bridge) => bridge.bridgeId === bridgeId)) return;
    const preferred = usable.find((bridge) => bridge.bridgeId === preferredBridgeId) ?? usable[0];
    setBridgeId(preferred?.bridgeId ?? '');
  }, [usable, bridgeId, preferredBridgeId]);

  useEffect(() => {
    if (!isMobile) inputRef.current?.focus();
  }, [isMobile, bridges]);

  const labelOf = (id: string) => (bridges || []).find((bridge) => bridge.bridgeId === id)?.label || id;
  const clearError = () => {
    setError('');
    setErrorCode('');
  };

  const open = (event: FormEvent) => {
    event.preventDefault();
    void openAddress(address);
  };

  // A followed link opens on the preselected bridge without another click.
  useEffect(() => {
    if (!followUrl || !bridgeId || autoOpened.current) return;
    autoOpened.current = true;
    void openAddress(followUrl);
  }, [followUrl, bridgeId]); // eslint-disable-line react-hooks/exhaustive-deps

  const openAddress = async (raw: string) => {
    if (!bridgeId || opening) return;
    const url = raw.trim() ? normalizeBrowserUrl(raw) : 'about:blank';
    if (!url) {
      setError('Enter a web address (http or https).');
      setErrorCode('');
      return;
    }
    clearError();
    setOpening(true);
    // In the desktop app a bridge on this computer shows the page in a native view.
    const backing = chooseBrowserBacking({
      host: Boolean(host), local: local.has(bridgeId), preferStream,
      bridgeDesktop: Boolean(usable.find((bridge) => bridge.bridgeId === bridgeId)?.desktop),
    });
    try {
      const session = await openBrowserPage(bridgeId, url, backing, host);
      onBindSession(session.sessionId, session.bridgeId, browserTabTitle(session.url === 'about:blank' ? undefined : session), { preferStream });
    } catch (failure) {
      const code = failure instanceof BrowserApiError ? failure.code : '';
      setError(code ? browserErrorMessage(code) : 'The page could not be opened.');
      setErrorCode(code);
      setErrorDesktop(backing === 'desktop');
      setOpening(false);
    }
  };

  return (
    <div data-debug-id="browser-picker" className="flex h-full min-h-0 w-full flex-col items-center overflow-y-auto bg-canvas p-4 text-primary sm:p-5">
      <div className="w-full max-w-2xl space-y-5">
        <div className="space-y-1">
          <Text as="h3" role="heading">Shared browser</Text>
          <Text role="body-sm" tone="muted">
            Open a page in the browser on one of your bridges. You and your agents see the same page, and one of you
            controls it at a time.
          </Text>
        </div>

        {bridges === undefined && !loadError ? (
          <Spinner size="md" label="Loading bridges" />
        ) : loadError ? (
          <div className="flex items-center gap-3">
            <Text role="body-sm" tone="danger">{loadError}</Text>
            <Button size="sm" variant="secondary" onClick={() => setReload((value) => value + 1)}>Try again</Button>
          </div>
        ) : usable.length === 0 ? (
          <div data-debug-id="browser-picker-no-bridge" className="rounded-[var(--radius-lg)] border border-subtle bg-surface-raised p-4">
            <Text role="body-sm" tone="muted">
              No online bridge has the shared browser. Start a bridge with browser sessions, then try again.
            </Text>
            <div className="mt-3 flex flex-wrap items-center gap-3">
              <Button size="sm" variant="secondary" onClick={() => setReload((value) => value + 1)}>Refresh</Button>
              {/* A followed link still has somewhere to go without a shared browser. */}
              {followUrl ? (
                <Link href={followUrl} target="_blank" rel="noreferrer" data-debug-id="browser-picker-open-elsewhere">
                  Open in a new window instead
                </Link>
              ) : null}
            </div>
          </div>
        ) : (
          <form onSubmit={open} className="space-y-3" data-debug-id="browser-picker-form">
            <fieldset className="space-y-2">
              <legend><Text as="span" role="overline" tone="faint">Bridge</Text></legend>
              <div className="grid grid-cols-1 gap-2 sm:grid-cols-2">
                {usable.map((bridge) => (
                  <label
                    key={bridge.bridgeId}
                    data-debug-id={`browser-picker-bridge-${bridge.bridgeId}`}
                    className={`flex min-h-11 cursor-pointer items-center gap-3 rounded-[var(--radius-lg)] border px-3 py-2 ${
                      bridge.bridgeId === bridgeId ? 'border-accent bg-surface-raised' : 'border-subtle bg-surface hover:bg-surface-raised'
                    }`}
                  >
                    <input
                      type="radio"
                      name="browser-bridge"
                      className="sr-only"
                      checked={bridge.bridgeId === bridgeId}
                      onChange={() => { setBridgeId(bridge.bridgeId); clearError(); }}
                    />
                    <Icon name="device" size="md" className="shrink-0 text-muted" />
                    <span className="min-w-0 flex-1">
                      <Text as="span" role="title" className="block truncate">{bridge.label}</Text>
                      <span className="flex min-w-0 items-center gap-2">
                        <Text as="span" role="code-sm" tone="muted" className="truncate">{bridge.bridgeId}</Text>
                        {/* Pages on this computer's bridge open in a desktop view. */}
                        {local.has(bridge.bridgeId) && bridge.desktop && host ? (
                          <Badge tone="neutral" className="shrink-0" data-debug-id={`browser-picker-local-${bridge.bridgeId}`}>This computer</Badge>
                        ) : null}
                      </span>
                    </span>
                    {bridge.bridgeId === bridgeId ? <Icon name="check" size="sm" className="shrink-0 text-accent" /> : null}
                  </label>
                ))}
              </div>
            </fieldset>
            <label className="block space-y-2">
              <Text as="span" role="overline" tone="faint" className="block">Web address</Text>
              <span className="flex flex-col gap-2 sm:flex-row">
                <input
                  ref={inputRef}
                  type="text"
                  inputMode="url"
                  enterKeyHint="go"
                  autoComplete="off"
                  autoCapitalize="off"
                  spellCheck={false}
                  value={address}
                  placeholder="example.com"
                  data-debug-id="browser-picker-url"
                  aria-invalid={error ? true : undefined}
                  onChange={(event) => { setAddress(event.target.value); clearError(); }}
                  className="min-h-10 min-w-0 flex-1 rounded-[var(--radius-md)] border border-subtle bg-surface-raised px-3 font-mono text-[length:var(--text-code-size)] text-primary outline-none placeholder:text-muted focus:border-accent focus:shadow-focus"
                />
                <Button type="submit" variant="primary" loading={opening} disabled={!bridgeId} data-debug-id="browser-picker-open">
                  Open
                </Button>
              </span>
            </label>
            {error ? <Text role="body-sm" tone="danger" data-debug-id="browser-picker-error">{error}</Text> : null}
            {error && errorCode === BROWSER_UNAVAILABLE ? (
              <BrowserSetupCard
                bridgeId={bridgeId}
                machineOs={usable.find((bridge) => bridge.bridgeId === bridgeId)?.machineOs}
                desktop={errorDesktop}
                onDismiss={clearError}
              />
            ) : null}
          </form>
        )}

        {sessions.length > 0 ? (
          <section className="space-y-2" data-debug-id="browser-picker-sessions">
            <Text as="h4" role="overline" tone="faint">Open pages</Text>
            {/* One column: page titles and addresses need the width. */}
            <div className="grid grid-cols-1 gap-2">
              {sessions.map((session) => (
                <div
                  key={session.sessionId}
                  className="flex min-h-12 items-center gap-1 rounded-[var(--radius-lg)] border border-subtle bg-surface pr-1 hover:bg-surface-raised"
                >
                  <button
                    type="button"
                    data-debug-id={`browser-picker-session-${session.sessionId}`}
                    onClick={() => onBindSession(session.sessionId, session.bridgeId, browserTabTitle(session), { preferStream })}
                    className="flex min-h-12 min-w-0 flex-1 items-center justify-between gap-3 rounded-[var(--radius-lg)] px-3 py-2 text-left focus-visible:outline-none focus-visible:shadow-focus"
                  >
                    <span className="min-w-0">
                      <Text as="span" role="title" className="block truncate">{browserTabTitle(session)}</Text>
                      <Text as="span" role="code-sm" tone="muted" className="block truncate">
                        {session.url || labelOf(session.bridgeId)}
                      </Text>
                    </span>
                    <Badge tone={session.instance ? 'info' : 'neutral'}>{session.instance ? 'Agent' : labelOf(session.bridgeId)}</Badge>
                  </button>
                  <IconButton
                    icon="close"
                    label={`Close ${browserTabTitle(session)}`}
                    size={isMobile ? 'md' : 'sm'}
                    loading={closing.has(session.sessionId)}
                    data-debug-id={`browser-picker-close-${session.sessionId}`}
                    onClick={() => closeSession(session.sessionId)}
                  />
                </div>
              ))}
            </div>
          </section>
        ) : null}
      </div>
    </div>
  );
}

export default BrowserAuxTab;
