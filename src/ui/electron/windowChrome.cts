// REQ-MAC-CHROME-1: on macOS the main window hides the gray native title bar
// and keeps the native traffic lights, centered in the renderer's 48px top
// chrome row (shellChrome.ts TOP_CHROME_HEIGHT). Windows uses its standard
// native title bar and OS-sized caption buttons. The window frame stays, so
// resize edges, shadow, the Window menu and Cmd-W/M are unchanged.
//
// REQ-LINUX-CHROME-1: on Linux the main window hides the native title bar and
// menu bar too. Electron draws minimize/maximize/close as a Window Controls
// Overlay over the right end of the same 48px row (the renderer's existing
// `win-overlay` style reserves room for it and makes the row draggable). The
// overlay background is transparent so the app's header shows through, and the
// icons use one mid-grey that stays legible on the light and dark themes
// (about 3:1 on the light background). The application menu stays reachable
// with Alt; its accelerators keep working.
//
// HEIMDALL_NATIVE_TITLE_BAR=1 restores the native title bar. It is a diagnostic
// kill switch, so the separate web-contents/window misalignment can be
// reproduced with and without the hidden title bar.

const MAC_HIDDEN_STYLE = 'mac-hidden';
const OVERLAY_STYLE = 'win-overlay';
const CHROME_ARG_PREFIX = '--heimdall-window-chrome=';
// 12-14px buttons centered on y=24 of the 48px row.
const MAC_TRAFFIC_LIGHT_POSITION = { x: 16, y: 17 };
// Transparent background; icon colour shared by the light and dark themes.
const LINUX_TITLE_BAR_OVERLAY = { height: 48, color: '#00000000', symbolColor: '#8a90a2' };

function windowChromeStyle(platform: string, env: Record<string, string | undefined>): string {
  if (String(env.HEIMDALL_NATIVE_TITLE_BAR || '').trim() === '1') return 'native';
  if (platform === 'darwin') return MAC_HIDDEN_STYLE;
  if (platform === 'linux') return OVERLAY_STYLE;
  return 'native';
}

function windowChromeOptions(platform: string, env: Record<string, string | undefined>): Record<string, unknown> {
  const style = windowChromeStyle(platform, env);
  if (style === OVERLAY_STYLE) {
    return { titleBarStyle: 'hidden', titleBarOverlay: { ...LINUX_TITLE_BAR_OVERLAY }, autoHideMenuBar: true };
  }
  if (style !== MAC_HIDDEN_STYLE) return {};
  return { titleBarStyle: 'hidden', trafficLightPosition: { ...MAC_TRAFFIC_LIGHT_POSITION } };
}

// Passed to the preload through webPreferences.additionalArguments (the
// sandboxed preload cannot require this module, so it matches the literal
// flag). Absent with the native title bar, so the renderer keeps its layout.
function windowChromeArgs(platform: string, env: Record<string, string | undefined>): string[] {
  const style = windowChromeStyle(platform, env);
  return style === 'native' ? [] : [`${CHROME_ARG_PREFIX}${style}`];
}

export = {
  CHROME_STATE_CHANNEL: 'heimdall-window:chrome-state',
  windowChromeStyle,
  windowChromeOptions,
  windowChromeArgs,
};
