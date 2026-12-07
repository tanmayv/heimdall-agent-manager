/**
 * A ticket attempt's plan, full page: the same frame as an artifact (Back, title,
 * copy, download) with the plan rendered as a readable document.
 */
import React, { useRef, useState } from 'react';
import { IconButton, Spinner } from '@ui';
import { useFetchTaskFacetQuery } from '../api/endpoints/tasks';
import { DocumentViewerHeader } from './DocumentViewerHeader';
import { useDecryptedText } from './vault/VaultText';
import MarkdownBody from './MarkdownBody';
import { copyTextToClipboard } from '../utils/artifactAnnotations';
import { openArtifactPage, type PlanPageRef } from '../utils/artifactPage';

export default function PlanViewer({ plan, onClose }: { plan: PlanPageRef; onClose: () => void }) {
  const result = useFetchTaskFacetQuery({ chainId: plan.chainId, taskId: plan.taskId, attemptNo: plan.attemptNo, kind: 'plan' });
  const facet = result.currentData?.facet;
  const source = typeof facet?.content === 'string' ? facet.content : '';
  const { text, isLocked, isDecrypting } = useDecryptedText(source);
  const title = typeof facet?.title === 'string' && facet.title ? facet.title : 'Plan';
  const [copied, setCopied] = useState(false);
  const timer = useRef<number | undefined>(undefined);
  const readable = Boolean(text) && !isLocked && !isDecrypting;
  const copy = async () => {
    try { await copyTextToClipboard(text); setCopied(true); } catch { setCopied(false); }
    window.clearTimeout(timer.current);
    timer.current = window.setTimeout(() => setCopied(false), 1500);
  };
  const download = () => {
    const url = URL.createObjectURL(new Blob([text], { type: 'text/markdown' }));
    const anchor = document.createElement('a');
    anchor.href = url;
    anchor.download = `plan-${plan.taskId}-attempt-${plan.attemptNo}.md`;
    document.body.appendChild(anchor);
    anchor.click();
    anchor.remove();
    URL.revokeObjectURL(url);
  };
  return (
    <div data-debug-id="plan-viewer" className="flex h-full min-h-0 w-full flex-col bg-canvas">
      <DocumentViewerHeader title={title} fallback="Plan" onClose={onClose} debugPrefix="plan-viewer">
        <IconButton data-debug-id="plan-viewer-copy-btn" icon={copied ? 'check' : 'copy'} label={copied ? 'Plan copied' : 'Copy plan'} disabled={!readable} onClick={() => void copy()} />
        <IconButton data-debug-id="plan-viewer-download-btn" icon="download" label="Download plan" disabled={!readable} onClick={download} />
      </DocumentViewerHeader>
      <div data-debug-id="plan-viewer-content" className="min-h-0 flex-1 overflow-auto">
        <div className="mx-auto w-full max-w-3xl px-4 pb-16 pt-6 sm:px-6">
          {result.isFetching && !source ? <Spinner size="lg" label="Loading plan" className="mx-auto mt-10" /> :
            !source ? <p role="status" className="mt-10 text-center text-sm text-muted">This plan is unavailable.</p> :
            isLocked ? <p role="status" className="mt-10 text-center text-sm text-muted">Unlock the vault to read this plan.</p> :
            <MarkdownBody data-debug-id="plan-viewer-markdown" source={text} className="text-primary" onArtifactClick={openArtifactPage} />}
        </div>
      </div>
    </div>
  );
}
