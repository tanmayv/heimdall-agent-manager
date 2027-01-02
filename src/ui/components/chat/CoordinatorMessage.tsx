import React, { useState } from 'react';
import { Icon } from '@ui';
import { VaultText } from '../vault/VaultText';
import { buildConversationHash } from '../../utils/conversationUrl';
import type { ChatTimestamp, CoordinatorPeer } from './types';

/** Bodies longer than this start folded to a few lines. */
const FOLD_LENGTH = 280;

/**
 * A message between this project's coordinator and another project's, in the
 * project's chat: quiet grey beside a rule, because it is for reading and not
 * part of the conversation with the user.
 */
export function CoordinatorMessage({ messageId, peer, time, body, isMobile = false, children }: {
  messageId: string; peer: CoordinatorPeer; time: ChatTimestamp; body: string; isMobile?: boolean; children: React.ReactNode;
}) {
  const [open, setOpen] = useState(false);
  const folds = body.length > FOLD_LENGTH || body.split('\n').length > 4;
  const folded = folds && !open;
  return (
    <div data-debug-id={`conversation-coordinator-message-${messageId}`} className="my-1 min-w-0 border-l-[1.5px] border-[var(--color-text-faint)] pl-3 text-body-sm text-muted">
      <div className={`flex min-w-0 items-center gap-1.5 ${isMobile ? 'min-h-11' : 'min-h-6'}`}>
        <Icon name={peer.sent ? 'arrow-right' : 'arrow-left'} size={12} className="shrink-0" />
        <a data-debug-id={`conversation-coordinator-message-project-${messageId}`} href={buildConversationHash([peer.agentInstanceId])}
          className={`inline-flex min-w-0 items-center gap-1 rounded-sm hover:text-primary focus-visible:outline-none focus-visible:shadow-focus ${isMobile ? 'min-h-11' : ''}`}>
          <span className="shrink-0">{peer.sent ? 'To the coordinator of' : 'From the coordinator of'}</span>
          <span className="truncate font-medium text-secondary"><VaultText value={peer.projectName} fallback="another project" /></span>
        </a>
        {time.label ? <time dateTime={time.iso} title={time.iso} className="ml-auto shrink-0 text-[10px] text-faint">{time.label}</time> : null}
      </div>
      <div className={`[&_.conversation-markdown]:text-body-sm [&_.conversation-markdown]:text-secondary ${folded ? 'max-h-[4.5rem] overflow-hidden' : ''}`}>{children}</div>
      {folds ? (
        <button type="button" aria-expanded={open} data-debug-id={`conversation-coordinator-message-toggle-${messageId}`} onClick={() => setOpen(value => !value)}
          className={`rounded-sm hover:text-primary focus-visible:outline-none focus-visible:shadow-focus ${isMobile ? 'min-h-11' : 'min-h-6'}`}>
          {open ? 'Show less' : 'Show all of it'}
        </button>
      ) : null}
    </div>
  );
}
