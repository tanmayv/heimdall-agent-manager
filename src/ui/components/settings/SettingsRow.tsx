// One setting inside a settings Panel: a label, at most one short description and the
// control on the right (a Toggle, a Button). Shared by the general settings pages so
// every page lays its rows out the same way (REQ-SUI-5).

import type { ReactNode } from 'react';
import { Text } from '@ui';

/**
 * Add to every `size="sm"` Button on a settings page: at phone width the button is at
 * least 44px tall (WCAG 2.5.5), like the settings nav. Toggles use `mobileTouchTarget`.
 */
export const SETTINGS_TAP_TARGET = 'max-md:min-h-11';

export interface SettingsRowProps {
  /** `id` of the control, so the label names it. */
  controlId?: string;
  label: ReactNode;
  /** One short sentence; given the id `${controlId}-help` for `aria-describedby`. */
  description?: ReactNode;
  control?: ReactNode;
  /** Shown under the row: an inline error or a follow-up control. */
  children?: ReactNode;
  className?: string;
  'data-debug-id'?: string;
}

export function SettingsRow({ controlId, label, description, control, children, className, ...rest }: SettingsRowProps) {
  return (
    <div className={['py-3 first:pt-0 last:pb-0', className].filter(Boolean).join(' ')} data-debug-id={rest['data-debug-id']}>
      <div className="flex items-start justify-between gap-4">
        <div className="min-w-0">
          <Text as={controlId ? 'label' : 'div'} role="body" className="block font-medium" {...(controlId ? { htmlFor: controlId } : {})}>{label}</Text>
          {description ? <Text as="p" role="body-sm" tone="muted" id={controlId ? `${controlId}-help` : undefined} className="mt-0.5">{description}</Text> : null}
        </div>
        {control ? <div className="flex shrink-0 items-center gap-2">{control}</div> : null}
      </div>
      {children}
    </div>
  );
}

export default SettingsRow;
