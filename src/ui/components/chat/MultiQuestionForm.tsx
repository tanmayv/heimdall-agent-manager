import { useEffect, useRef, useState } from 'react';
import type { VaultKeyring } from '../../utils/vaultKeyring';
import { apiErrorText } from '../../api/cookieFetch';
import { buildQuestionSubmission, decryptQuestionGroup, readQuestionDraft, type QuestionDraft, type QuestionGroup, type QuestionSubmission } from './multiQuestion';

/** What a form holds. A caller that may unmount the form keeps this, so a half-filled or refused answer survives. */
export type QuestionFormMemory = { draft: QuestionDraft; pending: QuestionSubmission | null; retryKey: string };

export const newQuestionFormMemory = (): QuestionFormMemory => ({ draft: {}, pending: null, retryKey: crypto.randomUUID() });

/** The hub answered and saved nothing. A lost, timed-out or failed request may have been saved: only the same one may be sent again. */
function refused(err: any): boolean {
  const status = err?.originalStatus ?? err?.status;
  return typeof status === 'number' && status >= 400 && status < 500 && status !== 408 && status !== 425 && status !== 429;
}

/** One source owns one draft and retry key. The parent keys this by conversation/source. */
export default function MultiQuestionForm({ group, eligible, answered, vaultKey, debugPrefix, onSubmit, memory, otherLabel }: {
  group: QuestionGroup;
  eligible: boolean;
  answered?: boolean;
  vaultKey: VaultKeyring | null;
  debugPrefix: string;
  onSubmit: (submission: QuestionSubmission) => Promise<unknown>;
  memory?: QuestionFormMemory;
  /** Puts the typed answer behind a button with this label. */
  otherLabel?: string;
}) {
  const [resolved, setResolved] = useState<{ source: QuestionGroup; key: VaultKeyring | null; group: QuestionGroup } | null>(null);
  const [draft, setDraft] = useState<QuestionDraft>(memory?.draft ?? {});
  // Once a question is typed it stays a text field: swapping it for the button mid-edit would drop the focus.
  const [typing, setTyping] = useState<readonly string[]>(() => group.questions.map((q) => q.id).filter((id) => readQuestionDraft(memory?.draft ?? {}, id).customText));
  const [opened, setOpened] = useState('');
  const [error, setError] = useState('');
  const [sending, setSending] = useState(false);
  const [sent, setSent] = useState(false);
  const [stale, setStale] = useState(false);
  const inFlight = useRef(false);
  const [kept] = useState(() => memory ?? newQuestionFormMemory());
  const pending = useRef<QuestionSubmission | null>(kept.pending);
  const form = useRef<HTMLFormElement>(null);
  /** The control in use; one that goes away keeps it, one the user leaves clears it. */
  const inUse = useRef('');
  useEffect(() => {
    let current = true;
    decryptQuestionGroup(group, vaultKey).then((value) => {
      if (current) setResolved({ source: group, key: vaultKey, group: value });
    }).catch(() => { if (current) setResolved(null); });
    return () => { current = false; };
  }, [group, vaultKey]);
  // Never render a previous key's plaintext during a lock or source replacement.
  const plain = resolved?.source === group && resolved.key === vaultKey ? resolved.group : null;
  const complete = answered || sent;
  const interactive = eligible && !complete && !stale && Boolean(vaultKey);
  const frozen = sending || Boolean(pending.current);
  useEffect(() => {
    // Sending disables the controls, and a message that is read again takes them away for a moment: both drop the focus.
    if (!interactive || sending || !inUse.current || document.activeElement !== document.body) return;
    const control = Array.from(form.current?.elements ?? []).find((el) => (el as HTMLElement).dataset.debugId === inUse.current) as HTMLElement | undefined;
    control?.focus();
    if (control?.tagName === 'TEXTAREA') (control as HTMLTextAreaElement).setSelectionRange(1e9, 1e9);
  }, [interactive, sending, plain]);

  if (!plain) return <div role="status" data-debug-id={`${debugPrefix}-locked`} className="mt-3 text-sm text-muted">🔒 Unlock Vault to read these questions.</div>;
  const change = (id: string, value: QuestionDraft[string]) => {
    kept.draft = { ...kept.draft, [id]: value };
    setDraft(kept.draft);
    setError('');
  };
  const submit = async () => {
    if (!interactive || inFlight.current) return;
    try {
      pending.current ||= buildQuestionSubmission(plain, draft, kept.retryKey);
      kept.pending = pending.current;
    } catch (err) { setError(apiErrorText(err)); return; }
    inFlight.current = true;
    setSending(true);
    setError('');
    try {
      await onSubmit(pending.current);
      setSent(true);
    } catch (err: any) {
      if (err?.code === 'question_stale' || err?.code === 'question_answered') setStale(true);
      else if (refused(err)) {
        // Nothing was saved, so the answers can be corrected and sent as a new request.
        pending.current = null;
        kept.pending = null;
        kept.retryKey = crypto.randomUUID();
      }
      setError(apiErrorText(err, 'Could not send answers. Retry to send the same answers.'));
    } finally { inFlight.current = false; setSending(false); }
  };
  return <form ref={form} onFocus={(event) => { inUse.current = (event.target as HTMLElement).dataset.debugId ?? ''; }} onBlur={(event) => { if (event.relatedTarget) inUse.current = ''; }} data-debug-id={`${debugPrefix}-form`} className="mt-3 min-w-0 space-y-4 rounded-xl border border-subtle bg-surface p-3 sm:p-4" onSubmit={(event) => { event.preventDefault(); void submit(); }}>
    {plain.questions.map((q) => {
      const value = readQuestionDraft(draft, q.id);
      return <fieldset key={q.id} disabled={!interactive || frozen} className="min-w-0 space-y-2">
        <legend className="mb-2 whitespace-pre-wrap font-medium">{q.text}</legend>
        {interactive ? <>
          {q.options.map((o) => <label key={o.id} data-debug-id={`${debugPrefix}-question-${q.id}-choice-${o.id}`} className="flex min-h-11 cursor-pointer items-center gap-3 rounded-lg border border-subtle px-3 py-2 has-[:checked]:border-accent has-[:checked]:bg-accent/10">
            <input type={q.selection_mode === 'multiple' ? 'checkbox' : 'radio'} name={`${debugPrefix}-${q.id}`} value={o.id}
              data-debug-id={`${debugPrefix}-question-${q.id}-option-${o.id}`} checked={value.optionIds.includes(o.id)}
              onChange={() => change(q.id, { customText: '', optionIds: q.selection_mode === 'multiple' ? (value.optionIds.includes(o.id) ? value.optionIds.filter((id) => id !== o.id) : [...value.optionIds, o.id]) : [o.id] })} />
            <span className="min-w-0 whitespace-pre-wrap break-words">{o.label}</span>
          </label>)}
          {otherLabel && !typing.includes(q.id) ? (
            <button type="button" data-debug-id={`${debugPrefix}-question-${q.id}-other`} onClick={() => { setOpened(q.id); setTyping((ids) => [...ids, q.id]); }}
              className="min-h-11 rounded-lg border border-subtle px-3 py-2 text-left text-sm text-muted hover:text-primary">{otherLabel}</button>
          ) : <label className="block space-y-1 text-sm text-muted">
            <span>Or write a custom answer</span>
            <textarea data-debug-id={`${debugPrefix}-question-${q.id}-custom`} autoFocus={opened === q.id} onFocus={() => setOpened('')} value={value.customText} rows={2} maxLength={8192}
              onChange={(event) => change(q.id, { optionIds: [], customText: event.target.value })}
              className="min-h-11 w-full rounded-lg border border-subtle bg-canvas px-3 py-2 text-primary focus-visible:shadow-focus" />
          </label>}
        </> : <div className="space-y-1 text-muted">
          <ul className="list-inside list-disc">{q.options.map((o) => <li key={o.id} className="whitespace-pre-wrap">{o.label}</li>)}</ul>
          {value.customText || value.optionIds.length ? <p className="whitespace-pre-wrap text-primary">Your answer: {value.customText || q.options.filter((o) => value.optionIds.includes(o.id)).map((o) => o.label).join(', ')}</p> : null}
        </div>}
      </fieldset>;
    })}
    {complete ? <p role="status" data-debug-id={`${debugPrefix}-answered`} className="text-sm text-muted">Answers submitted.</p> : !interactive ? <p role="status" className="text-sm text-muted">{!vaultKey ? 'Unlock Vault to answer.' : 'This question is no longer accepting answers.'}</p> : <button type="submit" disabled={sending} data-debug-id={`${debugPrefix}-submit`} className="min-h-11 w-full rounded-lg bg-accent px-4 py-2 font-medium text-accent-fg disabled:opacity-50 sm:w-auto">{sending ? 'Sending answers…' : pending.current ? 'Retry answers' : 'Submit all answers'}</button>}
    {error ? <p role="alert" data-debug-id={`${debugPrefix}-error`} className="text-sm text-danger">{error}{pending.current && !stale ? ' Your draft is preserved; retry sends the same answers.' : ''}</p> : null}
  </form>;
}
