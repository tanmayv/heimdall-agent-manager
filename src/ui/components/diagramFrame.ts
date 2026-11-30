import type { MermaidConfig } from 'mermaid';

/**
 * Draws Mermaid diagrams away from the app. Agents write the source, and Mermaid
 * must lay it out in a live document, where CSS and images load before any result
 * could be checked. So it runs in a hidden sandboxed frame (opaque origin) whose
 * CSP allows no request at all, and the page shows the result as an SVG image: a
 * browser runs no script and loads nothing from outside in one.
 */
export type DrawnDiagram = { svg: string; width: number; height: number };
export type DiagramTheme = 'default' | 'dark';
/** The source cannot be drawn. Any other failure is the frame's. */
export class DiagramSyntaxError extends Error {}

const READY_MS = 20_000;
const DRAW_MS = 10_000;
const MAX_SVG = 4_000_000;
const MAX_SIDE = 20_000;

export const MERMAID_CONFIG: MermaidConfig = {
  startOnLoad: false,
  securityLevel: 'strict',
  suppressErrorRendering: true,
  // What a diagram's own directives cannot change: Mermaid's list (replaced, not extended) and label HTML.
  secure: ['secure', 'securityLevel', 'startOnLoad', 'maxTextSize', 'suppressErrorRendering', 'maxEdges', 'dompurifyConfig'],
  dompurifyConfig: { ALLOWED_TAGS: ['br', 'p', 'span', 'b', 'strong', 'i', 'em', 'u', 's', 'sub', 'sup', 'code'], ALLOWED_ATTR: [] },
};

/** Runs in the frame. Everything after the handshake goes through one port, which dies with the document. */
function frameMain(nonce: string, config: object): void {
  let count = 0;
  window.addEventListener('message', (event) => {
    if (event.source !== window.parent || event.data?.nonce !== nonce || !event.ports[0]) return;
    const port = event.ports[0];
    const script = document.createElement('script');
    script.nonce = nonce;
    script.textContent = event.data.mermaid;
    document.head.append(script);
    const mermaid = (globalThis as any).mermaid;
    if (!mermaid) { port.postMessage({ failed: true }); return; }
    let theme = '';
    port.onmessage = async ({ data }) => {
      try {
        if (data.theme !== theme) mermaid.initialize({ ...config, theme: theme = data.theme });
        const { svg } = await mermaid.render(`d${count += 1}`, data.code);
        const root = new DOMParser().parseFromString(svg, 'text/html').querySelector('svg')!;
        // An image needs its own size; Mermaid leaves that to the page around it.
        const [, , width, height] = (root.getAttribute('viewBox') || '').split(/[\s,]+/).map(Number);
        root.setAttribute('width', String(width));
        root.setAttribute('height', String(height));
        root.style.maxWidth = '';
        port.postMessage({ id: data.id, svg: new XMLSerializer().serializeToString(root), width, height });
      } catch (error) {
        port.postMessage({ id: data.id, error: String((error as Error)?.message || error).slice(0, 300) });
      }
      for (const el of Array.from(document.body.children)) el.remove();
    };
    port.postMessage({ ready: true });
  });
  window.parent.postMessage({ nonce }, '*');
}

export function diagramFrameDocument(nonce: string): string {
  const csp = `default-src 'none'; script-src 'nonce-${nonce}'; style-src 'unsafe-inline'; img-src data:; form-action 'none'; base-uri 'none'`;
  return `<!doctype html><html><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="${csp}"><meta http-equiv="x-dns-prefetch-control" content="off"></head><body><script nonce="${nonce}">(${frameMain})(${JSON.stringify(nonce)}, ${JSON.stringify(MERMAID_CONFIG)});</script></body></html>`;
}

type Pending = { resolve: (drawn: DrawnDiagram) => void; reject: (error: Error) => void; timer: ReturnType<typeof setTimeout> };

export function createDiagramFrame({ loadMermaid, readyMs = READY_MS, drawMs = DRAW_MS }: {
  /** Mermaid's script text. */
  loadMermaid: () => Promise<string>;
  readyMs?: number;
  drawMs?: number;
}) {
  let opened: Promise<MessagePort> | null = null;
  let close: (reason: string) => void = () => {};
  let lastId = 0;
  const pending = new Map<number, Pending>();

  function open(): Promise<MessagePort> {
    const frame = document.createElement('iframe');
    const nonce = Array.from(crypto.getRandomValues(new Uint8Array(16)), (byte) => byte.toString(16).padStart(2, '0')).join('');
    frame.setAttribute('sandbox', 'allow-scripts');
    frame.setAttribute('aria-hidden', 'true');
    frame.setAttribute('referrerpolicy', 'no-referrer');
    frame.tabIndex = -1;
    frame.title = 'Diagram drawing';
    // Laid out and on screen, or the browser may stop drawing it; never seen or hit.
    frame.style.cssText = 'position:fixed;left:0;top:0;width:1200px;height:800px;border:0;opacity:0;pointer-events:none;z-index:-1;visibility:hidden';
    let port: MessagePort | null = null;
    const ready = new Promise<MessagePort>((resolve, reject) => {
      const finish = (reason: string) => {
        if (close === finish) { opened = null; close = () => {}; }
        clearTimeout(timer);
        window.removeEventListener('message', hello);
        port?.close();
        frame.remove();
        reject(new Error(reason));
        for (const [id, wait] of pending) { clearTimeout(wait.timer); pending.delete(id); wait.reject(new Error(reason)); }
      };
      close = finish;
      const timer = setTimeout(() => finish('the diagram frame did not start'), readyMs);
      const hello = (event: MessageEvent) => {
        if (event.source !== frame.contentWindow || event.data?.nonce !== nonce) return;
        window.removeEventListener('message', hello);
        loadMermaid().then((mermaid) => {
          if (close !== finish) return;
          const channel = new MessageChannel();
          port = channel.port1;
          port.onmessage = ({ data }) => {
            if (data?.ready === true) { clearTimeout(timer); resolve(port!); return; }
            if (data?.failed === true) { finish('Mermaid did not start'); return; }
            settle(data);
          };
          frame.contentWindow!.postMessage({ nonce, mermaid }, '*', [channel.port2]);
        }).catch(() => finish('Mermaid could not be loaded'));
      };
      window.addEventListener('message', hello);
      // The frame's own document loads once; a second load is another page in it.
      let loads = 0;
      frame.addEventListener('load', () => { loads += 1; if (loads > 1) finish('the diagram frame navigated'); });
    });
    frame.srcdoc = diagramFrameDocument(nonce);
    document.body.append(frame);
    return ready;
  }

  function settle(data: any): void {
    const wait = pending.get(data?.id);
    if (!wait) return;
    pending.delete(data.id);
    clearTimeout(wait.timer);
    const side = (value: unknown): value is number => typeof value === 'number' && value > 0 && value <= MAX_SIDE;
    if (typeof data.svg === 'string' && data.svg.length <= MAX_SVG && side(data.width) && side(data.height)) wait.resolve({ svg: data.svg, width: data.width, height: data.height });
    else wait.reject(new DiagramSyntaxError(typeof data.error === 'string' ? data.error : 'nothing to show'));
  }

  return {
    async draw(code: string, theme: DiagramTheme): Promise<DrawnDiagram> {
      opened ??= open();
      const port = await opened;
      return new Promise<DrawnDiagram>((resolve, reject) => {
        const id = lastId += 1;
        // A diagram that never finishes takes its frame with it; the next one gets a new frame.
        const timer = setTimeout(() => close('the diagram took too long'), drawMs);
        pending.set(id, { resolve, reject, timer });
        port.postMessage({ id, code, theme });
      });
    },
    dispose: () => close('closed'),
  };
}

/** The app's frame, started by its first diagram. Tests replace `draw`. */
export const diagrams = createDiagramFrame({ loadMermaid: async () => (await import('mermaid/dist/mermaid.min.js?raw')).default });

/** As an image's address: `data:`, so opened on its own it is never a page of this app. */
export const diagramImageUrl = (svg: string): string => `data:image/svg+xml;charset=utf-8,${encodeURIComponent(svg)}`;
