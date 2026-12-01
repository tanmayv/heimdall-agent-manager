/** Secret links: make, copy once, revoke, turn off all. The only sharing there is (docs/app-links.md). */
import { useState } from 'react';
import { useAppLinksQuery, type App, type AppPackage } from '../../api/endpoints/apps';
import { apiErrorText } from '../../api/cookieFetch';
import { createLink, revokeLink, turnOffAllLinks } from './appsClient';
import { envOf, exposedOf, linkExpiry, LINK_LIFETIMES, machinesOf, noLinkReason } from './appsModel';
import { LinkUrl } from './LinkUrl';
import { Notice } from './Notice';
import { ago } from './parts';
import { Badge, Button, FormField, Modal, Select, Text } from './ui';
import { useAppAction, useMachines, useNow, useToast } from './useApps';

function LinksBody({ app, pkg }: { app: App; pkg: AppPackage | undefined }) {
  const now = useNow();
  const toast = useToast();
  const { nameOf } = useMachines();
  const { busy, act } = useAppAction(app.app_id);
  const { busy: allBusy, act: actAll } = useAppAction('');
  const { data: links, isLoading, error } = useAppLinksQuery({ appId: app.app_id });
  const [lifetime, setLifetime] = useState(LINK_LIFETIMES[0].value);
  // The one place the URL is. It goes when it was copied, and when the dialog closes.
  const [url, setUrl] = useState('');
  const [problem, setProblem] = useState('');
  const [confirmingAll, setConfirmingAll] = useState(false);
  const env = envOf(app, 'prod');
  const exposed = exposedOf(pkg).map((p) => p.name).join(', ');
  const machines = machinesOf(env).map(nameOf).join(' and ');

  const create = async () => {
    setUrl('');
    setProblem('');
    const result = await act('create', () => createLink(app, LINK_LIFETIMES.find((l) => l.value === lifetime)!.hours));
    if (result.ok) setUrl(result.value.url);
    else setProblem((result as { message: string }).message);
  };
  const revoke = async (id: string) => {
    setProblem('');
    const result = await act(`revoke-${id}`, () => revokeLink(app, id), 'Link revoked');
    if (!result.ok) setProblem((result as { message: string }).message);
  };
  const turnOff = async () => {
    setConfirmingAll(false);
    setUrl('');
    setProblem('');
    const result = await actAll('off', turnOffAllLinks, 'All links turned off');
    if (!result.ok) setProblem((result as { message: string }).message);
  };

  return (
    <Modal.Body className="flex flex-col gap-5">
      <Notice tone="warning" title="Anyone who has a link can open this app">
        <ul className="m-0 flex list-disc flex-col gap-1 pl-4">
          <li>No sign-in is asked for. A link can be passed on, and what was opened may stay in a browser.</li>
          <li>They reach {exposed ? <strong>{exposed}</strong> : 'the exposed process'} only. They cannot start, stop, or see logs, data or settings.</li>
          <li>It runs on {machines || 'your machine'}, with your user&apos;s access.</li>
          <li>Traffic is not end-to-end encrypted. It passes through the Hub.</li>
        </ul>
      </Notice>
      {env?.url ? (
        <form className="flex flex-col gap-2 sm:flex-row sm:items-end" onSubmit={(e) => { e.preventDefault(); void create(); }}>
          <FormField label="The link works" className="flex-1">
            <Select width="full" value={lifetime} onChange={setLifetime} options={LINK_LIFETIMES.map(({ value, label }) => ({ value, label }))} data-debug-id="apps-share-lifetime" />
          </FormField>
          <Button type="submit" variant="primary" loading={busy === 'create'} disabled={busy !== ''} data-debug-id="apps-share-create-link">Create link</Button>
        </form>
      ) : <Notice tone="info" title="Apps have no addresses on this Hub">A link needs one. Whoever runs the Hub sets it up with --app-origin.</Notice>}
      {url ? <LinkUrl url={url} onCopied={() => { setUrl(''); toast('Link copied', 'It is not shown again.', 'success'); }} /> : null}
      {problem ? <Notice tone="danger" role="alert">{problem}</Notice> : null}
      <section className="flex flex-col gap-2" aria-label="Links of this app">
        <Text as="h3" role="title" className="m-0">Links of this app</Text>
        {error ? <Notice tone="danger">{apiErrorText(error)}</Notice> : null}
        {isLoading ? <Text role="body-sm" tone="muted">Loading…</Text> : null}
        {links && links.length === 0 ? <Text role="body-sm" tone="muted">None. Only you can open this app.</Text> : null}
        {links && links.length > 0 ? (
          <ul className="m-0 flex list-none flex-col divide-y divide-subtle p-0">
            {links.map((link) => (
              <li key={link.link_id} className="flex flex-wrap items-center justify-between gap-2 py-3" data-debug-id={`apps-link-${link.link_id}`}>
                <div className="flex min-w-0 flex-1 basis-48 flex-col gap-1">
                  <div className="flex flex-wrap items-center gap-2">
                    <Badge tone={link.state === 'active' ? 'success' : 'neutral'}>{{ active: 'Active', expired: 'Expired', revoked: 'Revoked' }[link.state]}</Badge>
                    <Text role="body-sm">Made {ago(Date.parse(link.created_at), now)}{link.state === 'active' ? `, ${linkExpiry(link, now)}` : ''}</Text>
                  </div>
                  <Text role="body-sm" tone="muted">{link.last_opened_at ? `Last opened ${ago(Date.parse(link.last_opened_at), now)}` : 'Not opened yet'}</Text>
                </div>
                {link.state === 'active' ? (
                  <Button variant="danger" size="sm" loading={busy === `revoke-${link.link_id}`} disabled={busy !== ''} onClick={() => void revoke(link.link_id)} data-debug-id={`apps-link-revoke-${link.link_id}`} aria-label={`Revoke the link made ${ago(Date.parse(link.created_at), now)}`}>Revoke</Button>
                ) : null}
              </li>
            ))}
          </ul>
        ) : null}
        <Text role="body-sm" tone="muted">A link&apos;s address is shown once, when it is made. Revoking is final; what is open closes within seconds.</Text>
      </section>
      <section className="flex flex-col items-start gap-2 border-t border-subtle pt-4" aria-label="All links">
        {confirmingAll ? (
          <>
            <Text role="body">Revoke every link of every app of yours? They cannot be brought back.</Text>
            <div className="flex flex-wrap gap-2">
              <Button variant="danger" onClick={() => void turnOff()} data-debug-id="apps-share-turn-off-confirm">Turn off all links</Button>
              <Button variant="ghost" onClick={() => setConfirmingAll(false)} data-debug-id="apps-share-turn-off-cancel">Cancel</Button>
            </div>
          </>
        ) : <Button variant="ghost" size="sm" loading={allBusy !== ''} onClick={() => setConfirmingAll(true)} data-debug-id="apps-share-turn-off">Turn off all links of all apps</Button>}
      </section>
    </Modal.Body>
  );
}

export function ShareDialog({ app, pkg, onClose }: { app: App; pkg: AppPackage | undefined; onClose: () => void }) {
  const reason = noLinkReason(pkg);
  return (
    <Modal className="apps-scope" open onOpenChange={(open) => { if (!open) onClose(); }} title={`Who can open ${app.name}`} size="md" data-debug-id="apps-share">
      {reason ? (
        <Modal.Body><Notice tone="info" title={pkg!.processes.length === 0 ? 'Scripts have no link' : 'This app has no link'}>{reason}</Notice></Modal.Body>
      ) : <LinksBody app={app} pkg={pkg} />}
      <Modal.Footer><Button variant="primary" onClick={onClose} data-debug-id="apps-share-done">Done</Button></Modal.Footer>
    </Modal>
  );
}
