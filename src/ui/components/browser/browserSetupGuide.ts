// Per-OS steps for enabling the shared browser on a bridge, shown when opening
// or switching a session fails with browser_unavailable. Kept in step with
// docs/shared-browser.md ("Enabling the shared browser").

export type BridgeOs = 'linux' | 'macos' | 'windows';

/** Tab order in the setup card. */
export const BRIDGE_OS_ORDER: readonly BridgeOs[] = ['linux', 'macos', 'windows'];

export const BRIDGE_OS_LABELS: Readonly<Record<BridgeOs, string>> = {
  linux: 'Linux',
  macos: 'macOS',
  windows: 'Windows',
};

/** The command that restarts the bridge service so it rereads config.toml. */
export const BRIDGE_RESTART_COMMAND = 'ham-bridge service restart';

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

export type BrowserInstallOption = {
  /** What the command is for, e.g. "Debian or Ubuntu". */
  label: string;
  command: string;
};

export type BrowserSetupGuide = {
  os: BridgeOs;
  label: string;
  /** Ways to install a Chromium-based browser the bridge can find. */
  install: BrowserInstallOption[];
  /** When the browser is installed but not found: the path to put in browser_binary. */
  browserBinary: string;
  /** config.toml of a bridge installed as a service (`<service>` is its name). */
  serviceConfigPath: string;
  /** config.toml of a bridge run by hand. */
  manualConfigPath: string;
  /** The exact TOML to add to config.toml. */
  configSnippet: string;
  restartCommand: string;
  /** Checks for when a browser is installed and the bridge still refuses. */
  troubleshooting: string[];
};

/** The TOML that points the bridge at a browser binary (always forward slashes). */
export function browserBinarySnippet(path: string): string {
  return `[bridge]\nbrowser_binary = "${path.replace(/\\/g, '/').replace(/"/g, '\\"')}"`;
}

const TROUBLESHOOTING: readonly string[] = [
  'Check the bridge log for lines starting with "bridge browser:". They name the problem: a browser_binary path that does not exist, no Chromium found, or a profile directory that cannot be used.',
  'If the log says the browser port belongs to another browser profile, another Chromium is using the port. Set a free port with browser_cdp_port under [bridge] in the same config.toml, then restart the bridge.',
];

const DESKTOP_TROUBLESHOOTING =
  'Desktop view pages are shown by the Heimdall desktop app, so it must be running on the bridge\'s computer.';

const GUIDES: Readonly<Record<BridgeOs, Omit<BrowserSetupGuide, 'os' | 'label' | 'configSnippet' | 'restartCommand' | 'troubleshooting'>>> = {
  linux: {
    install: [
      { label: 'Debian or Ubuntu', command: 'sudo apt install chromium' },
      { label: 'Fedora', command: 'sudo dnf install chromium' },
      { label: 'NixOS', command: 'nix profile install nixpkgs#chromium' },
      { label: 'Playwright (installs to ~/.cache/ms-playwright)', command: 'npx playwright install chromium' },
    ],
    browserBinary: '/path/to/chromium',
    serviceConfigPath: '~/.config/heimdall/bridges/<service>/config.toml',
    manualConfigPath: '~/.config/heimdall/config.toml',
  },
  macos: {
    install: [
      { label: 'Google Chrome (Homebrew)', command: 'brew install --cask google-chrome' },
      { label: 'Chromium (Homebrew)', command: 'brew install --cask chromium' },
    ],
    browserBinary: '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    serviceConfigPath: '~/.config/heimdall/bridges/<service>/config.toml',
    manualConfigPath: '~/.config/heimdall/config.toml',
  },
  windows: {
    install: [
      { label: 'Google Chrome (winget)', command: 'winget install Google.Chrome' },
      { label: 'Microsoft Edge (winget)', command: 'winget install Microsoft.Edge' },
    ],
    browserBinary: 'C:/Program Files/Google/Chrome/Application/chrome.exe',
    serviceConfigPath: '%APPDATA%\\heimdall\\bridges\\<service>\\config.toml',
    manualConfigPath: '%APPDATA%\\heimdall\\config.toml',
  },
};

/**
 * The setup steps for one OS. `desktop` adds the desktop-app check for a
 * desktop-backed session.
 */
export function browserSetupGuide(os: BridgeOs, options: { desktop?: boolean } = {}): BrowserSetupGuide {
  const guide = GUIDES[os];
  return {
    ...guide,
    install: guide.install.map((option) => ({ ...option })),
    os,
    label: BRIDGE_OS_LABELS[os],
    configSnippet: browserBinarySnippet(guide.browserBinary),
    restartCommand: BRIDGE_RESTART_COMMAND,
    troubleshooting: options.desktop ? [...TROUBLESHOOTING, DESKTOP_TROUBLESHOOTING] : [...TROUBLESHOOTING],
  };
}
