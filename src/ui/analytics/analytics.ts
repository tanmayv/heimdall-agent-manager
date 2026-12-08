// Product analytics (PostHog) for the Ninjy app — web (web.ninjy.ai) and Electron.
// Taxonomy, privacy rules and env vars: docs/analytics.md.
//
// REQ-TEL: analytics is opt-in. Nothing here runs until analyticsConsent.ts (mounted after
// sign-in) sees the user's consent (and, on desktop, this install's) and calls start(); until
// then posthog-config.json is not fetched, posthog-js is not loaded and nothing is stored.
// Opting out calls stop(): opt_out_capturing, reset, and every PostHog key is cleared.
//
// REQ-PH-3: everything here is a no-op unless a PostHog key is found at runtime. The key
// comes from /posthog-config.json (runtimeConfig.ts), which the hosted deployment renders
// from sops; VITE_POSTHOG_KEY is only a dev override. Without a key (self-hosted, dev, a
// 404) the posthog-js chunk is never loaded and nothing is ever sent. With a key,
// autocapture, pageviews and session recording are off: the only events are the typed ones below.
//
// REQ-PH-4/5: identify() takes the Hub user id and nothing else; milestone events
// are sent once per user (a local flag per user plus a `$set_once` person property),
// and their properties are limited to counts and type names. Never pass message,
// task, vault, file or prompt content, names, emails or free text.

import { desktopCapabilities } from '../bridge/desktopBridge';
import { loadRuntimeConfig, type PosthogRuntimeConfig } from './runtimeConfig';
import { clearPosthogStorage } from './consent';

export type AnalyticsPlatform = 'web' | 'electron';

/** Every event the app may send, with the only properties it may carry. */
export interface AnalyticsEventProps {
  app_opened: Record<string, never>;
  app_login: Record<string, never>;
  bridge_connected: { bridge_count: number; online_count: number };
  provider_configured: { provider: string; provider_count: number };
  first_chain_created: { chain_kind?: string };
  first_agent_started: { via: string; provider?: string };
}
export type AnalyticsEvent = keyof AnalyticsEventProps;

/** The subset of the posthog-js API this module uses (injectable for tests). */
export interface AnalyticsClient {
  init(key: string, config: Record<string, unknown>): unknown;
  register(props: Record<string, unknown>): void;
  capture(event: string, props?: Record<string, unknown>, options?: Record<string, unknown>): unknown;
  identify(distinctId: string): void;
  reset(): void;
  opt_out_capturing?(): void;
  opt_in_capturing?(options?: Record<string, unknown>): void;
}

export interface AnalyticsConfig {
  key: string;
  apiHost: string;
  uiHost: string;
  platform: AnalyticsPlatform;
  appVersion: string;
}

export interface AnalyticsEnv {
  VITE_POSTHOG_KEY?: string;
  VITE_POSTHOG_HOST?: string;
  VITE_APP_VERSION?: string;
}

interface StorageLike {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
}

export const WEB_DEFAULT_HOST = '/ingest';
export const ELECTRON_DEFAULT_HOST = 'https://web.ninjy.ai/ingest';
export const POSTHOG_UI_HOST = 'https://us.posthog.com';
// Deliberately NOT one of the app-owned prefixes (utils/clientPersistence.ts), so the
// once-per-user flags survive the client-state wipe on an account switch.
const ONCE_KEY_PREFIX = 'ninjy-analytics.once.';
const SESSION_OPENED_KEY = 'ninjy-analytics.opened';
// Property values are ids, counts and type names; anything longer is not one of those.
const MAX_PROP_LENGTH = 64;

/**
 * `null` (analytics off) unless there is a PostHog project key. A build-time
 * VITE_POSTHOG_KEY (dev override) wins together with VITE_POSTHOG_HOST; otherwise the
 * runtime config's key and host are used.
 */
export function resolveAnalyticsConfig(
  env: AnalyticsEnv | undefined,
  platform: AnalyticsPlatform,
  runtime: PosthogRuntimeConfig | null = null,
): AnalyticsConfig | null {
  const envKey = String(env?.VITE_POSTHOG_KEY ?? '').trim();
  const key = envKey || String(runtime?.key ?? '').trim();
  if (!key) return null;
  const host = envKey ? String(env?.VITE_POSTHOG_HOST ?? '').trim() : String(runtime?.host ?? '').trim();
  return {
    key,
    apiHost: host || (platform === 'electron' ? ELECTRON_DEFAULT_HOST : WEB_DEFAULT_HOST),
    uiHost: POSTHOG_UI_HOST,
    platform,
    appVersion: String(env?.VITE_APP_VERSION ?? '').trim() || 'unknown',
  };
}

/** Electron when the desktop preload API is present (bridge/desktopBridge.ts owns that probe). */
export function detectPlatform(isDesktop: () => boolean = () => desktopCapabilities().desktop): AnalyticsPlatform {
  try { return isDesktop() ? 'electron' : 'web'; } catch { return 'web'; }
}

// URL properties posthog-js adds by itself. The app routes in the hash and some routes
// carry secrets in their query (e.g. `#/device/add?code=…`), so only origin + path leave.
const URL_PROPERTIES = ['$current_url', '$session_entry_url'];

export function stripUrlQueryAndHash(value: unknown): unknown {
  if (typeof value !== 'string' || !/^[a-z][a-z0-9+.-]*:/i.test(value)) return value;
  try {
    const url = new URL(value);
    return `${url.origin === 'null' ? `${url.protocol}//` : url.origin}${url.pathname}`;
  } catch {
    return value.split(/[?#]/, 1)[0];
  }
}

// Campaign and ad click-id query parameters posthog-js records (its CAMPAIGN_PARAMS, 1.444).
// `utm_*` is matched by prefix, so only the non-utm names are listed.
const CAMPAIGN_PROPERTIES = new Set([
  'gad_source', 'mc_cid', 'gclid', 'gclsrc', 'dclid', 'gbraid', 'wbraid', 'fbclid', 'msclkid',
  'twclid', 'li_fat_id', 'igshid', 'ttclid', 'rdt_cid', 'epik', 'qclid', 'sccid', 'oppref',
  'bfcid', 'irclid', '_kx', '$fbc', '$fbp',
]);
const REFERRER_PROPERTIES = new Set(['$referrer', '$referring_domain', '$search_engine', 'ph_keyword']);

/**
 * True for a property the app never sends: any `$initial_*` person property, and every
 * campaign, click-id and referrer property, also in its `$session_entry_*` form. The init
 * options already stop posthog-js from recording these; this is defence in depth.
 */
export function isDroppedProperty(name: string): boolean {
  if (name.startsWith('$initial_')) return true;
  const base = name.startsWith('$session_entry_') ? `$${name.slice('$session_entry_'.length)}` : name;
  const bare = base.replace(/^\$/, '');
  return bare.startsWith('utm_') || CAMPAIGN_PROPERTIES.has(base) || CAMPAIGN_PROPERTIES.has(bare)
    || REFERRER_PROPERTIES.has(base) || REFERRER_PROPERTIES.has(bare);
}

/**
 * posthog-js `before_send`: drops campaign, click-id, referrer and `$initial_*` properties,
 * and redacts the remaining automatic URL properties of every event.
 */
export function redactCapturedUrls<T extends Record<string, any> | null>(capture: T): T {
  if (!capture) return capture;
  for (const bag of [capture.properties, capture.$set, capture.$set_once]) {
    if (!bag || typeof bag !== 'object') continue;
    for (const name of Object.keys(bag)) if (isDroppedProperty(name)) delete bag[name];
    for (const name of URL_PROPERTIES) if (name in bag) bag[name] = stripUrlQueryAndHash(bag[name]);
  }
  return capture;
}

export function posthogInitOptions(config: AnalyticsConfig): Record<string, unknown> {
  return {
    api_host: config.apiHost,
    ui_host: config.uiHost,
    autocapture: false,
    capture_pageview: false,
    capture_pageleave: false,
    disable_session_recording: true,
    disable_surveys: true,
    disable_web_experiments: true,
    disable_product_tours: true,
    capture_exceptions: false,
    capture_dead_clicks: false,
    capture_heatmaps: false,
    rageclick: false,
    // Only the bundled library runs: no remote scripts pulled through the proxy.
    disable_external_dependency_loading: true,
    // No /flags request and no remote config (/array/<key>/config): the app uses neither,
    // and /flags would carry the distinct id (the Hub user id after identify).
    advanced_disable_flags: true,
    // No utm_* / ad click-id properties and no stored entry or initial referrer.
    save_campaign_params: false,
    save_referrer: false,
    person_profiles: 'identified_only',
    // Opted out until Analytics.init opts in, so a cleared consent record (stop() removes
    // every PostHog key) never reads as consent; opting out also disables and wipes
    // posthog-js persistence (device id, distinct id).
    opt_out_capturing_by_default: true,
    opt_out_persistence_by_default: true,
    before_send: redactCapturedUrls,
  };
}

/** Keeps only short primitive values, so a mistaken call cannot ship content. */
export function sanitizeProps(props: Record<string, unknown> | undefined): Record<string, string | number | boolean> {
  const out: Record<string, string | number | boolean> = {};
  for (const [name, value] of Object.entries(props || {})) {
    if (typeof value === 'number' && Number.isFinite(value)) out[name] = value;
    else if (typeof value === 'boolean') out[name] = value;
    else if (typeof value === 'string' && value && value.length <= MAX_PROP_LENGTH) out[name] = value;
  }
  return out;
}

function defaultStorage(kind: 'localStorage' | 'sessionStorage'): StorageLike | null {
  try { return typeof window === 'undefined' ? null : window[kind]; } catch { return null; }
}

function readFlag(storage: StorageLike | null, key: string): boolean {
  try { return storage?.getItem(key) === '1'; } catch { return false; }
}

function writeFlag(storage: StorageLike | null, key: string): void {
  try { storage?.setItem(key, '1'); } catch { /* storage unavailable: the person property still dedupes */ }
}

export interface AnalyticsOptions {
  env?: AnalyticsEnv;
  /** Key/host read from /posthog-config.json (see start()). */
  runtime?: PosthogRuntimeConfig | null;
  platform?: AnalyticsPlatform;
  /** Loads posthog-js; called only once a key is known, so keyless sessions never fetch the chunk. */
  loadClient?: () => Promise<AnalyticsClient>;
  localStorage?: StorageLike | null;
  sessionStorage?: StorageLike | null;
  now?: () => Date;
}

export interface AnalyticsStartOptions extends Omit<AnalyticsOptions, 'runtime'> {
  /** Reads the runtime config; defaults to runtimeConfig.ts loadRuntimeConfig. */
  loadConfig?: (platform: AnalyticsPlatform) => Promise<PosthogRuntimeConfig | null>;
}

// Calls made while the runtime config is still loading, replayed once it resolves.
const MAX_DEFERRED = 200;

/** One analytics session. The app uses the module-level instance below. */
export class Analytics {
  private config: AnalyticsConfig | null = null;
  private client: AnalyticsClient | null = null;
  private pending: Array<(client: AnalyticsClient) => void> = [];
  private starting = false;
  private deferred: Array<() => void> = [];
  private userId = '';
  private sent = new Set<string>();
  private local: StorageLike | null = null;
  private session: StorageLike | null = null;
  private now: () => Date = () => new Date();
  // Bumped by stop(): a start or client load begun before it must not switch analytics back on.
  private generation = 0;
  // The client already initialised in this page (restarts after stop() only opt back in).
  private initialisedClient: AnalyticsClient | null = null;

  /** True once started with a key, and while the runtime config is still loading. */
  get enabled(): boolean { return this.config !== null || this.starting; }
  get currentUserId(): string { return this.userId; }

  /**
   * Resolves the key (VITE_POSTHOG_KEY dev override, else /posthog-config.json), then
   * initialises. Calls made meanwhile are replayed in order when a key is found and dropped
   * when not. Never rejects; resolves to whether analytics is on.
   */
  async start(options: AnalyticsStartOptions = {}): Promise<boolean> {
    if (this.config) return true;
    if (this.starting) return false;
    const platform = options.platform ?? detectPlatform();
    const { loadConfig = (p: AnalyticsPlatform) => loadRuntimeConfig({ platform: p }), ...rest } = options;
    let runtime: PosthogRuntimeConfig | null = null;
    if (!resolveAnalyticsConfig(options.env, platform)) {
      const generation = this.generation;
      this.starting = true;
      try { runtime = await loadConfig(platform); } catch { runtime = null; }
      if (generation !== this.generation) return false; // stopped while the config loaded
      this.starting = false;
    }
    const replay = this.deferred;
    this.deferred = [];
    const on = this.init({ ...rest, platform, runtime });
    if (on) for (const call of replay) call();
    return on;
  }

  /** Queues a public call while the runtime config loads; true when it was queued. */
  private defer(call: () => void): boolean {
    if (!this.starting) return false;
    if (this.deferred.length < MAX_DEFERRED) this.deferred.push(call);
    return true;
  }

  /** Starts analytics from an already-resolved key; returns whether it did. */
  init(options: AnalyticsOptions = {}): boolean {
    if (this.config) return true;
    const config = resolveAnalyticsConfig(options.env, options.platform ?? detectPlatform(), options.runtime ?? null);
    if (!config || !options.loadClient) return false;
    this.config = config;
    this.local = options.localStorage !== undefined ? options.localStorage : defaultStorage('localStorage');
    this.session = options.sessionStorage !== undefined ? options.sessionStorage : defaultStorage('sessionStorage');
    if (options.now) this.now = options.now;
    const generation = this.generation;
    void options.loadClient().then((client) => {
      if (generation !== this.generation) return;
      // posthog-js is a page singleton: init once, then opt in (also after a stop()).
      if (this.initialisedClient !== client) client.init(config.key, posthogInitOptions(config));
      client.opt_in_capturing?.({ captureEventName: false });
      this.initialisedClient = client;
      client.register({ platform: config.platform, app_version: config.appVersion });
      this.client = client;
      const queued = this.pending;
      this.pending = [];
      for (const call of queued) call(client);
    }).catch(() => {
      // Blocked or failed to load (ad blocker, offline): analytics is best-effort.
      if (generation === this.generation) this.pending = [];
    });
    // REQ-PH-3: no router, so one `app_opened` per browser session instead of pageviews.
    if (!readFlag(this.session, SESSION_OPENED_KEY)) {
      writeFlag(this.session, SESSION_OPENED_KEY);
      this.track('app_opened', {});
    }
    return true;
  }

  private withClient(call: (client: AnalyticsClient) => void): void {
    if (!this.config) return;
    if (this.client) call(this.client);
    else this.pending.push(call);
  }

  track<E extends AnalyticsEvent>(event: E, props: AnalyticsEventProps[E], options?: Record<string, unknown>): void {
    if (this.defer(() => this.track(event, props, options))) return;
    const clean = sanitizeProps(props as Record<string, unknown>);
    this.withClient((client) => { client.capture(event, clean, options); });
  }

  /**
   * Sends a milestone at most once per signed-in user. Without a user the event is
   * dropped: every milestone happens after sign-in, and an anonymous one could not
   * be attributed to the funnel anyway.
   */
  trackOnce<E extends AnalyticsEvent>(event: E, props: AnalyticsEventProps[E]): boolean {
    if (this.defer(() => { this.trackOnce(event, props); })) return false;
    if (!this.config || !this.userId) return false;
    const key = `${ONCE_KEY_PREFIX}${this.userId}.${event}`;
    if (this.sent.has(key) || readFlag(this.local, key)) {
      this.sent.add(key);
      return false;
    }
    this.sent.add(key);
    writeFlag(this.local, key);
    this.track(event, props, { $set_once: { [`${event}_at`]: this.now().toISOString() } });
    return true;
  }

  /** Whether this user's milestone was already sent (cheap; checked per dispatch). */
  hasSentOnce(event: AnalyticsEvent): boolean {
    return Boolean(this.userId) && this.sent.has(`${ONCE_KEY_PREFIX}${this.userId}.${event}`);
  }

  /** REQ-PH-4: the stable Hub user id only; never email, name or other traits. */
  identify(userId: string): void {
    if (this.defer(() => this.identify(userId))) return;
    const id = String(userId || '').trim();
    if (!this.config || !id || id === this.userId) return;
    // An account switch must not merge two people into one.
    if (this.userId) this.reset();
    this.userId = id;
    this.withClient((client) => { client.identify(id); });
    this.trackOnce('app_login', {});
  }

  /** On sign-out or account switch: drop the identity so later events are anonymous. */
  reset(): void {
    if (this.defer(() => this.reset())) return;
    if (!this.config) return;
    this.userId = '';
    this.withClient((client) => { client.reset(); });
  }

  /**
   * Opt-out (REQ-TEL): stops capture, drops the identity and in-flight work, and clears every
   * stored PostHog id. Safe to call when analytics never started. `clearStorage` removes the
   * PostHog keys/cookies (consent.ts clearPosthogStorage in the app).
   */
  stop(clearStorage?: () => void): void {
    this.generation += 1;
    const client = this.client;
    this.config = null;
    this.client = null;
    this.starting = false;
    this.pending = [];
    this.deferred = [];
    this.userId = '';
    this.sent.clear();
    if (client) {
      // reset() first (it re-mints ids while persistence is on), then opt out, which with
      // opt_out_persistence_by_default disables and wipes persistence.
      try { client.reset(); } catch { /* best effort */ }
      try { client.opt_out_capturing?.(); } catch { /* best effort */ }
    }
    try { clearStorage?.(); } catch { /* best effort */ }
  }
}

export const analytics = new Analytics();

/** Opt-out: stop capture, drop the identity and clear every stored PostHog id. */
export function stopAnalytics(target: Analytics = analytics): void {
  target.stop(() => clearPosthogStorage());
}
