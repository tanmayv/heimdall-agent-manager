/**
 * The install dialog (docs/plans/skills-catalog-and-usage.md §6.5): "Who should get
 * this skill?" with four scopes, a target picker from the shared scope catalog, an
 * enabled switch and an optional revision pin. Applying upserts one install
 * (PUT /api/v1/skill-installs); an install at the same scope is updated in place.
 *
 * The "syncing N running agents" count comes with live sync (ticket T5); until then
 * the confirmation says only what is true now: new launches receive the skill.
 */
import React from 'react';
import {
  Alert,
  Button,
  Checkbox,
  Combobox,
  FormField,
  Modal,
  ModalBody,
  ModalFooter,
  Radio,
  ScopeCatalogNote,
  Text,
  scopeCatalogEmptyLabel,
  type ScopeCatalog,
  type ScopeDimKey,
} from '@ui';
import { apiErrorText } from '../../api/cookieFetch';
import { usePutSkillInstallMutation } from '../../api/endpoints/skills';
import type { SkillInstallScope } from '../../api/skillCatalog';

export const INSTALL_SCOPE_CHOICES: { value: SkillInstallScope; label: string; field: string; noun: string; dim?: ScopeDimKey }[] = [
  { value: 'global', label: 'All agents', field: '', noun: '' },
  { value: 'project', label: 'A project', field: 'Project', noun: 'projects', dim: 'projectIds' },
  { value: 'template', label: 'A role template', field: 'Role template', noun: 'role templates', dim: 'templateIds' },
  { value: 'agent', label: 'One agent', field: 'Agent', noun: 'agents', dim: 'agentIds' },
];

export interface SkillInstallDialogProps {
  open: boolean;
  slug: string;
  /** The skill's current revision, offered as the pin. */
  currentRevision: number;
  catalog: ScopeCatalog;
  onClose: () => void;
  /** Called after a successful install with the confirmation to show. */
  onInstalled: (message: string) => void;
}

export function SkillInstallDialog({ open, slug, currentRevision, catalog, onClose, onInstalled }: SkillInstallDialogProps) {
  const [scope, setScope] = React.useState<SkillInstallScope>('global');
  const [target, setTarget] = React.useState('');
  const [enabled, setEnabled] = React.useState(true);
  const [pin, setPin] = React.useState(false);
  const [error, setError] = React.useState('');
  const [putInstall, putState] = usePutSkillInstallMutation();

  React.useEffect(() => {
    if (!open) return;
    setScope('global');
    setTarget('');
    setEnabled(true);
    setPin(false);
    setError('');
  }, [open]);

  const choice = INSTALL_SCOPE_CHOICES.find((entry) => entry.value === scope) || INSTALL_SCOPE_CHOICES[0];
  const entry = choice.dim ? catalog[choice.dim] : null;
  const needsTarget = scope !== 'global';

  async function apply() {
    if (needsTarget && !target) {
      setError(`Choose ${choice.label.toLowerCase()}.`);
      return;
    }
    setError('');
    try {
      await putInstall({
        slug,
        scope_kind: scope,
        scope_id: needsTarget ? target : '',
        enabled,
        pinned_revision: pin ? currentRevision : 0,
      }).unwrap();
      onInstalled(enabled ? 'Installed. New agent launches receive this skill.' : 'Saved as turned off for this scope.');
      onClose();
    } catch (err) {
      setError(apiErrorText(err, "Couldn't install this skill."));
    }
  }

  if (!open) return null;
  return (
    <Modal open onOpenChange={(next) => { if (!next) onClose(); }} title="Who should get this skill?" size="md" data-debug-id="skill-install-dialog">
      <ModalBody>
        <div className="flex flex-col gap-4">
          <div role="radiogroup" aria-label="Install scope" className="grid gap-2 sm:grid-cols-2">
            {INSTALL_SCOPE_CHOICES.map((option) => (
              <Radio
                key={option.value}
                name="skill-install-scope"
                checked={scope === option.value}
                onChange={(next) => {
                  if (!next) return;
                  setScope(option.value);
                  setTarget('');
                  setError('');
                }}
                label={option.label}
                data-debug-id={`skill-install-scope-${option.value}`}
              />
            ))}
          </div>

          {entry && choice.dim ? (
            <FormField label={choice.field} required>
              <div className="w-full">
                <Combobox
                  options={entry.options}
                  value={target}
                  onChange={setTarget}
                  placeholder={`Choose ${choice.label.toLowerCase()}`}
                  searchPlaceholder={`Search ${choice.noun}…`}
                  loading={entry.loading}
                  emptyLabel={scopeCatalogEmptyLabel(entry, choice.noun)}
                  width="full"
                  debugId={`skill-install-target-${scope}`}
                />
                <ScopeCatalogNote entry={entry} noun={choice.noun} debugId={`skill-install-target-${scope}-state`} />
              </div>
            </FormField>
          ) : null}

          <div className="flex flex-col gap-2">
            <Checkbox checked={enabled} onChange={setEnabled} label="Enabled" data-debug-id="skill-install-enabled" />
            <Text role="caption" tone="muted">
              Turned off, this install is an exception: agents in this scope do not get the skill even when a broader install includes them.
            </Text>
            <Checkbox
              checked={pin}
              onChange={setPin}
              label={`Stay on revision ${currentRevision}`}
              disabled={currentRevision < 1}
              data-debug-id="skill-install-pin"
            />
          </div>

          {error ? <Alert tone="danger" title="Not installed" data-debug-id="skill-install-error">{error}</Alert> : null}
        </div>
      </ModalBody>
      <ModalFooter>
        <Button variant="secondary" data-debug-id="skill-install-cancel" onClick={onClose}>Cancel</Button>
        <Button variant="primary" loading={putState.isLoading} data-debug-id="skill-install-apply" onClick={() => void apply()}>
          Install
        </Button>
      </ModalFooter>
    </Modal>
  );
}

export default SkillInstallDialog;
