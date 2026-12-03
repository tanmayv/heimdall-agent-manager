import { useLayoutEffect, type RefObject } from 'react';
import { useCallManager } from '../voice/CallProvider';
import { pendingSpokenRanges } from './spokenReplyRanges';

const highlightName = 'voice-reply-pending';

export function useSpokenReplyProgress(
  scrollRef: RefObject<HTMLDivElement | null>, conversationId: string | null | undefined, visible: boolean,
) {
  const manager = useCallManager();
  useLayoutEffect(() => {
    const root = scrollRef.current;
    if (!manager || !root || !visible || typeof Highlight !== 'function' || !globalThis.CSS?.highlights) return;
    const registry = CSS.highlights;
    let ranges: Range[] = [];
    let observed = false;
    const observer = new MutationObserver(paint);

    function clear() {
      const highlight = registry.get(highlightName);
      if (!highlight || !ranges.length) return;
      for (const range of ranges) highlight.delete(range);
      if (!highlight.size) registry.delete(highlightName);
      ranges = [];
    }

    function paint() {
      clear();
      const reply = manager?.spokenReplySnapshot();
      if (!reply || reply.conversationId !== conversationId || (!reply.preview && reply.heard >= reply.chunks.length)) {
        observer.disconnect();
        observed = false;
        return;
      }

      // Markdown can arrive or replace its text nodes on vault unlock, a live
      // revision or the arrival of a durable row while the chunk is playing.
      if (!observed) {
        observer.observe(root!, { childList: true, characterData: true, subtree: true,
          attributes: true, attributeFilter: ['data-voice-reply-id'] });
        observed = true;
      }
      const ids = new Set(reply.replyIds);
      const bodies = [...root!.querySelectorAll('[data-voice-reply-id]')]
        .filter(row => ids.has(row.getAttribute('data-voice-reply-id') ?? ''))
        .flatMap(row => {
          const body = row.querySelector<HTMLElement>('.markdown');
          return body ? [body] : [];
        });
      ranges = pendingSpokenRanges(bodies, reply.chunks, reply.heard, reply.preview);
      if (!ranges.length) return;
      // More than one pane can be mounted. Each owns only its own ranges.
      const highlight = registry.get(highlightName) ?? new Highlight();
      for (const range of ranges) highlight.add(range);
      registry.set(highlightName, highlight);
    }

    const unsubscribe = manager.subscribeSpokenReply(paint);
    paint();
    return () => { unsubscribe(); observer.disconnect(); clear(); };
  }, [conversationId, manager, scrollRef, visible]);
}
