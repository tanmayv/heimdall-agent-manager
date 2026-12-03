import { useState } from 'react';
import Icon from './ui/primitives/Icon';

type ChatHoverCopyButtonProps = {
  debugId: string;
  text: string;
  className?: string;
  inlineAction?: boolean;
};

// A small, consistently sized outline glyph with a phone-friendly hit target.
export const chatInlineActionClass = 'inline-flex h-11 w-11 shrink-0 items-center justify-center rounded-[var(--radius-md)] text-muted leading-none hover:bg-surface-raised hover:text-primary focus-visible:outline-none focus-visible:shadow-focus md:h-8 md:w-8';

async function copyText(text: string) {
  if (navigator.clipboard?.writeText) {
    await navigator.clipboard.writeText(text);
    return;
  }
  const area = document.createElement('textarea');
  area.value = text;
  area.setAttribute('readonly', 'true');
  area.style.position = 'fixed';
  area.style.opacity = '0';
  document.body.appendChild(area);
  area.select();
  try {
    if (!document.execCommand('copy')) throw new Error('Copy command failed');
  } finally {
    document.body.removeChild(area);
  }
}

export default function ChatHoverCopyButton({ debugId, text, className = '', inlineAction = false }: ChatHoverCopyButtonProps) {
  const [state, setState] = useState<'idle' | 'copied' | 'error'>('idle');
  const title = state === 'copied' ? 'Copied' : state === 'error' ? 'Copy failed' : 'Copy message';
  const icon = state === 'copied' ? 'check' : state === 'error' ? 'alert' : 'copy';
  return (
    <button
      type="button"
      data-debug-id={debugId}
      aria-label={title}
      title={title}
      onClick={async () => {
        try {
          await copyText(text || '');
          setState('copied');
        } catch {
          setState('error');
        } finally {
          window.setTimeout(() => setState('idle'), 1400);
        }
      }}
      className={`${inlineAction ? chatInlineActionClass : 'inline-flex h-11 w-11 shrink-0 items-center justify-center leading-none opacity-0 transition-opacity hover:text-primary group-hover:opacity-100 focus:opacity-100 focus-visible:opacity-100 sm:h-8 sm:w-8'} ${className}`}
    >
      <Icon name={icon} size="sm" />
    </button>
  );
}
