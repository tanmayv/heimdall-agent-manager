import { useState } from 'react';
import { VaultText } from '../vault/VaultText';

/** Chain names shown beside one message before the rest become a count. */
export const CHAIN_LINE_LIMIT = 3;

export interface ChainLine { chainId: string; title: string; working: boolean }

/**
 * Which chain a coordinator message belongs to: the chain's name in quiet grey,
 * joined to the bubble by a small curve. Above the bubble when the message is
 * about a chain, below it when the message started the chain.
 */
export function ChainLines({ messageId, lines, place, isMobile = false, onOpen }: {
  messageId: string; lines: ChainLine[]; place: 'above' | 'below'; isMobile?: boolean; onOpen: (chainId: string) => void;
}) {
  const [all, setAll] = useState(false);
  if (!lines.length) return null;
  const shown = all ? lines : lines.slice(0, CHAIN_LINE_LIMIT);
  const size = isMobile ? 'min-h-11' : 'min-h-7';
  return (
    <div data-debug-id={`conversation-chain-lines-${place}-${messageId}`} className="ml-3 flex max-w-full flex-col items-start">
      {shown.map((line, index) => (
        <button key={line.chainId} type="button" data-debug-id={`conversation-chain-line-${messageId}-${line.chainId}`} onClick={() => onOpen(line.chainId)}
          className={`group/line flex max-w-full items-center gap-2 rounded-[var(--radius-md)] pr-2 text-body-sm text-muted hover:text-primary focus-visible:outline-none focus-visible:shadow-focus ${size}`}>
          <Curve place={place} joins={place === 'above' ? index > 0 : index < shown.length - 1} />
          <span className="sr-only">{place === 'below' ? 'Started chain' : 'About chain'} </span>
          <span className="min-w-0 truncate"><VaultText value={line.title} fallback={line.chainId} /></span>
          {line.working ? <WorkingDots /> : null}
        </button>
      ))}
      {lines.length > shown.length ? (
        <button type="button" data-debug-id={`conversation-chain-lines-more-${messageId}`} onClick={() => setAll(true)}
          className={`ml-6 rounded-[var(--radius-md)] text-body-sm text-muted hover:text-primary focus-visible:outline-none focus-visible:shadow-focus ${size}`}>
          and {lines.length - shown.length} more
        </button>
      ) : null}
    </div>
  );
}

/** From the bubble's edge to the name, however tall the row is; stacked names share one line. */
function Curve({ place, joins }: { place: 'above' | 'below'; joins: boolean }) {
  return (
    <span aria-hidden="true" className="relative w-4 shrink-0 self-stretch">
      <span className={`absolute left-0 h-1/2 w-full border-l-[1.5px] border-[var(--color-text-faint)] ${place === 'above' ? 'bottom-0 rounded-tl-[10px] border-t-[1.5px]' : 'top-0 rounded-bl-[10px] border-b-[1.5px]'}`} />
      {joins ? <span className={`absolute left-0 h-[calc(50%+4px)] border-l-[1.5px] border-[var(--color-text-faint)] ${place === 'above' ? 'top-0' : 'bottom-0'}`} /> : null}
    </span>
  );
}

function WorkingDots() {
  return (
    <span role="img" aria-label="Working" className="flex shrink-0 items-center gap-[3px]">
      {[0, 200, 400].map(delay => <span key={delay} aria-hidden="true" style={{ animationDelay: `${delay}ms` }} className="h-1 w-1 rounded-full bg-current motion-safe:animate-pulse" />)}
    </span>
  );
}
