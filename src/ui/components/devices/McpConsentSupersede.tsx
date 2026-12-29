// Consent page: the user's other live connections of the same client (same
// callback), with an opt-in to revoke them once the new connection works. Off
// by default: claude.ai web, desktop and other workspaces share one callback,
// so another listed connection may be in use. The Hub revokes them only after
// the new connection's first successful token exchange, never on approval.

import React from 'react';
import { Checkbox, Text } from '@ui';
import type { McpConsentOther } from '../../utils/mcpConsent';
import { mcpConnectionTime, mcpModeLabel, mcpSupersedeLabel } from '../../utils/mcpConnections';

export interface McpConsentSupersedeProps {
  others: McpConsentOther[];
  clientName: string;
  checked: boolean;
  disabled?: boolean;
  onChange: (checked: boolean) => void;
}

export function McpConsentSupersede({ others, clientName, checked, disabled, onChange }: McpConsentSupersedeProps) {
  if (!others.length) return null;
  return <div className="space-y-2" data-debug-id="mcp-consent-supersede">
    <Text as="p" role="body-sm">You already have {others.length} other {clientName} connection{others.length === 1 ? '' : 's'}:</Text>
    <ul className="list-disc space-y-0.5 pl-5" data-debug-id="mcp-consent-supersede-list">
      {others.map((o) => <li key={o.grant} data-debug-id={`mcp-consent-other-${o.grant}`}>
        <Text as="span" role="body-sm">{mcpModeLabel(o.mode)} · connected {mcpConnectionTime(o.created_ms)} · last used {mcpConnectionTime(o.used_ms)}</Text>
      </li>)}
    </ul>
    <Checkbox data-debug-id="mcp-consent-supersede-toggle" checked={checked} onChange={onChange} disabled={disabled} label={mcpSupersedeLabel(others.length, clientName)} />
    <Text as="p" role="caption" tone="muted">They stay connected until this one signs in successfully. Leave this off if you use {clientName} in more than one place, such as the desktop app or another workspace.</Text>
  </div>;
}
