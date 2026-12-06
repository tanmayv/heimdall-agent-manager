import { useEffect, useState, type ReactNode } from 'react';
import Icon from '../Icon';
import { apiUrl } from '../../api/cookieFetch';

/**
 * Provider logos come from the Hub's provider catalog (GET /providers/<id>/icon),
 * fetched through the authenticated API so desktop bearer sessions work too. One
 * fetch per provider for the page's lifetime: every icon of that provider shares
 * the object URL, and a provider without an icon is remembered as such.
 */
const icons = new Map<string, Promise<string | null>>();
/** Bumped when the Hub ships new icons (migration 339: brand logos), past the 24h HTTP cache. */
const ICON_REVISION = '339';

function loadIcon(provider: string): Promise<string | null> {
  let pending = icons.get(provider);
  if (!pending) {
    pending = fetch(apiUrl(`/providers/${encodeURIComponent(provider)}/icon?v=${ICON_REVISION}`), { credentials: 'include' })
      .then(async (response) => (response.ok ? URL.createObjectURL(await response.blob()) : null))
      .catch(() => { icons.delete(provider); return null; });
    icons.set(provider, pending);
  }
  return pending;
}

export function useProviderIcon(provider: string): string | null {
  const [image, setImage] = useState<{ provider: string; url: string | null } | null>(null);
  useEffect(() => {
    if (!provider) return;
    let live = true;
    void loadIcon(provider).then((url) => { if (live) setImage({ provider, url }); });
    return () => { live = false; };
  }, [provider]);
  return image?.provider === provider ? image.url : null;
}

export default function ProviderIcon({ provider, size = 16, fallback, className = '' }: {
  provider: string;
  size?: number;
  /** Shown while loading and when the provider has no icon (default: a spark). */
  fallback?: ReactNode;
  className?: string;
}) {
  const url = useProviderIcon(provider);
  const [broken, setBroken] = useState('');
  return url && broken !== url ? (
    <img data-debug-id={`provider-icon-${provider}`} src={url} alt="" aria-hidden="true" width={size} height={size}
      className={`shrink-0 object-contain ${className}`} onError={() => setBroken(url)} />
  ) : fallback !== undefined ? <>{fallback}</> : <Icon name="spark" size={size} className={`shrink-0 text-muted ${className}`} />;
}
