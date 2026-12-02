import type { ComponentProps, ReactNode, SelectHTMLAttributes } from 'react';
import { Button, Checkbox, Icon, Text } from '@ui';

export const voiceGrid = 'grid min-w-0 grid-cols-1 gap-3 md:grid-cols-2';
const voiceFocus = 'focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-focus';

export function VoiceButton({ className, ...props }: ComponentProps<typeof Button>) {
  return <Button {...props} className={['min-h-11 max-w-full whitespace-normal md:min-h-7', voiceFocus, className].filter(Boolean).join(' ')} />;
}

export function VoiceCheckbox({ className, ...props }: ComponentProps<typeof Checkbox>) {
  return <Checkbox {...props} className={['min-h-11 min-w-0 items-center break-words md:min-h-7', className].filter(Boolean).join(' ')} />;
}

export function VoiceField({ label, children }: { label: string; children: ReactNode }) {
  return <label className="block min-w-0 space-y-1 [&_input]:min-h-11 md:[&_input]:min-h-9">
    <Text as="span" role="label" className="block">{label}</Text>
    {children}
  </label>;
}

export function VoiceSelect({ children, className, ...props }: SelectHTMLAttributes<HTMLSelectElement>) {
  return <span className="relative block min-w-0">
    <select {...props} className={['peer block min-h-11 w-full min-w-0 appearance-none rounded-[var(--radius-md)] border border-subtle bg-surface-raised py-2 pl-3 pr-8 text-body text-primary focus-visible:border-accent focus-visible:outline-none focus-visible:shadow-focus disabled:opacity-[.45] md:min-h-9', className].filter(Boolean).join(' ')}>
      {children}
    </select>
    <Icon name="chevron-down" size="sm" className="pointer-events-none absolute right-3 top-1/2 -translate-y-1/2 text-muted peer-disabled:opacity-[.45]" />
  </span>;
}

export function VoiceDisclosure({ children, ...props }: ComponentProps<'summary'>) {
  return <summary {...props} className={'flex min-h-11 cursor-pointer list-none items-center gap-2 rounded-[var(--radius-md)] px-2 text-label text-primary hover:bg-neutral-soft md:min-h-8 ' + voiceFocus}>
    {children}
    <Icon name="chevron-down" size="sm" className="ml-auto shrink-0 text-muted group-open/voice:rotate-180" />
  </summary>;
}

export function VoiceIssue({ children }: { children: ReactNode }) {
  return <p role="alert" className="break-words rounded-[var(--radius-lg)] border border-danger-soft bg-danger-soft px-3 py-2 text-body-sm text-danger">{children}</p>;
}
