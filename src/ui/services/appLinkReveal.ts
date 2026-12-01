/**
 * Accepting an `app.link.create` card answers with the link's URL, once (docs/app-links.md). It is
 * handed to the dialog that shows it and to nothing else, and taken out of the card, which caches keep.
 */
type Listener = (url: string) => void;
let listener: Listener | null = null;

export function onAppLinkReveal(next: Listener): () => void {
  listener = next;
  return () => { if (listener === next) listener = null; };
}

export function takeAppLink<T>(card: T): T {
  const url = (card as { app_link_url?: unknown } | null)?.app_link_url;
  if (typeof url !== 'string') return card;
  const { app_link_url: _url, ...rest } = card as Record<string, unknown>;
  listener?.(url);
  return rest as T;
}
