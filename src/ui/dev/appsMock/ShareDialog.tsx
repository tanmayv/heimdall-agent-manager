/** Share dialog: private, specific people, secret link, public. */
import { useId, useState, type FormEvent } from 'react';
import { Badge, Button, Checkbox, FormField, Input, Modal, Panel, Radio, Select, Text } from '../../components/apps/ui';
import { Notice } from '../../components/apps/Notice';
import { isEmail, linkState, SHARE_MODE_LABEL } from './access';
import { ago, copyText, Mono } from './bits';
import { useApps } from './context';
import { APPS_DOMAIN } from './seed';
import type { App, SecretLink, ShareMode } from './types';

const HOUR = 3_600_000;
const LIFETIMES: Array<{ value: string; label: string; ms: number | null }> = [
  { value: '1h', label: '1 hour', ms: HOUR },
  { value: '1d', label: '1 day', ms: 24 * HOUR },
  { value: '7d', label: '7 days', ms: 7 * 24 * HOUR },
  { value: '30d', label: '30 days', ms: 30 * 24 * HOUR },
  { value: 'never', label: 'No expiry', ms: null },
];

const MODE_HELP: Record<ShareMode, string> = {
  private: 'Only you can open it. People and links are paused.',
  users: 'People you name, after they sign in to Ninjy.',
  link: 'Anyone who has an active link, without signing in.',
  public: 'Anyone on the internet who has or finds the address.',
};

export function exposedNames(app: App): string {
  return app.processes.filter((p) => p.exposed).map((p) => p.name).join(', ');
}

function Warnings({ app, mode }: { app: App; mode: 'link' | 'public' }) {
  const current = app.share.mode === mode;
  const title = mode === 'public'
    ? (current ? 'This app is public' : 'Before you make this public')
    : (current ? 'Link sharing is on' : 'Before you share a link');
  const exposed = app.processes.filter((p) => p.exposed);
  const machines = [...new Set(exposed.map((p) => p.machine))].join(' and ');
  return (
    <Notice tone="warning" title={title}>
      <ul className="m-0 flex list-disc flex-col gap-1 pl-4">
        <li>{mode === 'public' ? 'Anyone' : 'Anyone who gets the link'} can reach <strong>{exposedNames(app)}</strong>.</li>
        <li>It runs on your machine {machines}, with your user&apos;s access.</li>
        <li>Traffic is not end-to-end encrypted. It passes through the Hub.</li>
      </ul>
    </Notice>
  );
}

function PeopleSection({ app }: { app: App }) {
  const { state, dispatch, toast } = useApps();
  const [email, setEmail] = useState('');
  const [error, setError] = useState<string>();
  const add = (e: FormEvent) => {
    e.preventDefault();
    const value = email.trim().toLowerCase();
    if (!isEmail(value)) return setError('Enter an email address.');
    if (app.share.grants.some((g) => g.email === value)) return setError('Already on the list.');
    dispatch({ type: 'grant', appId: app.id, email: value });
    toast(`Added ${value}`);
    setEmail('');
    setError(undefined);
  };
  return (
    <section className="flex flex-col gap-3" aria-label="People">
      <Text as="h3" role="title" className="m-0">People</Text>
      <form onSubmit={add} noValidate className="flex flex-col gap-2 sm:flex-row sm:items-start">
        <FormField label="Email" error={error} className="flex-1" hint="In this mock, ben@example.com has an account. Any other address becomes an invite.">
          <Input type="email" value={email} onChange={(v) => { setEmail(v); setError(undefined); }} width="full" autoComplete="off" data-debug-id="apps-share-email" />
        </FormField>
        <Button type="submit" variant="secondary" className="sm:mt-5">Add</Button>
      </form>
      {app.share.grants.length === 0 ? <Text role="body-sm" tone="muted">Nobody added yet.</Text> : (
        <ul className="m-0 flex list-none flex-col divide-y divide-subtle p-0">
          {app.share.grants.map((g) => (
            <li key={g.id} className="flex flex-wrap items-center justify-between gap-2 py-2">
              <div className="min-w-0 flex-1 basis-40">
                <div className="flex flex-wrap items-center gap-2">
                  <Text role="body" className="break-all">{g.label}</Text>
                  {g.userId ? null : <Badge tone="pending">Invited</Badge>}
                </div>
                <Text as="p" role="body-sm" tone="muted" className="m-0 break-words">
                  {g.userId ? g.email : 'Gets access after signing in to Ninjy with this address.'}
                  {g.lastOpenedAt ? `, opened ${ago(g.lastOpenedAt, state.now)}` : ''}
                </Text>
              </div>
              <Button variant="ghost" size="sm" onClick={() => dispatch({ type: 'ungrant', appId: app.id, grantId: g.id })} aria-label={`Remove ${g.label}`}>Remove</Button>
            </li>
          ))}
        </ul>
      )}
      <Text role="body-sm" tone="muted">People can open the app. They cannot start, stop, or see logs, data or settings.</Text>
    </section>
  );
}

function expiryText(link: SecretLink, now: number): string {
  if (link.expiresAt === null) return 'no expiry';
  const hours = Math.max(1, Math.round((link.expiresAt - now) / HOUR));
  return hours < 48 ? `expires in ${hours}h` : `expires in ${Math.round(hours / 24)} days`;
}

function LinkSection({ app, fresh, onFresh, onLeave }: { app: App; fresh: Set<string>; onFresh: (known: string[]) => void; onLeave: () => void }) {
  const { state, dispatch, toast, viewAs } = useApps();
  const [lifetime, setLifetime] = useState('7d');
  const urlOf = (link: SecretLink) => `https://${app.urlLabel}.${APPS_DOMAIN}/?k=${link.token}`;
  return (
    <section className="flex flex-col gap-3" aria-label="Secret links">
      <Text as="h3" role="title" className="m-0">Secret links</Text>
      <div className="flex flex-col gap-2 sm:flex-row sm:items-end">
        <FormField label="Lasts for" className="flex-1">
          <Select width="full" value={lifetime} onChange={setLifetime} options={LIFETIMES.map(({ value, label }) => ({ value, label }))} />
        </FormField>
        <Button
          variant="secondary"
          data-debug-id="apps-share-create-link"
          onClick={() => {
            onFresh(app.share.links.map((l) => l.id));
            dispatch({ type: 'link-create', appId: app.id, lifetimeMs: LIFETIMES.find((l) => l.value === lifetime)!.ms });
          }}
        >
          Create link
        </Button>
      </div>
      {app.share.links.length === 0 ? <Text role="body-sm" tone="muted">No links yet.</Text> : (
        <ul className="m-0 flex list-none flex-col divide-y divide-subtle p-0">
          {app.share.links.map((link) => {
            const status = linkState(link, state.now);
            const tail = link.token.slice(-4);
            return (
              <li key={link.id} className="flex flex-col gap-2 py-3">
                <div className="flex flex-wrap items-center gap-2">
                  <Badge tone={status === 'active' ? 'success' : 'neutral'}>{{ active: 'Active', expired: 'Expired', revoked: 'Revoked' }[status]}</Badge>
                  <Text role="body-sm" tone="muted">
                    Link ending {tail}, created {ago(link.createdAt, state.now)}{status === 'active' ? `, ${expiryText(link, state.now)}` : ''}
                  </Text>
                </div>
                {fresh.has(link.id) && status === 'active' ? (
                  <div className="flex flex-col gap-2 rounded-[var(--radius-md)] border border-subtle bg-canvas p-3">
                    <Mono>{urlOf(link)}</Mono>
                    <div className="flex flex-wrap items-center gap-2">
                      <Button
                        variant="secondary"
                        size="sm"
                        onClick={async () => toast(await copyText(urlOf(link)) ? 'Copied (a mock address, it opens nothing)' : 'Copy is blocked here. Select the address instead.')}
                      >
                        Copy link
                      </Button>
                      <Text role="caption" tone="muted">Shown once. Copy it before you close this dialog.</Text>
                    </div>
                  </div>
                ) : null}
                <div className="flex flex-wrap gap-2">
                  {status === 'active' ? (
                    <>
                      <Button variant="danger" size="sm" onClick={() => dispatch({ type: 'link-revoke', appId: app.id, linkId: link.id })} aria-label={`Revoke link ending ${tail}`}>Revoke</Button>
                      <Button variant="ghost" size="sm" onClick={() => dispatch({ type: 'link-expire', appId: app.id, linkId: link.id })} aria-label={`Expire link ending ${tail} now`}>Expire now</Button>
                    </>
                  ) : null}
                  <Button variant="ghost" size="sm" onClick={() => { onLeave(); viewAs('signed-out', `#/visit/${app.id}?link=${link.token}`); }} aria-label={`Demo: visit with link ending ${tail}`}>Demo: visit with this link</Button>
                </div>
              </li>
            );
          })}
        </ul>
      )}
    </section>
  );
}

function ShareBody({ app, onClose }: { app: App; onClose: () => void }) {
  const { dispatch, toast } = useApps();
  const groupName = useId();
  const [choice, setChoice] = useState<ShareMode>(app.share.mode);
  const [understood, setUnderstood] = useState(false);
  // Links that existed before this dialog created one are never shown in full again.
  const [knownLinks, setKnownLinks] = useState<Set<string>>(() => new Set(app.share.links.map((l) => l.id)));
  const fresh = new Set(app.share.links.map((l) => l.id).filter((id) => !knownLinks.has(id)));
  const staged = choice !== app.share.mode;
  const needsWarning = staged && (choice === 'link' || choice === 'public');
  const applyMode = (mode: ShareMode) => {
    dispatch({ type: 'share-mode', appId: app.id, mode });
    setUnderstood(false);
    toast(`${app.name}: ${SHARE_MODE_LABEL[mode].toLowerCase()}`);
  };
  const choose = (mode: ShareMode) => {
    setChoice(mode);
    setUnderstood(false);
    // Narrowing access is immediate; widening it to strangers is staged behind the warnings.
    if ((mode === 'private' || mode === 'users') && mode !== app.share.mode) applyMode(mode);
  };
  return (
    <>
      <Modal.Body className="flex flex-col gap-6">
        <div role="radiogroup" aria-label="Who can open this app" className="flex flex-col gap-3">
          {(Object.keys(SHARE_MODE_LABEL) as ShareMode[]).map((mode) => (
            <Radio
              key={mode}
              name={groupName}
              checked={choice === mode}
              onChange={() => choose(mode)}
              label={(
                <span className="flex flex-col">
                  <span className="text-body text-primary">
                    {SHARE_MODE_LABEL[mode]}{app.share.mode === mode ? <span className="text-muted"> (current)</span> : null}
                  </span>
                  <span className="text-body-sm text-muted">{MODE_HELP[mode]}</span>
                </span>
              )}
            />
          ))}
        </div>
        {choice === 'link' || choice === 'public' ? <Warnings app={app} mode={choice} /> : null}
        {needsWarning ? (
          <div className="flex flex-col items-start gap-3">
            {choice === 'public' ? <Checkbox checked={understood} onChange={setUnderstood} label="I understand that anyone can open this app" /> : null}
            <Button
              variant="primary"
              disabled={choice === 'public' && !understood}
              data-debug-id="apps-share-apply"
              onClick={() => applyMode(choice)}
            >
              {choice === 'public' ? 'Make public' : 'Turn on link sharing'}
            </Button>
          </div>
        ) : null}
        {!staged && app.share.mode === 'link' ? (
          <LinkSection
            app={app}
            fresh={fresh}
            onFresh={(ids) => setKnownLinks(new Set(ids))}
            onLeave={onClose}
          />
        ) : null}
        {!staged && (app.share.mode === 'users' || app.share.mode === 'link') ? <PeopleSection app={app} /> : null}
        {!staged && app.share.mode === 'public' ? (
          <div className="flex flex-col items-start gap-2">
            <Mono>{`https://${app.urlLabel}.${APPS_DOMAIN}`}</Mono>
            <Button variant="secondary" size="sm" onClick={() => choose('private')}>Make private</Button>
          </div>
        ) : null}
        <Panel padding="sm" tone="sunken">
          <Text as="p" role="body-sm" tone="muted" className="m-0">
            Reachable: {exposedNames(app)}. Internal only: {app.processes.filter((p) => !p.exposed).map((p) => p.name).join(', ') || 'nothing'}.
          </Text>
        </Panel>
      </Modal.Body>
      <Modal.Footer><Button variant={needsWarning ? 'ghost' : 'primary'} onClick={onClose}>{needsWarning ? 'Cancel' : 'Done'}</Button></Modal.Footer>
    </>
  );
}

export function ShareDialog({ app, onClose }: { app: App; onClose: () => void }) {
  return (
    <Modal open onOpenChange={(open) => { if (!open) onClose(); }} title={`Share ${app.name}`} size="md" data-debug-id="apps-share">
      {app.kind === 'script' ? (
        <>
          <Modal.Body className="flex flex-col gap-3">
            <Notice tone="info" title="Scripts cannot be shared">
              Sharing lets someone open an app. A script has no page to open, so it stays private to you in this version.
            </Notice>
          </Modal.Body>
          <Modal.Footer><Button variant="primary" onClick={onClose}>Done</Button></Modal.Footer>
        </>
      ) : <ShareBody app={app} onClose={onClose} />}
    </Modal>
  );
}
