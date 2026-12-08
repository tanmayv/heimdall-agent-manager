// Browser tab control follows focus (docs/shared-browser.md, "Control"):
// focusing the page area takes control, and focus leaving the tab releases it
// so the agent can continue. Hover never takes. The Hub's rules still decide:
// a person's take preempts the agent, an agent never preempts a person, and
// only the holder releases.
import { useEffect, useLayoutEffect, useRef, type FocusEvent, type PointerEvent, type RefObject } from 'react';
import type { DesktopBrowserHost } from './desktopBrowserHost.ts';

/** How long focus may be away before control is released: a click on the tab's own toolbar or a quick refocus does not flap. */
export const FOCUS_RELEASE_MS = 300;

export interface FocusControlOptions {
  /** The whole Browser tab: focus anywhere in it (toolbar, URL bar) keeps control. */
  root: RefObject<HTMLElement | null>;
  sessionId: string;
  live: boolean;
  /** The Hub reports that this viewer holds control. */
  youControl: boolean;
  /** Who the Hub says holds control; any change lets a later focus take again. */
  control?: string;
  /** Sends a take; `keyboard` is true unless a touch caused it (no on-screen keyboard then). */
  take: (keyboard: boolean) => void;
  /** Gives control back. Called only while this viewer holds it. */
  release: () => void;
  /** The desktop app's host when this tab shows its page in a native view, else null. */
  nativeHost: DesktopBrowserHost | null;
}

/**
 * Focus-driven control for one Browser tab. Returns the handlers for the page
 * area (`onPageFocus`, `onPagePointerDown`), the tab root (`onRootBlur`) and
 * the indicator's manual take (`noteTake`).
 * For a desktop tab the native view's focus and blur arrive from the app's
 * main process; the window losing focus and the tab unmounting also release.
 */
export function useFocusControl(options: FocusControlOptions) {
  const latest = useRef(options);
  latest.current = options;
  const timer = useRef<ReturnType<typeof setTimeout>>(undefined);
  const nativeFocused = useRef(false);
  // One take or release per control state: repeated focus events (pointer
  // down, then focus, then the keyboard field) send a single take.
  const sent = useRef<'take' | 'release' | undefined>(undefined);
  const touch = useRef(false);

  // A take that never came back as `you` (the socket reconnected, the Hub
  // reported someone else) must not swallow the next focus.
  useEffect(() => { sent.current = undefined; }, [options.youControl, options.live, options.control]);

  const cancelRelease = () => {
    clearTimeout(timer.current);
    timer.current = undefined;
  };

  const focusInside = (): boolean => {
    if (nativeFocused.current) return true;
    const node = latest.current.root.current;
    const doc = node?.ownerDocument;
    return Boolean(node && doc && doc.hasFocus() && node.contains(doc.activeElement));
  };

  const releaseNow = () => {
    cancelRelease();
    const { youControl, release } = latest.current;
    if (!youControl || sent.current === 'release') return;
    sent.current = 'release';
    release();
  };

  const scheduleRelease = () => {
    cancelRelease();
    // A take the Hub did not grant may be retried on the next focus.
    if (sent.current === 'take' && !latest.current.youControl) sent.current = undefined;
    timer.current = setTimeout(() => {
      timer.current = undefined;
      if (!focusInside()) releaseNow();
    }, FOCUS_RELEASE_MS);
  };

  const requestTake = (keyboard: boolean) => {
    cancelRelease();
    const { live, youControl, take } = latest.current;
    if (!live || youControl || sent.current === 'take') return;
    sent.current = 'take';
    take(keyboard);
  };

  // The app window losing focus releases (unless the page's native view took
  // the focus, which the main process reports right after).
  useEffect(() => {
    if (typeof window === 'undefined') return;
    const blur = () => scheduleRelease();
    window.addEventListener('blur', blur);
    return () => window.removeEventListener('blur', blur);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  // A desktop tab's page is a native view: its focus and blur come from the
  // main process, by session.
  const { nativeHost, sessionId } = options;
  useEffect(() => {
    nativeFocused.current = false;
    const subscribe = nativeHost?.onFocus;
    if (!subscribe) return;
    const unsubscribe = subscribe((event) => {
      if (event.sessionId !== sessionId) return;
      nativeFocused.current = event.focused;
      if (event.focused) requestTake(true);
      else scheduleRelease();
    });
    return () => {
      nativeFocused.current = false;
      unsubscribe?.();
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [nativeHost, sessionId]);

  // Leaving the tab (closed, another tab or pane shown) releases at once. A
  // layout cleanup runs before the viewer socket closes, so the release is sent.
  useLayoutEffect(() => () => releaseNow(), // eslint-disable-line react-hooks/exhaustive-deps
    []);

  return {
    /** A take sent by hand (the indicator): focus right after it sends no second one. */
    noteTake: () => {
      cancelRelease();
      sent.current = 'take';
    },
    onPagePointerDown: (event: PointerEvent<HTMLElement>) => {
      touch.current = event.pointerType === 'touch';
      requestTake(!touch.current);
    },
    onPageFocus: (_event: FocusEvent<HTMLElement>) => {
      const keyboard = !touch.current;
      touch.current = false;
      requestTake(keyboard);
    },
    onRootBlur: (event: FocusEvent<HTMLElement>) => {
      const next = event.relatedTarget as Node | null;
      if (next && event.currentTarget.contains(next)) return;
      scheduleRelease();
    },
  };
}
