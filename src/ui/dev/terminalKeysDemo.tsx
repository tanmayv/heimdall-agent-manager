/**
 * DEV-ONLY touch key bar demo (REQ-KEYBAR device check), served at `terminal-keys-demo.html`.
 * ---------------------------------------------------------------------------
 * Lets the key bar be tried on a real phone or iPad through a Heimdall preview link, where the
 * full app cannot run without a Hub. Nothing here talks to the network, the vault or auth.
 *
 * - REAL: `TerminalKeyBar`, xterm (with FitAddon) laid out like a terminal pane, the
 *   `inputPreferences` slice (per-device key choices, external-keyboard setting) and the app's
 *   `--app-viewport-height` sync, so the bar rides above the iOS keyboard as it does in the app.
 * - STUBBED: the PTY. A tiny local line editor echoes what you type and shows every chunk of
 *   bytes the pane would send, escaped, so each key can be checked by eye. Typing
 *   `copy <text>` makes the stub PTY send an OSC 52 copy request for <text> (`copy` alone sends a
 *   two-line sample), handled by the panes' real OSC 52 code (osc52.ts + useOsc52Clipboard).
 *
 * URL presets:
 *   ?pane=agent       agent pane defaults (Shift+Tab on) instead of the shell pane
 *   ?touch=1          force the touch layout on a desktop browser
 *   ?appcursor=1      start in application-cursor mode (arrows send ESC O x)
 *   ?bracketed=1      start with bracketed paste on
 *
 * Build: `npx vite build --config vite.terminal-keys-demo.config.js` -> dist-terminal-keys-demo/.
 */
import { StrictMode, useCallback, useEffect, useRef, useState } from 'react';
import ReactDOM from 'react-dom/client';
import { Provider, useDispatch, useSelector } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';
import { Terminal } from '@xterm/xterm';
import { FitAddon } from '@xterm/addon-fit';
import inputPreferences, {
  externalKeyboardSet,
  inputPreferencesMiddleware,
  selectUseExternalKeyboard,
} from '../store/inputPreferencesSlice';
import { applyThemeToDocument } from '../store/themeSlice';
import { getTheme } from '../theme/registry';
import { installAppViewportHeightSync } from '../utils/appViewportHeight';
import TerminalKeyBar, { type TerminalKeyBarHandle, type TerminalModes } from '../components/shells/TerminalKeyBar';
import { TERMINAL_FONT_FAMILY } from '../components/shells/terminalFont';
import { OSC52_IDENT, createOsc52Handler } from '../components/shells/osc52';
import { useOsc52Clipboard } from '../components/shells/useOsc52Clipboard';
import '../styles.css';

const params = new URLSearchParams(window.location.search);
const paneKind = params.get('pane') === 'agent' ? 'agent' : 'shell';
const forceTouch = params.get('touch') === '1' ? true : undefined;

const store = configureStore({
  reducer: { inputPreferences },
  middleware: (getDefault) => getDefault().concat(inputPreferencesMiddleware),
});

/** Make control bytes visible: ESC -> ␛, CR -> ␍, other C0 -> ^X. */
export function visibleBytes(data: string): string {
  let out = '';
  for (const ch of data) {
    const code = ch.charCodeAt(0);
    if (code === 0x1b) out += '␛';
    else if (code === 0x0d) out += '␍';
    else if (code === 0x09) out += '⇥';
    else if (code === 0x7f) out += '^?';
    else if (code < 0x20) out += `^${String.fromCharCode(code + 0x40)}`;
    else out += ch;
  }
  return out;
}

function Demo() {
  const dispatch = useDispatch();
  const externalKeyboard = useSelector(selectUseExternalKeyboard);
  const containerRef = useRef<HTMLDivElement | null>(null);
  const termRef = useRef<Terminal | null>(null);
  const keyBarRef = useRef<TerminalKeyBarHandle | null>(null);
  const lineRef = useRef('');
  const modesRef = useRef<TerminalModes>({
    applicationCursor: params.get('appcursor') === '1',
    bracketedPaste: params.get('bracketed') === '1',
  });
  const [modes, setModes] = useState<TerminalModes>(modesRef.current);
  const [log, setLog] = useState<string[]>([]);
  const osc52 = useOsc52Clipboard('demo-osc52');
  const osc52CopyRef = useRef(osc52.copy);
  osc52CopyRef.current = osc52.copy;

  const prompt = useCallback(() => termRef.current?.write('\r\n\x1b[32mdemo\x1b[0m:\x1b[34m~\x1b[0m$ '), []);

  // The stub PTY: record the bytes, echo printable text, run a line on Enter.
  const send = useCallback((data: string) => {
    setLog((prev) => [visibleBytes(data), ...prev].slice(0, 40));
    const term = termRef.current;
    if (!term) return;
    if (data.startsWith('\x1b[200~')) {
      term.write(`\x1b[2m[bracketed paste]\x1b[0m ${data.slice(6, -6).replace(/\r/g, '⏎')}`);
      return;
    }
    if (data.startsWith('\x1b')) return; // keys like arrows: shown in the log only
    for (const ch of data) {
      if (ch === '\r') {
        const line = lineRef.current;
        lineRef.current = '';
        const copyMatch = /^copy(?:\s+(.*))?$/.exec(line);
        if (copyMatch) {
          const text = copyMatch[1] || 'copied from the demo PTY\nsecond line';
          const b64 = btoa(String.fromCharCode(...new TextEncoder().encode(text)));
          term.write(`\x1b]52;c;${b64}\x07\r\nsent OSC 52 copy (${Array.from(text).length} chars)`);
        } else if (line) term.write(`\r\nyou typed: ${line}`);
        prompt();
      } else if (ch === '\x7f') {
        if (lineRef.current) {
          lineRef.current = lineRef.current.slice(0, -1);
          term.write('\b \b');
        }
      } else if (ch >= ' ') {
        lineRef.current += ch;
        term.write(ch);
      }
    }
  }, [prompt]);

  useEffect(() => {
    const theme = getTheme(undefined);
    const term = new Terminal({
      fontFamily: TERMINAL_FONT_FAMILY,
      fontSize: 13,
      theme: theme.terminal,
      cursorBlink: true,
    });
    const fit = new FitAddon();
    term.loadAddon(fit);
    term.open(containerRef.current!);
    termRef.current = term;
    term.write('Touch key bar demo. Tap the keys below; the log shows the exact bytes sent.\r\n');
    term.write('\x1b[2mCtrl: tap = next key only, double-tap = lock. Hold an arrow to repeat.\x1b[0m\r\n');
    term.write('\x1b[2mType "copy hello" + Enter: the PTY asks to copy "hello" to your clipboard (OSC 52).\x1b[0m');
    prompt();
    const data = term.onData((d) => send(keyBarRef.current?.transformInput(d) ?? d));
    const osc = term.parser.registerOscHandler(OSC52_IDENT, createOsc52Handler({ onCopy: (t) => osc52CopyRef.current(t) }));
    const refit = () => { try { fit.fit(); } catch { /* not laid out yet */ } };
    const observer = new ResizeObserver(refit);
    observer.observe(containerRef.current!);
    refit();
    return () => { observer.disconnect(); data.dispose(); osc.dispose(); term.dispose(); termRef.current = null; };
  }, [prompt, send]);

  const toggleMode = (key: keyof TerminalModes) => {
    modesRef.current = { ...modesRef.current, [key]: !modesRef.current[key] };
    setModes(modesRef.current);
  };

  const chip = (on: boolean) =>
    `rounded-pill border px-2 py-0.5 ${on ? 'border-accent bg-accent-soft text-accent' : 'border-strong text-muted'}`;

  return (
    <div className="flex flex-col bg-canvas text-primary" style={{ height: 'var(--app-viewport-height)' }}>
      <header className="flex shrink-0 flex-wrap items-center gap-1.5 border-b border-subtle bg-surface-raised px-2 py-1.5 text-[11px]">
        <span className="mr-1 font-semibold">{paneKind === 'agent' ? 'Agent pane' : 'Shell pane'}</span>
        <button type="button" data-debug-id="demo-appcursor" className={chip(modes.applicationCursor)} onClick={() => toggleMode('applicationCursor')}>app-cursor</button>
        <button type="button" data-debug-id="demo-bracketed" className={chip(modes.bracketedPaste)} onClick={() => toggleMode('bracketedPaste')}>bracketed paste</button>
        <button type="button" data-debug-id="demo-external-keyboard" className={chip(externalKeyboard)} onClick={() => dispatch(externalKeyboardSet(!externalKeyboard))}>external keyboard</button>
        <a className="ml-auto text-accent" href={`?pane=${paneKind === 'agent' ? 'shell' : 'agent'}${forceTouch ? '&touch=1' : ''}`}>
          switch to {paneKind === 'agent' ? 'shell' : 'agent'}
        </a>
      </header>
      <div className="relative flex min-h-0 flex-1 flex-col">
        <div
          ref={containerRef}
          data-debug-id="demo-terminal"
          onClick={() => termRef.current?.focus()}
          className="min-h-0 flex-1 overflow-hidden p-2"
          style={{ backgroundColor: getTheme(undefined).terminal.background }}
        />
        <ol data-debug-id="demo-log" aria-label="Bytes sent" className="h-[4.5rem] shrink-0 overflow-y-auto border-t border-subtle bg-surface px-2 py-1 font-mono text-[11px] text-muted">
          {log.length === 0 ? <li>bytes sent appear here</li> : log.map((entry, i) => (
            <li key={log.length - i} className={i === 0 ? 'text-primary' : undefined}>{entry}</li>
          ))}
        </ol>
        <TerminalKeyBar
          ref={keyBarRef}
          paneKind={paneKind}
          onInput={send}
          getTerminalModes={() => modesRef.current}
          isTouchDevice={forceTouch}
          debugId="demo-key-bar"
        />
        {osc52.prompt}
      </div>
    </div>
  );
}

applyThemeToDocument(getTheme(undefined).id);
installAppViewportHeightSync(window);
ReactDOM.createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <Provider store={store}>
      <Demo />
    </Provider>
  </StrictMode>,
);
