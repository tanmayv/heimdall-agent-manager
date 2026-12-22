// The cloud bridge service (the Cloudflare Worker) the browser enrols with (C6.2; plan
// docs/plans/c6-settings-onboarding-increments.md §3.2 step 4).
//
// It comes from the UI BUILD, never from the hub: Vite inlines VITE_REMOTE_WORKER_ORIGIN
// at build time. The browser hands the Worker the pairing code S, so a hub that could
// name the Worker could have S sent to a server of its choosing, and with S it could
// pose as the cloud bridge in the pairing. A build without it shows no Enable.

/** An https origin (http only for localhost and 127.0.0.1, for a local test hub), no path; else ''. */
export function parseRemoteWorkerOrigin(raw: unknown): string {
  if (typeof raw !== 'string') return '';
  const s = raw.trim().replace(/\/+$/, '');
  if (!/^https:\/\/[^/\s?#@]+$/.test(s) && !/^http:\/\/(localhost|127\.0\.0\.1)(:[0-9]{1,5})?$/.test(s)) return '';
  try {
    const u = new URL(s);
    return u.origin === s.toLowerCase() || u.origin === s ? u.origin : '';
  } catch {
    return '';
  }
}

/** The Worker origin of this build ('' when the build has none). */
export const REMOTE_WORKER_ORIGIN: string = parseRemoteWorkerOrigin((import.meta as any).env?.VITE_REMOTE_WORKER_ORIGIN);
