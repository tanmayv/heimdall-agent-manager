/**
 * "Convert to catalog skill" (docs/plans/skills-catalog-and-usage.md §2.1, §2.6;
 * ticket T9). Copies a memory skill's sealed text into a new catalog skill under a
 * name the user chooses, installs it, and archives the memory, in one request.
 * ------------------------------------------------------------------
 * When the memory's targeting maps to installs exactly (§2.6 automatic rows) the
 * dialog pre-fills them and sends `keep_targeting`; the user may still choose other
 * scopes. Otherwise (an AND across targets, or a bridge limit) it explains why and
 * the user must choose at least one scope before converting.
 */
import React from 'react';
import {
  Alert,
  Button,
  Combobox,
  FormField,
  IconButton,
  Input,
  Modal,
  ModalBody,
  ModalFooter,
  Radio,
  ScopeCatalogNote,
  Text,
  scopeCatalogEmptyLabel,
  type ScopeCatalog,
} from '@ui';
import { apiErrorText } from '../../api/cookieFetch';
import { useGetMemoryQuery } from '../../api/endpoints/memory';
import { useConvertSkillMutation } from '../../api/endpoints/skills';
import type { SkillDetail, SkillInstallScope } from '../../api/skillCatalog';
import { maskVaultArmored } from '../../utils/vaultContent';
import { useDecryptedText } from '../vault/VaultText';
import { INSTALL_SCOPE_CHOICES } from './SkillInstallDialog';
import {
  addConvertScope,
  convertPlan,
  convertRequestBody,
  convertValidation,
  initialConvertState,
  removeConvertScope,
  suggestConvertSlug,
  targetingSummary,
  type ConvertDialogState,
  type MemoryTargeting,
} from './skillConvert';
import { scopePhrase, validateSkillSlug, type ScopeNamer } from './skillModel';

export interface SkillConvertDialogProps {
  open: boolean;
  /** The memory skill (source memory, no skill_id); source_ref is the memory id. */
  skill: SkillDetail;
  catalog: ScopeCatalog;
  nameOf: ScopeNamer;
  takenSlugs: ReadonlySet<string>;
  builtinSlugs: ReadonlySet<string>;
  onClose: () => void;
  onConverted: (detail: SkillDetail) => void;
}

const EMPTY_TARGETING: MemoryTargeting = { agentIds: [], projectIds: [], templateIds: [], bridgeIds: [] };

export function SkillConvertDialog({ open, skill, catalog, nameOf, takenSlugs, builtinSlugs, onClose, onConverted }: SkillConvertDialogProps) {
  const memoryId = skill.source_ref;
  const memoryQuery = useGetMemoryQuery({ memoryId }, { skip: !open || !memoryId });
  // While the vault is locked the title is a placeholder: suggest from the id instead.
  const decryptedTitle = useDecryptedText(skill.title);
  const title = decryptedTitle.isLocked ? '' : maskVaultArmored(decryptedTitle.text).trim();
  const targeting: MemoryTargeting = React.useMemo(() => {
    const m = memoryQuery.data;
    if (!m) return EMPTY_TARGETING;
    return { agentIds: m.agentIds || [], projectIds: m.projectIds || [], templateIds: m.templateIds || [], bridgeIds: m.bridgeIds || [] };
  }, [memoryQuery.data]);
  const plan = React.useMemo(() => convertPlan(targeting), [targeting]);

  const [slug, setSlug] = React.useState('');
  const [slugTouched, setSlugTouched] = React.useState(false);
  const [state, setState] = React.useState<ConvertDialogState>(() => initialConvertState(plan));
  const [pickKind, setPickKind] = React.useState<SkillInstallScope>('global');
  const [pickTarget, setPickTarget] = React.useState('');
  const [submitted, setSubmitted] = React.useState(false);
  const [error, setError] = React.useState('');
  const [convert, convertState] = useConvertSkillMutation();

  // Re-seed whenever the dialog opens or the memory's targeting arrives.
  React.useEffect(() => {
    if (!open) return;
    setState(initialConvertState(plan));
    setPickKind('global');
    setPickTarget('');
    setSubmitted(false);
    setError('');
  }, [open, plan]);
  React.useEffect(() => {
    if (open && !slugTouched) setSlug(suggestConvertSlug(title, memoryId));
  }, [open, title, memoryId, slugTouched]);

  const slugError = validateSkillSlug(slug, takenSlugs, builtinSlugs);
  const validation = convertValidation(slug, state, takenSlugs, builtinSlugs);
  const memoryNamer = (kind: 'agent' | 'project' | 'template', id: string) => nameOf(kind, id);
  const choice = INSTALL_SCOPE_CHOICES.find((entry) => entry.value === pickKind) || INSTALL_SCOPE_CHOICES[0];
  const pickEntry = choice.dim ? catalog[choice.dim] : null;

  async function submit() {
    setSubmitted(true);
    setError('');
    if (validation) return;
    try {
      const detail = await convert({ memSlug: skill.slug, memoryId, body: convertRequestBody(slug, state) }).unwrap();
      onConverted(detail);
    } catch (err) {
      setError(apiErrorText(err, "Couldn't convert this skill."));
    }
  }

  function addPicked() {
    const next = addConvertScope(state.scopes, { scope_kind: pickKind, scope_id: pickKind === 'global' ? '' : pickTarget });
    setState({ ...state, mode: 'choose', scopes: next });
    setPickTarget('');
  }

  if (!open) return null;
  return (
    <Modal open onOpenChange={(next) => { if (!next) onClose(); }} title="Convert to an added skill" size="md" data-debug-id="skill-convert-dialog">
      <ModalBody>
        <div className="flex flex-col gap-4">
          <Text role="body">
            The skill moves to the catalog, where you can edit it, keep revisions and choose who gets it. Its text stays sealed. The memory is archived, and its usage history stays on the archived memory skill.
          </Text>

          <FormField label="Name" required hint="The name is visible to the Hub; everything else is sealed." error={submitted || slugTouched ? slugError : ''}>
            <Input
              value={slug}
              onChange={(next) => { setSlugTouched(true); setSlug(next.trim().toLowerCase()); }}
              width="full"
              data-debug-id="skill-convert-slug"
            />
          </FormField>

          <section className="flex flex-col gap-2" aria-label="Who gets it">
            <Text as="div" role="title">Who gets it</Text>
            {memoryQuery.isLoading ? <Text role="body-sm" tone="muted" data-debug-id="skill-convert-loading">Reading the memory’s targeting…</Text> : null}
            {memoryQuery.error ? (
              <Alert tone="danger" title="Couldn't read the memory" data-debug-id="skill-convert-memory-error">{apiErrorText(memoryQuery.error)}</Alert>
            ) : null}
            <Text role="body-sm" tone="muted" data-debug-id="skill-convert-targeting">
              Now: {targetingSummary(targeting, memoryNamer)}
            </Text>

            {plan.automatic === false ? (
              <Alert tone="warning" title="Choose where to install it" data-debug-id={`skill-convert-not-automatic-${plan.reason}`}>
                {plan.message}
              </Alert>
            ) : (
              <div role="radiogroup" aria-label="Installs" className="flex flex-col gap-2">
                <Radio
                  name="skill-convert-mode"
                  checked={state.mode === 'keep'}
                  onChange={(next) => { if (next) setState(initialConvertState(plan)); }}
                  label={`Keep the same reach: ${plan.scopes.map((s) => scopePhrase(s.scope_kind, s.scope_id, nameOf)).join(' or ')}`}
                  data-debug-id="skill-convert-mode-keep"
                />
                <Radio
                  name="skill-convert-mode"
                  checked={state.mode === 'choose'}
                  onChange={(next) => { if (next) setState({ ...state, mode: 'choose' }); }}
                  label="Choose other scopes"
                  data-debug-id="skill-convert-mode-choose"
                />
              </div>
            )}

            {state.mode === 'choose' ? (
              <div className="flex flex-col gap-3" data-debug-id="skill-convert-scopes">
                {state.scopes.length ? (
                  <ul className="m-0 flex list-none flex-col gap-1 p-0">
                    {state.scopes.map((scope) => (
                      <li key={`${scope.scope_kind}:${scope.scope_id}`} className="flex items-center justify-between gap-2 rounded-[var(--radius-md)] border border-subtle px-3 py-1.5">
                        <Text as="span" role="body-sm">{capitalise(scopePhrase(scope.scope_kind, scope.scope_id, nameOf))}</Text>
                        <IconButton
                          icon="close"
                          size="sm"
                          label="Remove"
                          data-debug-id={`skill-convert-scope-remove-${scope.scope_kind}-${scope.scope_id || 'all'}`}
                          onClick={() => setState({ ...state, scopes: removeConvertScope(state.scopes, scope) })}
                        />
                      </li>
                    ))}
                  </ul>
                ) : (
                  <Text role="body-sm" tone="muted" data-debug-id="skill-convert-scopes-empty">No scopes chosen yet.</Text>
                )}
                <div role="radiogroup" aria-label="Scope to add" className="grid gap-2 sm:grid-cols-2">
                  {INSTALL_SCOPE_CHOICES.map((option) => (
                    <Radio
                      key={option.value}
                      name="skill-convert-pick"
                      checked={pickKind === option.value}
                      onChange={(next) => { if (next) { setPickKind(option.value); setPickTarget(''); } }}
                      label={option.label}
                      data-debug-id={`skill-convert-pick-${option.value}`}
                    />
                  ))}
                </div>
                {pickEntry && choice.dim ? (
                  <div className="w-full">
                    <Combobox
                      options={pickEntry.options}
                      value={pickTarget}
                      onChange={setPickTarget}
                      placeholder={`Choose ${choice.label.toLowerCase()}`}
                      searchPlaceholder={`Search ${choice.noun}…`}
                      loading={pickEntry.loading}
                      emptyLabel={scopeCatalogEmptyLabel(pickEntry, choice.noun)}
                      width="full"
                      debugId={`skill-convert-pick-target-${pickKind}`}
                    />
                    <ScopeCatalogNote entry={pickEntry} noun={choice.noun} debugId={`skill-convert-pick-target-${pickKind}-state`} />
                  </div>
                ) : null}
                <div>
                  <Button size="sm" variant="secondary" disabled={pickKind !== 'global' && !pickTarget} data-debug-id="skill-convert-scope-add" onClick={addPicked}>
                    Add scope
                  </Button>
                </div>
              </div>
            ) : null}
          </section>

          {submitted && validation && !slugError ? (
            <Alert tone="warning" title="Not ready yet" data-debug-id="skill-convert-validation">{validation}</Alert>
          ) : null}
          {error ? <Alert tone="danger" title="Not converted" data-debug-id="skill-convert-error">{error}</Alert> : null}
        </div>
      </ModalBody>
      <ModalFooter>
        <Button variant="secondary" data-debug-id="skill-convert-cancel" onClick={onClose}>Cancel</Button>
        <Button variant="primary" loading={convertState.isLoading} disabled={memoryQuery.isLoading} data-debug-id="skill-convert-confirm" onClick={() => void submit()}>
          Convert
        </Button>
      </ModalFooter>
    </Modal>
  );
}

function capitalise(text: string): string {
  return text ? text[0].toUpperCase() + text.slice(1) : text;
}

export default SkillConvertDialog;
