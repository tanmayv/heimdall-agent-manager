/**
 * Where a link clicked in rendered markdown goes.
 *
 * Links never open a new browser tab on a plain click. A link the side panel
 * (aux dock) can show opens there, in the panel of the conversation the
 * markdown belongs to (a coordinator's chat opens its task chain's panel):
 *
 * - an artifact (`artifact://`, the artifact page URL, a bare ID) opens an
 *   Artifact tab;
 * - a shared-tab link (`#/streams/<session>`) opens that Browser tab;
 * - any other web page (http/https off this app) opens in a new Browser tab,
 *   which loads it in the shared browser of a bridge.
 *
 * Any other in-app route (`#/chains/...`, `/agents/...`, this app's own URL)
 * navigates in the same tab. Where no side panel is available (a page outside
 * a conversation), an artifact opens its page in the same tab and a web page
 * keeps the link's own behaviour, a new browser tab (the system browser in the
 * desktop app), because following it in this tab would unload the app.
 */
import type { AuxContent } from '../store/auxTabId';
import { newBrowserTabContent } from '../store/auxTabId';
import { isBrowserSessionId } from './browser/browserProtocol';
import { artifactRefFromPageUrl, artifactRefFromUri, type ArtifactRef } from './markdownRender';
import { artifactPageHash } from '../utils/artifactRef';

export type MarkdownLinkTarget =
  /** Content the side panel can show. */
  | { kind: 'aux'; content: AuxContent; title?: string; fallbackHash?: string }
  /** An in-app route, followed in this tab (`#/...`). */
  | { kind: 'route'; hash: string }
  /** A web page off this app. */
  | { kind: 'external'; url: string };

const STREAM_ROUTE_RE = /^\/streams\/([^/?#]+)\/?(?:[?#].*)?$/;

/** An artifact (pinned when the link names a version) as side-panel content. */
function artifactTarget(ref: ArtifactRef): MarkdownLinkTarget {
  return { kind: 'aux', content: { type: 'artifact', artifactId: ref.artifactId, versionNo: ref.versionNo }, fallbackHash: artifactPageHash(ref) };
}

function fromRoute(route: string): MarkdownLinkTarget {
  const path = route.startsWith('/') ? route : `/${route}`;
  const artifact = artifactRefFromPageUrl(`#${path}`);
  if (artifact) return artifactTarget(artifact);
  const stream = STREAM_ROUTE_RE.exec(path);
  if (stream && isBrowserSessionId(stream[1])) {
    return { kind: 'aux', content: { type: 'browser', sessionId: stream[1] }, title: 'Browser', fallbackHash: `#${path}` };
  }
  return { kind: 'route', hash: `#${path}` };
}

/**
 * Classifies a link's `href`. `origin` is this app's origin, so a full URL to
 * the app itself is followed as an in-app route. Returns null for anything the
 * markdown must leave alone (mailto:, a same-page `#anchor`, unknown schemes).
 */
export function resolveMarkdownLink(href: string, origin = ''): MarkdownLinkTarget | null {
  const raw = String(href || '').trim();
  if (!raw) return null;
  const artifact = artifactRefFromUri(raw) || artifactRefFromPageUrl(raw);
  if (artifact) return artifactTarget(artifact);
  if (raw.startsWith('#/')) return fromRoute(raw.slice(1));
  // A root-relative path (`/agents/agt_x`): the app routes in the hash.
  if (raw.startsWith('/') && !raw.startsWith('//')) return fromRoute(raw);
  if (!/^https?:\/\//i.test(raw)) return null;
  let url: URL;
  try {
    url = new URL(raw);
  } catch {
    return null;
  }
  if (!url.hostname) return null;
  if (origin && url.origin === origin && url.hash.startsWith('#/')) return fromRoute(url.hash.slice(1));
  return { kind: 'external', url: url.toString() };
}

/** The Browser tab a followed web page opens in. */
export function externalLinkAuxContent(url: string): { content: AuxContent; title: string } {
  let title = 'Browser';
  try {
    title = new URL(url).hostname || title;
  } catch {
    // keep the generic title
  }
  return { content: newBrowserTabContent({ url }), title };
}
