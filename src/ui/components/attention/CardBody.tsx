import { useEffect, useRef, useState } from 'react';
import { useDispatch } from 'react-redux';
import { Button, Modal, ModalBody } from '@ui';
import { actionsApi } from '../../api/endpoints/actions';
import { agentsApi } from '../../api/endpoints/agents';
import { issuesApi } from '../../api/endpoints/issues';
import { memoryApi } from '../../api/endpoints/memory';
import { projectsApi } from '../../api/endpoints/projects';
import { tasksApi } from '../../api/endpoints/tasks';
import { openArtifactPage } from '../../utils/artifactPage';
import { decryptEmbeddedVaultTokens, isVaultArmored, maskVaultArmored } from '../../utils/vaultContent';
import MarkdownBody from '../MarkdownBody';
import { useDecryptedText } from '../vault';
import { cardText } from './compactCardModel';

/** Wide content scrolls on its own; dragging it must never reach the tray's pager. */
const WIDE = '.markdown-table > .overflow-x-auto, [data-code-block] pre, .mermaid-diagram-container';
const once = { subscribe: false } as const;

/** The name behind a resource link, '' when there is none to show. */
async function resourceName(dispatch: any, type: string, id: string): Promise<string> {
  const read = (request: any) => dispatch(request).unwrap();
  if (type === 'chain') return (await read(tasksApi.endpoints.fetchTaskChainDetail.initiate({ chainId: id }, once)))?.chain?.title;
  if (type === 'issue') return (await read(issuesApi.endpoints.getIssue.initiate({ issueId: id }, once)))?.title;
  if (type === 'memory') return (await read(memoryApi.endpoints.getMemory.initiate({ memoryId: id }, once)))?.title;
  if (type === 'project') return (await read(projectsApi.endpoints.fetchProject.initiate({ projectId: id }, once)))?.project?.name;
  if (type === 'agent') return (await read(agentsApi.endpoints.fetchAgentIdentity.initiate({ agentId: id }, once)))?.agent?.name;
  if (type === 'conversation') {
    return (await read(agentsApi.endpoints.fetchAgentInstance.initiate({ instanceId: id }, once)))?.instance?.display_name ?? '';
  }
  if (type === 'action') return (await read(actionsApi.endpoints.fetchAction.initiate({ id }, once)))?.action?.name ?? '';
  return ''; // A shell's command is sealed and long: it reads as "Shell".
}

/** A link inside a card's text was followed: leave the card. True when the click was one. */
export function followCardLink(event: React.MouseEvent, onNavigate?: () => void): boolean {
  if (!(event.target as HTMLElement).closest('[data-artifact-id], a[href^="#"], a[href^="/"]')) return false;
  if (!event.metaKey && !event.ctrlKey && !event.shiftKey && !event.altKey) onNavigate?.();
  return true;
}

/**
 * An agent's Markdown inside a card: about ten lines, then Show more. Mount it
 * only for the card being looked at and only while the vault is unlocked.
 */
export function CardBody({ source, debug, refs, onNavigate }: {
  source: string;
  debug: string;
  /** IDs the card itself uses. */
  refs: readonly unknown[];
  /** A link inside the text was followed. */
  onNavigate?: () => void;
}) {
  const dispatch = useDispatch<any>();
  const viewport = useRef<HTMLDivElement>(null);
  const content = useRef<HTMLDivElement>(null);
  const [expanded, setExpanded] = useState(false);
  const [overflow, setOverflow] = useState(false);
  const [diagram, setDiagram] = useState('');
  const { text, isLocked } = useDecryptedText(source);
  const cardRefs = refs.filter((ref): ref is string => typeof ref === 'string' && ref !== '');

  useEffect(() => {
    const box = viewport.current;
    const body = content.current;
    if (!box || !body) return;
    const measure = () => {
      if (!expanded) setOverflow(body.scrollHeight > box.clientHeight + 1);
      for (const el of Array.from(body.querySelectorAll<HTMLElement>(WIDE))) {
        // Without its own overflow the pan would go to the page behind it.
        el.style.touchAction = el.scrollWidth > el.clientWidth ? 'pan-x pan-y' : 'pan-y';
      }
    };
    measure();
    // Highlighting and diagrams arrive later, in the same boxes.
    const mutations = window.MutationObserver ? new window.MutationObserver(measure) : null;
    mutations?.observe(body, { childList: true, subtree: true });
    const sizes = window.ResizeObserver ? new window.ResizeObserver(measure) : null;
    sizes?.observe(box);
    sizes?.observe(body);
    return () => { mutations?.disconnect(); sizes?.disconnect(); };
  }, [text, expanded, isLocked]);

  useEffect(() => {
    let current = true;
    for (const link of Array.from(content.current?.querySelectorAll<HTMLElement>('a[data-resource-id]') ?? [])) {
      const { resourceId = '', resourceType = '' } = link.dataset;
      resourceName(dispatch, resourceType, resourceId).then(async (found) => {
        const value = isVaultArmored(found) ? await decryptEmbeddedVaultTokens(found) : found;
        const name = cardText(maskVaultArmored(String(value || '')), 60, [resourceId]);
        const label = link.querySelector('[data-resource-label]');
        if (current && name && label) label.textContent = name;
      }).catch(() => undefined);
    }
    return () => { current = false; };
  }, [text, dispatch]);

  if (isLocked) return null;

  const onClick = (event: React.MouseEvent) => {
    const target = event.target as HTMLElement;
    if (followCardLink(event, onNavigate)) return;
    const drawn = target.closest('.mermaid-diagram-container[data-mermaid-rendered="true"], [data-diagram-enlarge]');
    if (!drawn || window.getSelection?.()?.isCollapsed === false) return;
    setDiagram(target.closest('.mermaid-block')?.getAttribute('data-mermaid-code') || '');
  };
  const onFocus = (event: React.FocusEvent) => {
    const box = viewport.current;
    if (!expanded && box && event.target.getBoundingClientRect().bottom > box.getBoundingClientRect().bottom) setExpanded(true);
  };

  return (
    <div data-debug-id={`${debug}-body`}>
      <div ref={viewport} id={`${debug}-body-text`} data-card-text onClick={onClick} onFocus={onFocus}
        className={`attention-markdown select-text ${expanded ? '' : 'attention-markdown-short'} ${overflow && !expanded ? 'attention-markdown-cut' : ''}`}>
        <div ref={content}><MarkdownBody source={text} compact copyAll={false} cardRefs={cardRefs} onArtifactClick={openArtifactPage} /></div>
      </div>
      {overflow || expanded ? <Button size="sm" variant="ghost" data-debug-id={`${debug}-body-toggle`}
        aria-expanded={expanded} aria-controls={`${debug}-body-text`} onClick={() => setExpanded(!expanded)}>{expanded ? 'Show less' : 'Show more'}</Button> : null}
      {diagram ? (
        <Modal open title="Diagram" size="xl" onOpenChange={(open) => { if (!open) setDiagram(''); }} data-debug-id={`${debug}-diagram`}>
          <ModalBody><div className="attention-diagram-large"><MarkdownBody source={`~~~~~~~~~~~~ mermaid\n${diagram}\n~~~~~~~~~~~~`} copyAll={false} cardRefs={cardRefs} /></div></ModalBody>
        </Modal>
      ) : null}
    </div>
  );
}
