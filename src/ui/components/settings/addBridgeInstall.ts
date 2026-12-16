// Settings › Bridges "Add a bridge": the one-line installer for another machine.
// The commands are the verified installers in scripts/install.sh and
// scripts/install.ps1 (docs/specs/bridge-installer-contract.md); the bridge must
// enroll against the Hub API, which on Ninjy cloud is not the UI's origin.

declare const __HEIMDALL_DEV_HUB_URL__: string | undefined;

/** Ninjy cloud: the web UI's origin and the Hub API the bridges enroll against
 *  (the same pair src/ui/electron/desktopConfig.cts uses). */
export const CLOUD_UI_ORIGIN = 'https://web.ninjy.ai';
export const CLOUD_HUB_URL = 'https://hub.brolabs.ai';

export const DESKTOP_DOWNLOAD_URL = 'https://www.ninjy.ai/download';

export type InstallPlatform = 'unix' | 'windows';

function origin(value: string): string {
  try {
    const url = new URL(value);
    return url.protocol === 'http:' || url.protocol === 'https:' ? url.origin : '';
  } catch {
    return '';
  }
}

/**
 * The Hub URL a new bridge enrolls against: a configured one (desktop app or local
 * dev hub) wins; on Ninjy cloud the Hub API; otherwise (self-hosted, one origin
 * for UI and API) the page's own origin.
 */
export function resolveBridgeHubUrl({ configured = '', pageOrigin = '' }: { configured?: string; pageOrigin?: string } = {}): string {
  const fromConfig = origin(configured);
  if (fromConfig) return fromConfig;
  const page = origin(pageOrigin);
  if (page === CLOUD_UI_ORIGIN) return CLOUD_HUB_URL;
  return page;
}

/** The dev hub URL injected by Vite in local development, else ''. */
export function devHubUrl(): string {
  return typeof __HEIMDALL_DEV_HUB_URL__ !== 'undefined' ? String(__HEIMDALL_DEV_HUB_URL__ || '') : '';
}

/** PowerShell single-quoted literal: a quote is doubled. */
function psQuote(value: string): string {
  return `'${value.replace(/'/g, "''")}'`;
}

/** POSIX single-quoted literal. */
function shQuote(value: string): string {
  return /^[A-Za-z0-9:/._-]+$/.test(value) ? value : `'${value.replace(/'/g, `'\\''`)}'`;
}

export function installCommand(platform: InstallPlatform, hubUrl: string): string {
  if (platform === 'windows') return `$env:HEIMDALL_HUB = ${psQuote(hubUrl)}; irm https://install.ninjy.ai/ps1 | iex`;
  return `curl -fsSL https://install.ninjy.ai | bash -s -- --hub ${shQuote(hubUrl)}`;
}

/** The tab to open first: the visitor's own platform when it is recognisable. */
export function defaultInstallPlatform(userAgent = ''): InstallPlatform {
  return /windows/i.test(userAgent) ? 'windows' : 'unix';
}
