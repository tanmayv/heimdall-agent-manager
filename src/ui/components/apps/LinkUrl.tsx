import { useState } from 'react';
import { copyText, Mono } from './parts';
import { Button, Text } from './ui';

/** A new link's address, once. The caller lets go of it in `onCopied`. */
export function LinkUrl({ url, onCopied }: { url: string; onCopied: () => void }) {
  const [blocked, setBlocked] = useState(false);
  return (
    <div className="flex flex-col gap-2 rounded-[var(--radius-md)] border border-subtle bg-canvas p-3" role="status">
      <Mono>{url}</Mono>
      <div className="flex flex-wrap items-center gap-2">
        <Button variant="secondary" size="sm" data-debug-id="apps-link-copy" onClick={async () => { if (await copyText(url)) onCopied(); else setBlocked(true); }}>Copy link</Button>
        <Text role="body-sm" tone="muted">{blocked ? 'Copying is blocked here. Select the address instead.' : 'Shown once. It goes when you copy it or close this.'}</Text>
      </div>
    </div>
  );
}
