// Per-OS steps for enabling the shared browser on a bridge, and the pure
// helpers behind the per-bridge "Browser executable path" setting
// (GET/PUT /api/v1/bridges/{id}/browser). The person only installs a
// Chromium-based browser and finds its path; the path is saved in the UI
// (Settings -> Bridges, or the Browser tab's setup card), never by editing
// config.toml. Kept in step with docs/shared-browser.md
// ("Enabling the shared browser"). No DOM or fetch here, so tests run in Node.

export type BridgeOs = 'linux' | 'macos' | 'windows';

/** Tab order in the setup card. */
export const BRIDGE_OS_ORDER: readonly BridgeOs[] = ['linux', 'macos', 'windows'];

export const BRIDGE_OS_LABELS: Readonly<Record<BridgeOs, string>> = {
  linux: 'Linux',
  macos: 'macOS',
  windows: 'Windows',
};

/**
 * A bridge's OS as the Hub reports it (the bridge's ODIN_OS at enrollment:
 * "Linux", "Darwin", "Windows"), or a looser spelling. Absent or unknown
 * values (an older Hub, a bridge that never reported one) give `fallback`.
 */
export function normalizeBridgeOs(value: unknown, fallback: BridgeOs = 'linux'): BridgeOs {
  const os = typeof value === 'string' ? value.trim().toLowerCase() : '';
  if (/^(darwin|mac|osx)/.test(os)) return 'macos';
  if (/^win/.test(os)) return 'windows';
  if (/^linux/.test(os)) return 'linux';
  return fallback;
}

export type BrowserSetupOption = {
  /** What the command or path is for, e.g. "Debian or Ubuntu". */
  label: string;
  /** A command to run, or a path to copy. */
  command: string;
};

export type BrowserSetupGuide = {
  os: BridgeOs;
  label: string;
  /** Ways to install a Chromium-based browser. */
  install: BrowserSetupOption[];
  /** Commands that print the executable path, and the usual install locations. */
  findPath: BrowserSetupOption[];
  /** One sentence on finding the path without a terminal. */
  findPathTip: string;
  /** Example path for the "Browser executable path" field. */
  pathPlaceholder: string;
  /** Checks for when a browser is installed and the bridge still refuses. */
  troubleshooting: string[];
};

const TROUBLESHOOTING: readonly string[] = [
  'Check the bridge log for lines starting with "bridge browser:". They name the problem: a browser path that does not exist, no Chromium found, or a profile directory that cannot be used.',
  'If the log says the browser port belongs to another browser profile, another Chromium is using the port. Set a free port with browser_cdp_port under [bridge] in the bridge\'s config.toml, then restart the bridge.',
];

const DESKTOP_TROUBLESHOOTING =
  'Desktop view pages are shown by the Heimdall desktop app, so it must be running on the bridge\'s computer.';

const GUIDES: Readonly<Record<BridgeOs, Omit<BrowserSetupGuide, 'os' | 'label' | 'troubleshooting'>>> = {
  linux: {
    install: [
      { label: 'Debian or Ubuntu', command: 'sudo apt install chromium' },
      { label: 'Fedora', command: 'sudo dnf install chromium' },
      { label: 'NixOS', command: 'nix profile install nixpkgs#chromium' },
      { label: 'Playwright (installs to ~/.cache/ms-playwright)', command: 'npx playwright install chromium' },
    ],
    findPath: [
      { label: 'Print the path of an installed browser', command: 'which chromium || which chromium-browser || which google-chrome' },
      { label: 'Playwright\'s Chromium', command: 'ls ~/.cache/ms-playwright/chromium-*/chrome-linux*/chrome' },
    ],
    findPathTip: 'Paste the full path the command prints, for example /usr/bin/chromium.',
    pathPlaceholder: '/usr/bin/chromium',
  },
  macos: {
    install: [
      { label: 'Google Chrome (Homebrew)', command: 'brew install --cask google-chrome' },
      { label: 'Chromium (Homebrew)', command: 'brew install --cask chromium' },
    ],
    findPath: [
      { label: 'Google Chrome', command: '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' },
      { label: 'Chromium', command: '/Applications/Chromium.app/Contents/MacOS/Chromium' },
    ],
    findPathTip: 'The executable is inside the app bundle: in Finder, right-click the app, choose Show Package Contents, and open Contents/MacOS.',
    pathPlaceholder: '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
  },
  windows: {
    install: [
      { label: 'Google Chrome (winget)', command: 'winget install Google.Chrome' },
      { label: 'Microsoft Edge (winget)', command: 'winget install Microsoft.Edge' },
    ],
    findPath: [
      { label: 'Google Chrome', command: 'C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe' },
      { label: 'Microsoft Edge', command: 'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe' },
      { label: 'Print the path from Command Prompt', command: 'where chrome' },
    ],
    findPathTip: 'Or right-click the browser\'s shortcut, choose Properties, and copy the Target field.',
    pathPlaceholder: 'C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe',
  },
};

/**
 * The setup steps for one OS. `desktop` adds the desktop-app check for a
 * desktop-backed session. Always a fresh copy.
 */
export function browserSetupGuide(os: BridgeOs, options: { desktop?: boolean } = {}): BrowserSetupGuide {
  const guide = GUIDES[os];
  return {
    ...guide,
    install: guide.install.map((option) => ({ ...option })),
    findPath: guide.findPath.map((option) => ({ ...option })),
    os,
    label: BRIDGE_OS_LABELS[os],
    troubleshooting: options.desktop ? [...TROUBLESHOOTING, DESKTOP_TROUBLESHOOTING] : [...TROUBLESHOOTING],
  };
}

/**
 * The path as typed or pasted: trimmed, without the double quotes Windows'
 * "Copy as path" and a shortcut's Target field put around it.
 */
export function cleanBrowserPath(value: string): string {
  const trimmed = value.trim();
  return /^".*"$/.test(trimmed) ? trimmed.slice(1, -1).trim() : trimmed;
}

// ---- Per-bridge browser setting (GET/PUT /api/v1/bridges/{id}/browser) -----

export type BrowserBinarySource = 'configured' | 'auto' | 'none';

export type BridgeBrowserConfig = {
  /** The bridge accepted the request (a PUT that it refused carries `error`). */
  ok: boolean;
  error: string;
  /** The saved browser_binary; empty when the bridge auto-detects. */
  configuredBinary: string;
  /** The browser the bridge will start; empty when none was found. */
  resolvedBinary: string;
  available: boolean;
  source: BrowserBinarySource;
  /** Why no browser is available, in the bridge's words. */
  problem: string;
};

/**
 * The bridge's browser setting from a GET or PUT reply (`{data: ...}` or the
 * bare payload). Throws when the reply is not that shape, e.g. a bridge too
 * old to report it.
 */
export function parseBridgeBrowserConfig(reply: unknown): BridgeBrowserConfig {
  const data = ((reply as { data?: unknown })?.data ?? reply) as Record<string, unknown> | undefined;
  if (!data || typeof data !== 'object' || typeof data.available !== 'boolean'
    || typeof data.configured_binary !== 'string' || typeof data.resolved_binary !== 'string') {
    throw new Error('The bridge did not report its browser setting.');
  }
  const source = data.source === 'configured' || data.source === 'auto' ? data.source : 'none';
  return {
    ok: data.ok !== false,
    error: typeof data.error === 'string' ? data.error : '',
    configuredBinary: data.configured_binary,
    resolvedBinary: data.resolved_binary,
    available: data.available,
    source,
    problem: typeof data.problem === 'string' ? data.problem : '',
  };
}

export type BridgeBrowserTone = 'neutral' | 'success' | 'warning' | 'danger';

export type BridgeBrowserStatus = {
  /** The pill word. */
  word: 'Ready' | 'Not found' | 'Offline' | 'Unavailable' | 'Loading';
  tone: BridgeBrowserTone;
  /** The status in a sentence; never only a colour. */
  text: string;
};

/** The pill and sentence for a bridge's browser setting. */
export function bridgeBrowserStatus(input: { online: boolean; config?: BridgeBrowserConfig; loadError?: string }): BridgeBrowserStatus {
  const { online, config, loadError } = input;
  if (!online) return { word: 'Offline', tone: 'neutral', text: 'Connect this bridge to view or change its browser.' };
  if (!config) {
    return loadError
      ? { word: 'Unavailable', tone: 'danger', text: loadError }
      : { word: 'Loading', tone: 'neutral', text: 'Checking the bridge\'s browser.' };
  }
  if (config.available) {
    return {
      word: 'Ready',
      tone: 'success',
      text: config.source === 'configured' ? 'Uses the browser at the saved path.' : 'Uses a browser the bridge found on its own.',
    };
  }
  return {
    word: 'Not found',
    tone: 'warning',
    text: config.problem || 'The bridge found no Chromium-based browser. Install one or enter its path below.',
  };
}

/** The bridge refused the path (HTTP 400): its own message is the field error. */
export const BRIDGE_BROWSER_REJECTED_STATUS = 400;

/** Statuses a bridge that is offline, or too old for this setting, answers with. */
const UNREACHABLE_STATUSES = new Set([404, 409, 501, 503, 504]);

/**
 * The sentence for a failed load or save. `status` and `message` come from
 * the Hub's error (ApiError). An offline bridge or one without the setting
 * gets the update hint instead of a raw code.
 */
export function bridgeBrowserErrorText(error: { status?: number; message?: string } | undefined, fallback: string): string {
  const message = typeof error?.message === 'string' ? error.message.trim() : '';
  if (error?.status === BRIDGE_BROWSER_REJECTED_STATUS && message) return message;
  if (error?.status !== undefined && UNREACHABLE_STATUSES.has(error.status)) {
    return 'The bridge did not answer. It may be offline, or need an update before its browser can be set here.';
  }
  return message || fallback;
}

/** What a successful save means for the next page, in words. */
export function bridgeBrowserSavedText(config: BridgeBrowserConfig): { tone: 'success' | 'warning'; text: string } {
  if (!config.available) {
    return { tone: 'warning', text: `Saved, but the bridge has no browser to start yet. ${config.problem || 'Check the path and try again.'}` };
  }
  const which = config.resolvedBinary ? ` ${config.resolvedBinary}` : ' the browser';
  return config.source === 'configured'
    ? { tone: 'success', text: `Saved. The bridge starts${which} for the next page.` }
    : { tone: 'success', text: `Saved. The bridge finds its browser on its own and starts${which} for the next page.` };
}
