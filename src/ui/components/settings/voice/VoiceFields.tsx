import type { ReactNode, SelectHTMLAttributes } from 'react';
import { Text } from '@ui';

export const voiceGrid = 'grid min-w-0 grid-cols-1 gap-3 sm:grid-cols-2';
export const voiceSelect = 'w-full min-w-0 rounded-[var(--radius-md)] border border-subtle bg-surface px-3 py-2 text-sm text-primary focus-visible:outline-none focus-visible:shadow-focus disabled:opacity-50';

export function VoiceField({ label, children }: { label: string; children: ReactNode }) {
  return <label className="block min-w-0 space-y-1">
    <Text as="span" role="label" className="block">{label}</Text>
    {children}
  </label>;
}

export function VoiceSelect({ children, ...props }: SelectHTMLAttributes<HTMLSelectElement>) {
  return <select className={voiceSelect} {...props}>{children}</select>;
}

export function VoiceIssue({ children }: { children: ReactNode }) {
  return <p role="alert" className="break-words rounded-lg border border-danger/40 bg-danger/10 px-3 py-2 text-sm text-danger">{children}</p>;
}
