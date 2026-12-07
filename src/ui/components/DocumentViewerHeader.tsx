/**
 * The header of a full-page document view (an artifact, a ticket's plan): Back, the
 * title, then the page's own actions. Frosted, with a soft fade under it.
 */
import React from 'react';
import { IconButton } from '@ui';
import { VaultText } from './vault/VaultText';
import { isVaultArmored } from '../utils/vaultContent';

export function DocumentViewerHeader({ title, fallback, onClose, debugPrefix, children }: {
  title: string;
  fallback: string;
  onClose?: () => void;
  debugPrefix: string;
  /** Icon actions after the title (copy, download). */
  children?: React.ReactNode;
}) {
  return (
    <header
      data-debug-id={`${debugPrefix}-header`}
      className="relative z-10 flex min-h-14 shrink-0 items-center gap-2 bg-canvas/90 px-3 py-2 shadow-sm backdrop-blur-md sm:min-h-12 sm:gap-3 sm:px-4"
    >
      <div
        aria-hidden="true"
        className="pointer-events-none absolute inset-x-0 -bottom-6 h-6 bg-gradient-to-b from-canvas/90 via-canvas/50 to-transparent backdrop-blur-sm"
      />
      <IconButton data-debug-id={`${debugPrefix}-back-btn`} icon="arrow-left" label="Back" onClick={onClose} />
      <h1 className="min-w-0 flex-1 truncate text-base font-semibold text-primary" title={isVaultArmored(title) ? undefined : title}>
        <VaultText value={title} fallback={fallback} />
      </h1>
      {children}
    </header>
  );
}
