const { contextBridge, ipcRenderer } = require('electron');

// REQ-MAC-CHROME-1: read-only window chrome state. The sandboxed preload cannot
// require windowChrome.cts, so the flag and channel are matched literally.
const windowChromeStyle = process.argv.includes('--heimdall-window-chrome=mac-hidden') ? 'mac-hidden'
  : process.argv.includes('--heimdall-window-chrome=win-overlay') ? 'win-overlay' : 'native';
let windowFullscreen = false;
const windowChromeListeners = new Set<(state: { fullscreen: boolean }) => void>();
ipcRenderer.on('heimdall-window:chrome-state', (_event: any, payload: any) => {
  windowFullscreen = Boolean(payload?.fullscreen);
  for (const callback of windowChromeListeners) callback({ fullscreen: windowFullscreen });
});

contextBridge.exposeInMainWorld('odinApi', {
  desktopUpdates: {
    schemaVersion: 1,
    getState: () => ipcRenderer.invoke('heimdall-updates:get-state'),
    check: () => ipcRenderer.invoke('heimdall-updates:check'),
    retry: () => ipcRenderer.invoke('heimdall-updates:retry'),
    restartAndInstall: () => ipcRenderer.invoke('heimdall-updates:restart'),
    onState: (callback: (state: any) => void) => {
      const listener = (_event: any, payload: any) => callback(payload);
      ipcRenderer.on('heimdall-updates:state', listener);
      return () => ipcRenderer.removeListener('heimdall-updates:state', listener);
    },
    // Fixed internal preparation handshake; no caller-supplied channels or paths.
    onPrepare: (callback: (request: any) => void) => {
      const listener = (_event: any, payload: any) => callback(payload);
      ipcRenderer.on('heimdall-updates:prepare', listener);
      return () => ipcRenderer.removeListener('heimdall-updates:prepare', listener);
    },
    onRelease: (callback: (request: any) => void) => {
      const listener = (_event: any, payload: any) => callback(payload);
      ipcRenderer.on('heimdall-updates:release', listener);
      return () => ipcRenderer.removeListener('heimdall-updates:release', listener);
    },
    preparationResult: (result: { epoch: number; ready: boolean }) => ipcRenderer.invoke('heimdall-updates:preparation-result', result),
  },
  windowChrome: {
    style: windowChromeStyle,
    getState: () => ({ fullscreen: windowFullscreen }),
    onStateChange: (callback: (state: { fullscreen: boolean }) => void) => {
      windowChromeListeners.add(callback);
      return () => { windowChromeListeners.delete(callback); };
    },
  },
  notifications: {
    supported: process.argv.includes('--heimdall-native-notifications'),
    show: (plan: { title: string; body: string; tag: string; route: string }) =>
      ipcRenderer.invoke('heimdall-notifications:show', plan),
  },
  // Desktop webview browser tabs, by shared-browser session id. The main
  // process re-checks the sender origin (bridgeHandler) and validates input.
  browserViews: {
    schemaVersion: 1,
    create: (sessionId: string, url?: string) => ipcRenderer.invoke('heimdall-browser-view:create', sessionId, url || ''),
    setBounds: (sessionId: string, bounds: { x: number; y: number; width: number; height: number }, visible = true) =>
      ipcRenderer.invoke('heimdall-browser-view:set-bounds', sessionId, bounds, visible),
    destroy: (sessionId: string) => ipcRenderer.invoke('heimdall-browser-view:destroy', sessionId),
    relay: () => ipcRenderer.invoke('heimdall-browser-view:relay'),
    // Bridges running on this machine, by id; registering the relay with one;
    // a view bound to a desktop-backed session on it; and the renderer's view
    // of that session (Hub viewer id, agent cursor) for the native view.
    localBridges: () => ipcRenderer.invoke('heimdall-browser-view:local-bridges'),
    connectBridge: (bridgeId: string) => ipcRenderer.invoke('heimdall-browser-view:connect-bridge', bridgeId),
    attach: (sessionId: string, bridgeId: string, url?: string) => ipcRenderer.invoke('heimdall-browser-view:attach', sessionId, bridgeId, url || ''),
    update: (sessionId: string, update: { viewer?: string; cursor?: any }) => ipcRenderer.invoke('heimdall-browser-view:update', sessionId, update),
    // A view (or its sign-in popup) gained or lost focus: control follows it.
    onFocus: (callback: (event: { sessionId: string; focused: boolean }) => void) => {
      const listener = (_event: any, payload: any) => {
        if (typeof payload?.sessionId === 'string' && typeof payload?.focused === 'boolean') {
          callback({ sessionId: payload.sessionId, focused: payload.focused });
        }
      };
      ipcRenderer.on('heimdall-browser-view:focus', listener);
      return () => ipcRenderer.removeListener('heimdall-browser-view:focus', listener);
    },
  },
  pickDirectory: () => ipcRenderer.invoke('odin-api:pick-directory'),
  daemonUrl: process.env.HEIMDALL_DAEMON_URL || '',
  hubApiBaseUrl: process.env.HEIMDALL_HUB_API_URL || process.env.HEIMDALL_HUB_URL || '',
  // REQ-OIDC-DESKTOP-1: the desktop UI uses the Hub's HttpOnly OIDC session
  // cookie. No Hub user token/HUT storage or Authorization-header bridge is
  // exposed to the renderer.
  openExternal: (url: string) => ipcRenderer.invoke('heimdall-api:open-external', url),
  // REQ-ENR-9/10: Settings > Bridges. Every call is re-checked in the main
  // process (sender origin, F25); the renderer gets status and progress only.
  bridgeManager: {
    getConfig: () => ipcRenderer.invoke('heimdall-bridge:get-config'),
    setHubUrl: (hubUrl: string) => ipcRenderer.invoke('heimdall-bridge:set-hub-url', hubUrl),
    getStatus: (target?: any) => ipcRenderer.invoke('heimdall-bridge:get-status', target || {}),
    list: () => ipcRenderer.invoke('heimdall-bridge:list'),
    run: (kind: string, target?: any, options?: any) => ipcRenderer.invoke('heimdall-bridge:run', kind, target || {}, options || {}),
    cancel: () => ipcRenderer.invoke('heimdall-bridge:cancel'),
    openLog: (logPath: string) => ipcRenderer.invoke('heimdall-bridge:open-log', logPath),
    onEvent: (callback: (event: any) => void) => {
      const listener = (_event: any, payload: any) => callback(payload);
      ipcRenderer.on('heimdall-bridge:event', listener);
      return () => ipcRenderer.removeListener('heimdall-bridge:event', listener);
    },
  },
});
