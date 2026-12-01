/** Shows the link of an accepted card, once. Mounted by the shell. */
import { useEffect, useState } from 'react';
import { onAppLinkReveal } from '../../services/appLinkReveal';
import { LinkUrl } from './LinkUrl';
import { Notice } from './Notice';
import './apps.css';
import { Button, Modal } from './ui';
import { useToast } from './useApps';

export function AppLinkReveal() {
  const [url, setUrl] = useState('');
  const toast = useToast();
  useEffect(() => onAppLinkReveal(setUrl), []);
  if (!url) return null;
  return (
    <Modal className="apps-scope" open onOpenChange={(open) => { if (!open) setUrl(''); }} title="Your secret link" size="sm" data-debug-id="apps-link-reveal">
      <Modal.Body className="flex flex-col gap-3">
        <Notice tone="warning">Anyone who has it can open the app, without signing in. The agent that asked for it does not get it.</Notice>
        <LinkUrl url={url} onCopied={() => { setUrl(''); toast('Link copied', 'It is not shown again.', 'success'); }} />
      </Modal.Body>
      <Modal.Footer><Button variant="ghost" onClick={() => setUrl('')} data-debug-id="apps-link-reveal-close">Close</Button></Modal.Footer>
    </Modal>
  );
}
