import React, { useId } from 'react';
import { Alert, Checkbox, Radio, Text } from '@ui';
import { mcpCommonLevel, mcpLevelsAt, type McpAccessLevel, type McpAccessPreset, type McpAreaLevels, type McpOffer } from '../../utils/mcpConsentAccess';

export interface McpAccessChoice { preset: McpAccessPreset; levels: McpAreaLevels; claims: boolean }

// The controls sit on a raised panel, where the default hairline is too faint to see.
const BOX_EDGE = '[&>input:not(:checked)]:border-[color:var(--color-text-faint)]';

const LEVEL_LABEL: Record<McpAccessLevel, string> = { off: 'Off', read: 'Read', write: 'Write' };

function LevelPicker({ id, label, levels, value, disabled, onChange }: {
  id: string; label: string; levels: McpAccessLevel[]; value: McpAccessLevel | null; disabled: boolean; onChange: (level: McpAccessLevel) => void;
}) {
  return <span role="group" aria-label={label} className="flex shrink-0 rounded-[var(--radius-md)] bg-strong p-0.5">
    {levels.map((level) => <button
      key={level} type="button" aria-pressed={value === level} disabled={disabled} onClick={() => onChange(level)}
      data-debug-id={`mcp-consent-area-${id}-${level}`}
      className={`h-9 min-w-[3.25rem] rounded-[var(--radius-sm)] px-2.5 text-label outline-none transition duration-fast focus-visible:shadow-focus disabled:cursor-not-allowed disabled:opacity-50 ${value === level ? 'bg-[var(--color-text-primary)] text-[color:var(--color-canvas)]' : 'text-muted hover:text-primary'}`}
    >{LEVEL_LABEL[level]}</button>)}
  </span>;
}

function Row({ label, hint, strong, children }: { label: string; hint?: string; strong?: boolean; children: React.ReactNode }) {
  return <span className="flex min-h-[3.25rem] items-center justify-between gap-3 border-b border-subtle py-1 last:border-b-0">
    <span className="min-w-0">
      <Text as="span" role={strong ? 'title' : 'body'} className="block">{label}</Text>
      {hint && <Text as="span" role="label" tone="muted" className="block">{hint}</Text>}
    </span>
    {children}
  </span>;
}

/** "What can it do?": two presets, or a level for each requested area. */
export function McpConsentAccess({ offer, value, disabled, onChange }: {
  offer: McpOffer; value: McpAccessChoice; disabled: boolean; onChange: (value: McpAccessChoice) => void;
}) {
  const name = useId();
  const what = offer.complete ? 'everything' : 'all it asks for';
  const options: { preset: McpAccessPreset; title: string; body: string }[] = [
    ...(offer.canRead ? [{ preset: 'read' as const, title: `Read ${what}`, body: offer.complete ? 'See your chains, tasks, chats, knowledge and the rest. Changes nothing.' : 'See your chains and the areas it asks for. Changes nothing.' }] : []),
    ...(offer.canWrite ? [{ preset: 'write' as const, title: `Read and write ${what}`, body: offer.complete ? 'Also change your work, message coordinators as you, and run agents and scripts on your machines.' : 'Also make changes as you. Choose by area to see which.' }] : []),
    { preset: 'custom', title: 'Choose by area', body: 'Set read or write for each area. Reading chains is always on.' },
  ];
  const pick = (preset: McpAccessPreset) => {
    if (preset !== 'custom' || value.preset === 'custom') { onChange({ ...value, preset }); return; }
    // Start the list from the choice being left, so opening it changes nothing.
    onChange({ preset, levels: mcpLevelsAt(offer, value.preset), claims: offer.claims && value.preset === 'write' });
  };
  const allLevels = (['off', 'read', 'write'] as const).filter((level) => offer.areas.some((area) => area.levels.includes(level)));
  const tasksWritable = value.levels.tasks === 'write';
  return <fieldset className="min-w-0" disabled={disabled} data-debug-id="mcp-consent-access">
    <legend className="mb-3"><Text as="span" role="title">What can it do?</Text></legend>
    <div className="overflow-hidden rounded-[var(--radius-lg)] border border-subtle bg-surface-raised">
      {options.map((option) => <label key={option.preset} className={`flex cursor-pointer gap-3 border-t border-subtle px-4 py-3.5 first:border-t-0 ${value.preset === option.preset ? 'bg-neutral-soft' : ''}`}>
        <Radio name={name} checked={value.preset === option.preset} disabled={disabled} onChange={() => pick(option.preset)} className={`mt-0.5 self-start ${BOX_EDGE}`} data-debug-id={`mcp-consent-access-${option.preset}`} />
        <span className="min-w-0">
          <Text as="span" role="title" className="block">{option.title}</Text>
          <Text as="span" role="body-sm" tone="muted" className="block">{option.body}</Text>
        </span>
      </label>)}
      {value.preset === 'custom' && <div className="border-t border-subtle px-4 py-1" data-debug-id="mcp-consent-areas">
        {offer.areas.length > 1 && <Row strong label="Everything" hint={offer.canRead && allLevels.includes('write') ? 'Write includes read' : undefined}>
          <LevelPicker id="all" label="Everything" levels={allLevels} value={mcpCommonLevel(offer, value.levels)} disabled={disabled} onChange={(level) => onChange({ ...value, levels: mcpLevelsAt(offer, level) })} />
        </Row>}
        {offer.areas.map((area) => <Row key={area.id} label={area.label} hint={area.levels.includes('write') ? area.hint : undefined}>
          <LevelPicker id={area.id} label={area.label} levels={area.levels} value={value.levels[area.id] ?? 'off'} disabled={disabled} onChange={(level) => onChange({ ...value, levels: { ...value.levels, [area.id]: level } })} />
        </Row>)}
        {offer.claims && <label className="block cursor-pointer"><Row label="Record its own work" hint={value.claims && !tasksWritable ? 'Needs Tasks set to Write to record new work' : 'Lets it take on tasks as an outside agent'}>
          <Checkbox size="lg" className={`mr-3 ${BOX_EDGE}`} checked={value.claims} disabled={disabled} onChange={(claims) => onChange({ ...value, claims })} data-debug-id="mcp-consent-claims" />
        </Row></label>}
      </div>}
    </div>
  </fieldset>;
}

// Hosted decryption is opt-in (device is the default). The note is shown before the
// box is ticked: a hosted connection cannot use recall.search (REQ-NMU-6, U3).
export const MCP_HOSTED_RECALL_NOTE = 'Hosted connections cannot use recall.search, so they cannot search your earlier work. Leave this off to keep search.';

export function McpHostedDecryption({ hosted, disabled, onChange }: { hosted: boolean; disabled: boolean; onChange: (hosted: boolean) => void }) {
  return <div className="space-y-3">
    <Checkbox data-debug-id="mcp-consent-hosted" checked={hosted} onChange={onChange} label="Allow hosted decryption for this connection" disabled={disabled} />
    <Text as="p" role="body-sm" tone="muted" data-debug-id="mcp-consent-hosted-recall">{MCP_HOSTED_RECALL_NOTE}</Text>
    {hosted && <Alert tone="warning" title="The hosted service can read your results">The service will receive decryption access in memory and send readable results to your AI provider. This connection can work while your devices are offline, but it cannot use recall.search. Disconnecting stops future access; it cannot erase data already shared.</Alert>}
  </div>;
}
