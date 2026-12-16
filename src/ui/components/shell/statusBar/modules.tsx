import { CallIndicator } from '../../voice/CallControls';
import { Icon } from '@ui';
import { StatusCount, type StatusBarModuleDef } from './StatusBar';
import { formatCount } from './statusBarModel';

const plural = (count: number, one: string, many: string) => (count === 1 ? one : many);

/** What the NOR/INS badge means, for its tooltip (FTF W01: the bare badge was cryptic). */
export function shortcutModeHint(mode: string): string {
  return mode === 'normal'
    ? 'Normal mode: single-key keyboard shortcuts are on. Press ? to see them. Typing in a text field switches to Insert mode.'
    : 'Insert mode: you are typing in a text field, so single-key shortcuts are off. Leave the field to turn them back on.';
}

/** Vim-style shortcut mode, derived from focus and the one-shot editable override. */
export const shortcutModeModule: StatusBarModuleDef = {
  id: 'shortcut-mode',
  slot: 'left',
  order: 10,
  render: ({ compact, data }) => {
    const normal = data.shortcutMode === 'normal';
    const fullLabel = normal ? 'Normal' : 'Insert';
    return (
      <span
        data-debug-id="shell-shortcut-mode"
        data-mode={data.shortcutMode}
        role="status"
        aria-label={`Shortcut mode: ${fullLabel}`}
        title={shortcutModeHint(data.shortcutMode)}
        className={`inline-flex items-center px-1.5 font-bold tracking-wide ${compact ? 'text-[13px]' : 'text-[11px]'} ${
          normal ? 'text-info' : 'text-accent'
        }`}
      >
        {normal ? 'NOR' : 'INS'}
      </span>
    );
  },
};

/** Vault lock state; interactive (lock / unlock / reconcile), owned by the shell. */
export const vaultModule: StatusBarModuleDef = {
  id: 'vault',
  slot: 'right',
  order: 40,
  render: ({ compact, data }) => data.renderVaultToggle(compact),
};

export const instancesModule: StatusBarModuleDef = {
  id: 'instances',
  slot: 'right',
  order: 10,
  render: ({ compact, data }) => (
    <StatusCount
      icon="bot"
      value={formatCount(data.runningInstances)}
      label={plural(data.runningInstances, 'instance', 'instances')}
      compact={compact}
      tone={data.runningInstances > 0 ? 'active' : 'muted'}
    />
  ),
};

/**
 * What needs the user, as a plain status item like its neighbours: a bell and
 * "3 need you" in amber while something waits, one number on phones. Items the user
 * has not seen yet add a small pulsing dot (still under reduced motion); opening the
 * deck stops it until the count goes up again. All clear is a quiet check, no text.
 */
export const attentionModule: StatusBarModuleDef = {
  id: 'attention',
  slot: 'left',
  order: 20,
  render: ({ compact, data }) => {
    if (!data.attention) return null;
    const { total, unseen, onOpen } = data.attention;
    const waiting = (total ?? 0) > 0;
    const fresh = waiting && unseen;
    const label = total === null ? '…' : waiting ? (compact ? formatCount(total) : `${formatCount(total)} need you`) : '';
    return (
      <button
        type="button"
        data-debug-id="shell-attention-pill"
        data-state={total === null ? 'loading' : waiting ? 'waiting' : 'clear'}
        data-new={fresh ? 'true' : 'false'}
        onClick={onOpen}
        aria-label={total === null ? 'Attention: loading' : waiting ? `${total} items need you${fresh ? ', new' : ''}. Open the attention deck` : 'Nothing needs you. Open the attention deck'}
        title={waiting ? 'Open what needs you (g a)' : 'Nothing needs you (g a)'}
        className={`inline-flex items-center gap-1 rounded px-1.5 font-semibold tabular-nums hover:bg-surface-raised ${compact ? 'min-h-[28px] text-[13px]' : 'text-[11px]'} ${
          waiting ? 'text-warning' : 'text-muted hover:text-primary'
        }`}
      >
        <span className="relative inline-flex">
          <Icon name={waiting || total === null ? 'bell' : 'check'} size={compact ? 14 : 12} className={waiting || total === null ? '' : 'text-success'} />
          {fresh ? <span aria-hidden="true" data-debug-id="shell-attention-new-dot"
            className="absolute -right-0.5 -top-0.5 h-1.5 w-1.5 rounded-full bg-warning motion-safe:animate-pulse" /> : null}
        </span>
        {label ? <span>{label}</span> : null}
      </button>
    );
  },
};

/** Global modules, in no particular order (each declares its slot and order). */
export const STATUS_BAR_MODULES: readonly StatusBarModuleDef[] = [
  { id: 'voice-call', slot: 'center', order: 0, render: ({ compact, data }) => data.voiceCallActive ? <CallIndicator compact={compact} /> : null },
  shortcutModeModule,
  vaultModule,
  instancesModule,
  attentionModule,
];
