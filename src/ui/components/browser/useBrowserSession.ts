import { useCallback, useEffect, useRef, useState, type RefObject } from 'react';
import { createFramePieceAssembler } from './browserFrames.ts';
import { isContinuousInput, type StreamInputEvent } from '../streams/streamInput.ts';
import { reconnectBackoffMs } from '../../api/reconnectBackoff.ts';
import { BrowserApiError, browserViewUrl, getBrowserSession, type BrowserBacking } from './browserApi.ts';
import {
  BROWSER_MAX_FRAME_BYTES,
  BROWSER_MAX_FRAME_SEQ,
  BROWSER_WIRE_KIND_FRAME,
  browserErrorMessage,
  browserMessages,
  decodeBrowserViewerMessage,
  isBrowserSessionId,
  viewportForBox,
  type Box,
  type BrowserControl,
  type BrowserCursor,
  type BrowserTabState,
} from './browserProtocol.ts';

/**
 * connecting: first connection, no frame yet. live: frames are arriving (a
 * desktop-backed session: the Hub said hello; its page is a native view).
 * reconnecting: the socket dropped; trying again. offline: the bridge is away;
 * the session comes back when it reconnects. ended: final (see endedReason).
 */
export type BrowserSessionStatus = 'connecting' | 'live' | 'reconnecting' | 'offline' | 'ended';

export type BrowserCursorState = BrowserCursor & { clicks: number };

// A socket still opening is given longer than Firefox's per-host WebSocket
// reconnect delay (network.websocket.delay-failed-reconnects, up to 60s): aborting
// a handshake Firefox is merely holding back counts as one more failure, which
// grows both our backoff and Firefox's. Once open, the Hub's hello is the
// protocol-ready signal, and a socket silent past HELLO_TIMEOUT_MS is retried.
const HANDSHAKE_TIMEOUT_MS = 75_000;
const HELLO_TIMEOUT_MS = 10_000;
// Jittered 1s, 2s, 4s, 8s, then 15s; reset by the Hub's hello or a frame.
const RETRY_BACKOFF = { baseMs: 1_000, maxMs: 15_000 };
const OFFLINE_RETRY_MS = 5_000;
const VIEWPORT_DEBOUNCE_MS = 200;
const NOTICE_MS = 6_000;
const CURSOR_IDLE_MS = 5_000;

export interface BrowserSessionOptions {
  /** Size of the area frames are drawn in, in CSS pixels. */
  box?: Box;
  /** False while the tab or window is hidden: the Hub then sends no frames. */
  visible: boolean;
}

/**
 * One viewer of a shared-browser session: the viewer WebSocket, ack-paced
 * frames drawn into `canvas`, tab state, control and the agent cursor.
 */
export function useBrowserSession(sessionId: string, canvas: RefObject<HTMLCanvasElement | null>, { box, visible }: BrowserSessionOptions) {
  const [status, setStatus] = useState<BrowserSessionStatus>('connecting');
  const [endedReason, setEndedReason] = useState('');
  const [tab, setTab] = useState<BrowserTabState>();
  const [control, setControl] = useState<BrowserControl>();
  const [instance, setInstance] = useState('');
  const [bridgeId, setBridgeId] = useState('');
  const [backing, setBacking] = useState<BrowserBacking>();
  const [viewer, setViewer] = useState('');
  const [cursor, setCursor] = useState<BrowserCursorState>();
  const [frameSize, setFrameSize] = useState<Box>();
  const [notice, setNotice] = useState('');
  const socketRef = useRef<WebSocket | undefined>(undefined);
  const viewportRef = useRef({ box, visible });
  viewportRef.current = { box, visible };
  const sentViewport = useRef('');
  const viewportTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);

  const send = useCallback((message: string) => {
    const socket = socketRef.current;
    if (socket?.readyState !== WebSocket.OPEN) return false;
    socket.send(message);
    return true;
  }, []);

  const sendViewport = useCallback(() => {
    clearTimeout(viewportTimer.current);
    viewportTimer.current = undefined;
    const { box: area, visible: shown } = viewportRef.current;
    const size = viewportForBox(area ?? { width: 0, height: 0 }, typeof window !== 'undefined' ? window.devicePixelRatio : 1);
    const message = browserMessages.viewport(size.width, size.height, shown);
    if (message === sentViewport.current) return;
    if (send(message)) sentViewport.current = message;
  }, [send]);

  useEffect(() => {
    if (!socketRef.current) return;
    clearTimeout(viewportTimer.current);
    // Hiding applies at once so the bridge stops capturing; showing and size
    // changes settle first, because each one makes the bridge re-attach.
    viewportTimer.current = setTimeout(sendViewport, visible ? VIEWPORT_DEBOUNCE_MS : 0);
    return () => clearTimeout(viewportTimer.current);
  }, [box?.width, box?.height, visible, sendViewport]);

  useEffect(() => {
    let disposed = false;
    let socket: WebSocket | undefined;
    let retryTimer: ReturnType<typeof setTimeout> | undefined;
    let connectTimer: ReturnType<typeof setTimeout> | undefined;
    let failures = 0;
    let abort = new AbortController();
    let drawing = false;
    let queued: { seq: number; frame: Blob } | undefined;
    let lastSize = '';

    setStatus('connecting');
    setEndedReason('');
    setTab(undefined);
    setControl(undefined);
    setCursor(undefined);
    setFrameSize(undefined);
    setBacking(undefined);
    setViewer('');
    if (!isBrowserSessionId(sessionId)) {
      setEndedReason('not_found');
      setStatus('ended');
      return;
    }

    const end = (reason: string) => {
      if (disposed) return;
      disposed = true;
      clearTimeout(retryTimer);
      clearTimeout(connectTimer);
      abort.abort();
      detach();
      setControl(undefined);
      setCursor(undefined);
      setEndedReason(reason);
      setStatus('ended');
    };

    const detach = () => {
      if (!socket) return;
      socket.onopen = socket.onmessage = socket.onclose = socket.onerror = null;
      socket.close();
      if (socketRef.current === socket) socketRef.current = undefined;
      socket = undefined;
    };

    const retry = (delay: number, next: BrowserSessionStatus) => {
      if (disposed) return;
      detach();
      setControl(undefined);
      setStatus(next);
      clearTimeout(retryTimer);
      retryTimer = setTimeout(() => { void connect(); }, delay);
    };

    const draw = async (seq: number, frame: Blob) => {
      drawing = true;
      try {
        const bitmap = await createImageBitmap(frame);
        const target = canvas.current;
        if (!disposed && target) {
          if (target.width !== bitmap.width) target.width = bitmap.width;
          if (target.height !== bitmap.height) target.height = bitmap.height;
          target.getContext('2d')?.drawImage(bitmap, 0, 0);
          const size = `${bitmap.width}x${bitmap.height}`;
          if (size !== lastSize) {
            lastSize = size;
            setFrameSize({ width: bitmap.width, height: bitmap.height });
          }
          setStatus('live');
        }
        bitmap.close?.();
      } catch {
        // An undecodable frame is skipped; the ack below keeps frames flowing.
      }
      // Cumulative ack: this frame (and any it replaced) has been drawn.
      if (!disposed) send(browserMessages.ack(seq));
      drawing = false;
      const next = queued;
      queued = undefined;
      if (next && !disposed) void draw(next.seq, next.frame);
    };

    const connect = async () => {
      if (disposed) return;
      abort = new AbortController();
      const { signal } = abort;
      try {
        const session = await getBrowserSession(sessionId, signal);
        if (disposed) return;
        setBridgeId(session.bridgeId);
        setInstance(session.instance);
        setBacking(session.backing);
        setTab((current) => current ?? {
          url: session.url, title: session.title, loading: session.loading,
          canGoBack: session.canGoBack, canGoForward: session.canGoForward,
        });
        const url = await browserViewUrl(sessionId, signal);
        if (disposed) return;
        const assemble = createFramePieceAssembler(sessionId, { kind: BROWSER_WIRE_KIND_FRAME, frameLimit: BROWSER_MAX_FRAME_BYTES });
        const peer = new WebSocket(url);
        socket = peer;
        peer.binaryType = 'arraybuffer';
        connectTimer = setTimeout(() => peer.close(), HANDSHAKE_TIMEOUT_MS);
        peer.onopen = () => {
          clearTimeout(connectTimer);
          connectTimer = setTimeout(() => peer.close(), HELLO_TIMEOUT_MS);
          socketRef.current = peer;
          sentViewport.current = '';
        };
        peer.onmessage = ({ data }) => {
          if (disposed || socket !== peer) return;
          if (data instanceof ArrayBuffer) {
            const piece = assemble(data);
            if (!piece) return;
            const seq = Number(piece.seq);
            if (!Number.isSafeInteger(seq) || seq < 1 || seq > BROWSER_MAX_FRAME_SEQ) return;
            clearTimeout(connectTimer);
            failures = 0;
            if (drawing) queued = { seq, frame: piece.frame };
            else void draw(seq, piece.frame);
            return;
          }
          if (typeof data !== 'string') return;
          const event = decodeBrowserViewerMessage(data, sessionId);
          switch (event?.type) {
            case 'hello':
              clearTimeout(connectTimer);
              failures = 0;
              setBridgeId(event.bridgeId);
              setInstance(event.instance);
              setBacking(event.backing);
              setViewer(event.viewer);
              // A desktop-backed session sends no frames: it is live once the
              // Hub has answered, and the page shows in the desktop view.
              setStatus((current) => (current === 'live' || event.backing === 'desktop' ? 'live' : 'connecting'));
              // Viewers join at the default size: report ours straight away.
              sendViewport();
              return;
            case 'tab':
              setTab({ url: event.url, title: event.title, loading: event.loading, canGoBack: event.canGoBack, canGoForward: event.canGoForward });
              return;
            case 'control':
              setControl(event.control);
              return;
            case 'cursor':
              setCursor((current) => ({ x: event.x, y: event.y, kind: event.kind, clicks: (current?.clicks ?? 0) + Number(event.kind === 'click') }));
              return;
            case 'result':
              if (!event.ok) setNotice(browserErrorMessage(event.code));
              return;
            case 'ended':
              if (event.reason === 'bridge_offline') retry(OFFLINE_RETRY_MS, 'offline');
              else end(event.reason);
              return;
            default:
              return;
          }
        };
        peer.onclose = () => {
          if (disposed || socket !== peer) return;
          clearTimeout(connectTimer);
          retry(reconnectBackoffMs(failures++, RETRY_BACKOFF), 'reconnecting');
        };
      } catch (error) {
        if (disposed || signal.aborted) return;
        if (error instanceof BrowserApiError && error.status === 404) {
          end('not_found');
          return;
        }
        // A bridge that went away reads as bridge_offline until it re-announces.
        const offline = error instanceof BrowserApiError && error.code === 'bridge_offline';
        retry(offline ? OFFLINE_RETRY_MS : reconnectBackoffMs(failures++, RETRY_BACKOFF), offline ? 'offline' : 'reconnecting');
      }
    };
    void connect();

    return () => {
      disposed = true;
      clearTimeout(retryTimer);
      clearTimeout(connectTimer);
      abort.abort();
      detach();
    };
  }, [sessionId, canvas, send, sendViewport]);

  useEffect(() => {
    if (!notice) return;
    const timer = setTimeout(() => setNotice(''), NOTICE_MS);
    return () => clearTimeout(timer);
  }, [notice]);

  const [cursorShown, setCursorShown] = useState(false);
  useEffect(() => {
    if (!cursor) {
      setCursorShown(false);
      return;
    }
    setCursorShown(true);
    const timer = setTimeout(() => setCursorShown(false), CURSOR_IDLE_MS);
    return () => clearTimeout(timer);
  }, [cursor]);

  const sendInput = useCallback((events: StreamInputEvent[]) => {
    const socket = socketRef.current;
    if (control !== 'you' || socket?.readyState !== WebSocket.OPEN || !events.length) return;
    // Under back-pressure drop motion, never clicks or keys.
    const batch = socket.bufferedAmount < 64 * 1024 ? events : events.filter((event) => !isContinuousInput(event));
    if (batch.length) socket.send(browserMessages.input(batch));
  }, [control]);

  return {
    status,
    endedReason,
    tab,
    control,
    instance,
    bridgeId,
    backing,
    viewer,
    cursor: cursorShown ? cursor : undefined,
    frameSize,
    notice,
    dismissNotice: () => setNotice(''),
    sendInput,
    navigate: (url: string) => {
      setNotice('');
      return send(browserMessages.navigate(url));
    },
    history: (action: 'back' | 'forward' | 'reload') => {
      setNotice('');
      return send(browserMessages.history(action));
    },
    takeControl: () => send(browserMessages.control('take')),
    releaseControl: () => send(browserMessages.control('release')),
  };
}
