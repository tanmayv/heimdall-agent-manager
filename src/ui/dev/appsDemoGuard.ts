/**
 * Import FIRST from appsDemo.tsx. The mock has no backend, so every way a page can send
 * data is refused; attempts are counted on `window.__appsDemoBlocked` for checks.
 * (setupWizardDemoGuard.ts is the sibling for a page that does need fixture answers.)
 */
const blocked: string[] = [];
(window as any).__appsDemoBlocked = blocked;

function refuse(what: string): never {
  blocked.push(what);
  throw new Error(`The Apps mock makes no network requests (${what})`);
}

window.fetch = (input) => {
  blocked.push(`fetch ${String(input instanceof Request ? input.url : input)}`);
  return Promise.reject(new Error('The Apps mock makes no network requests'));
};

XMLHttpRequest.prototype.open = function open(_method: string, url: string | URL) { refuse(`xhr ${String(url)}`); };

for (const name of ['WebSocket', 'EventSource'] as const) {
  (window as any)[name] = class {
    constructor(url: string | URL) { refuse(`${name} ${String(url)}`); }
  };
}

try { navigator.sendBeacon = () => false; } catch { /* read-only in some engines */ }

export {};
