import { useEffect, useState, type FormEvent } from 'react';
import type { App } from '../../api/endpoints/apps';
import { apiErrorText } from '../../api/cookieFetch';
import { deleteApp, previewAppDeletion, type AppDeletePreview } from './appsClient';
import { APPS_ROUTE } from './appsModel';
import { Notice } from './Notice';
import { Button, FormField, Input, Modal, Text } from './ui';
import { useAppAction } from './useApps';

export function DeleteAppDialog({ app, onClose }: { app: App; onClose: () => void }) {
  const { act, busy } = useAppAction(app.app_id);
  const [plan, setPlan] = useState<AppDeletePreview>();
  const [typed, setTyped] = useState('');
  const [problem, setProblem] = useState('');
  const [loading, setLoading] = useState(true);
  const [attempt, retryPreview] = useState(0);

  useEffect(() => {
    const controller = new AbortController();
    setLoading(true);
    void previewAppDeletion(app.app_id, controller.signal).then(
      (preview) => { if (!controller.signal.aborted) setPlan(preview); },
      (error) => { if (!controller.signal.aborted) setProblem(apiErrorText(error)); },
    ).finally(() => { if (!controller.signal.aborted) setLoading(false); });
    return () => controller.abort();
  }, [app.app_id, attempt]);

  async function submit(event: FormEvent) {
    event.preventDefault();
    if (!plan || typed !== plan.slug || busy || loading) return;
    setProblem('');
    const result = await act('delete', () => deleteApp(plan, typed), 'App deleted');
    if (result.ok === true) {
      window.location.hash = APPS_ROUTE;
      onClose();
    } else {
      setProblem(result.message);
      setPlan(undefined);
      retryPreview((n) => n + 1);
    }
  }

  return (
    <Modal className="apps-scope" open onOpenChange={(open) => { if (!open && !busy) onClose(); }} title={`Delete ${app.name}?`} size="sm" data-debug-id="apps-delete-dialog">
      <form onSubmit={(event) => void submit(event)}>
        <Modal.Body className="flex flex-col gap-3">
          <Notice tone="danger">This permanently removes the app, its volumes, secrets, links and run history. The project, repository and manifest file stay.</Notice>
          {plan?.volumes?.some((item) => item.removed) || plan?.grants?.some((item) => item.removed) ? (
            <Notice tone="warning">Records for removed machines will be forgotten. Data on those machines cannot be erased from here.</Notice>
          ) : null}
          {loading ? <Text role="body-sm" tone="muted">Checking which apps reuse its secrets…</Text> : null}
          {plan?.references?.length ? (
            <Notice tone="warning" title="Secrets will be unset in these apps">
              <ul className="list-disc pl-5">
                {plan.references.map(({ app_id, slug, env, name }) => <li key={`${app_id}/${env}/${name}`}>{slug} ({env}) — {name}</li>)}
              </ul>
            </Notice>
          ) : null}
          <FormField label={`Type ${plan?.slug ?? app.slug} to confirm`}>
            <Input value={typed} onChange={setTyped} width="full" autoComplete="off" data-debug-id="apps-delete-confirm" />
          </FormField>
          {problem ? <Notice tone="danger" role="alert">{problem}</Notice> : null}
          <div className="flex flex-wrap justify-end gap-2">
            <Button type="button" variant="ghost" disabled={Boolean(busy)} onClick={onClose}>Close</Button>
            {!loading && !plan ? <Button type="button" variant="secondary" onClick={() => retryPreview((n) => n + 1)}>Reload preview</Button> : null}
            <Button type="submit" variant="danger" loading={busy === 'delete'} disabled={loading || !plan || typed !== plan.slug || Boolean(busy)} data-debug-id="apps-delete-action">Delete app</Button>
          </div>
        </Modal.Body>
      </form>
    </Modal>
  );
}
