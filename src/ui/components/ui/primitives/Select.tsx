/**
 * Select — the custom single-choice dropdown.
 * ------------------------------------------------------------------
 * Purpose: the one dropdown for choosing from a short, known option set. Per
 * team direction the UI does NOT use native form controls for this — Select is a
 * fully custom "select-only combobox" (a `<button>` trigger + a custom
 * `role="listbox"` popup), so it looks and behaves identically everywhere and can
 * be themed with tokens (a native `<select>`'s popup can't). It shares the a11y
 * pattern of `Combobox` (the searchable listbox), minus the text filter.
 *
 * NOT for: searchable / very long / multi-select lists (use `Combobox`), free
 * text (`Input`), or boolean/one-of controls (checkbox/radio/toggle).
 *
 * Layer: primitive. Spec: `docs/ui-audit/04-component-catalogue.md` › Select · Combobox.
 * Prop names follow the shared vocabulary in `../types` and match the previous
 * native Select EXACTLY (`value`/`onChange`, `size`, `invalid`, `disabled`,
 * `width`, `className`) so no call site changes: callers still author
 * `<option>` / `<optgroup>` children (dynamic `.map()`s, `${a} · ${b}` labels,
 * placeholder rows). Those children are parsed into the custom listbox — the
 * authoring model is unchanged, only the rendering is now custom.
 *
 * Controlled only: `value` + `onChange(value)` are required; `onChange` gets the
 * string value (the shared `ChangeHandler<string>` contract).
 *
 * Accessibility (built in — the select-only combobox ARIA pattern):
 *   - Trigger is `role="combobox"` `aria-haspopup="listbox"` `aria-expanded`
 *     `aria-controls`, with `aria-activedescendant` tracking the highlighted
 *     option while open; the popup is `role="listbox"`, each row `role="option"`
 *     with `aria-selected`. `<optgroup>` labels render as presentational
 *     separator rows (no call site uses optgroups today; add real `role="group"`
 *     if grouped options ever appear).
 *   - The trigger and each option carry `data-value` (the current / the option's
 *     value), so tests and tools can read and pick by value, not by label.
 *   - Full keyboard: Up/Down/Home/End move, Enter/Space select, Esc closes and
 *     restores focus to the trigger, type-ahead jumps by first letter; disabled
 *     options are skipped. Click-outside closes.
 *   - `focus-visible` shows a token focus ring (never removed). `invalid` sets
 *     `aria-invalid` + the danger border/ring. The caller supplies the label via
 *     `FormField`/`aria-label` (Select renders no label of its own — same as before).
 *   - A hidden input mirrors `name`/`value` so the control still participates in
 *     native form submission when a `name` is given.
 *
 * Tokens only: color/radius/spacing/type/motion resolve to tokens. No raw hex/px.
 *
 * Popup layering: the listbox is PORTALED to `document.body` and positioned
 * `fixed` from the trigger's viewport rect. It therefore escapes every ancestor
 * clipping context (`overflow: hidden/auto`, `transform`, constrained heights) —
 * a Select inside a scrollable card or a Drawer is never cut off. Position is
 * recomputed on scroll (capture phase, so inner scrollers count) and resize, the
 * popup flips above the trigger when there is not enough room below, and is
 * clamped to the viewport horizontally. `z-popover` sits above `z-modal` so a
 * dropdown opened inside a Drawer/Modal paints on top of it.
 *
 * Escape hatch: `className` merges onto the root wrapper `<div>`.
 * `mobileSheet` opts a caller into Drawer below 768px: focus moves to the
 * listbox inside the dialog, and only that listbox owns active-descendant.
 */
import React, { useEffect, useId, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { createPortal } from 'react-dom';
import Icon from './Icon';
import { Drawer } from '../composites/Drawer';
import { readAppViewportHeight } from '../../../utils/appViewportHeight';
import type {
  ChangeHandler,
  DisableableProps,
  InvalidatableProps,
  RootClassNameProps,
  Size,
  Width,
} from '../types';

interface OptionItem {
  value: string;
  label: React.ReactNode;
  /** Plain-text label for type-ahead + the trigger display. */
  text: string;
  disabled: boolean;
  /** Group label when the option came from an `<optgroup>`. */
  group?: string;
}

/**
 * Data-driven option, an alternative to authoring `<option>` children. Use it
 * when the caller can't express options as literal `<option>` elements — e.g.
 * labels resolved from data or fetches, where a per-option wrapper component
 * would otherwise be needed (the custom listbox can't parse component children,
 * only literal `<option>`/`<optgroup>`). See CommandPalette/TaskChainOverview.
 */
export interface SelectOption {
  value: string;
  /** Rich label; falls back to `text`, then `value`. */
  label?: React.ReactNode;
  /** Plain-text label for type-ahead + trigger display; falls back to a text
   *  extraction of `label`, then `value`. */
  text?: string;
  disabled?: boolean;
  /** Optional group heading (renders a presentational separator, like optgroup). */
  group?: string;
}

/** Normalize the `options` data prop into internal OptionItems. */
function normalizeOptions(options: SelectOption[]): OptionItem[] {
  return options.map((o) => {
    const label = o.label ?? o.text ?? o.value;
    return {
      value: String(o.value ?? ''),
      label,
      text: o.text ?? nodeText(label),
      disabled: Boolean(o.disabled),
      group: o.group,
    };
  });
}

/** Best-effort plain text of an option's children (for type-ahead + trigger). */
function nodeText(node: React.ReactNode): string {
  if (node == null || node === false || node === true) return '';
  if (typeof node === 'string' || typeof node === 'number') return String(node);
  if (Array.isArray(node)) return node.map(nodeText).join('');
  if (React.isValidElement(node)) return nodeText((node.props as { children?: React.ReactNode }).children);
  return '';
}

/** Flatten `<option>` / `<optgroup>` children into a list of option items. */
function parseOptions(children: React.ReactNode): OptionItem[] {
  const items: OptionItem[] = [];
  React.Children.forEach(children, (child) => {
    if (!React.isValidElement(child)) return;
    if (child.type === 'optgroup') {
      const groupProps = child.props as { label?: string; children?: React.ReactNode };
      React.Children.forEach(groupProps.children, (opt) => {
        if (!React.isValidElement(opt) || opt.type !== 'option') return;
        const p = opt.props as { value?: string; children?: React.ReactNode; disabled?: boolean };
        items.push({
          value: String(p.value ?? ''),
          label: p.children,
          text: nodeText(p.children),
          disabled: Boolean(p.disabled),
          group: groupProps.label,
        });
      });
      return;
    }
    if (child.type === 'option') {
      const p = child.props as { value?: string; children?: React.ReactNode; disabled?: boolean };
      items.push({
        value: String(p.value ?? ''),
        label: p.children,
        text: nodeText(p.children),
        disabled: Boolean(p.disabled),
      });
    }
  });
  return items;
}

/** Gap between the trigger and the popup, in px. */
const TRIGGER_GAP = 4;
/** Minimum breathing room between the popup and a viewport edge, in px. */
const VIEWPORT_MARGIN = 8;
/** Tallest the popup ever gets (matches the previous `max-h-72`), in px. */
const MAX_POPUP_HEIGHT = 288;
/** Below this much room underneath the trigger we consider flipping above, in px. */
const FLIP_THRESHOLD = 180;
/** Never shrink the popup below this — a one-row listbox is unusable, in px. */
const MIN_POPUP_HEIGHT = 120;

/** Fixed-position box for the portaled listbox. Exactly one of `top`/`bottom`. */
interface PopupCoords {
  left: number;
  width: number;
  maxHeight: number;
  top?: number;
  bottom?: number;
}

/**
 * Place the popup from the trigger's viewport rect: open downwards unless the
 * room below is cramped and there is more of it above, clamp horizontally to the
 * viewport, and bound the height by whichever side we landed on.
 */
function computeCoords(rect: DOMRect): PopupCoords {
  // REQ-VIEWPORT-SWEEP-1: the room BELOW is measured against the VISIBLE region, not
  // `window.innerHeight`. A soft keyboard does not shrink the layout viewport (REQ-KBD-1
  // measured it holding at 812 while the visible region fell to 409), so `innerHeight`
  // overstated `spaceBelow` by the keyboard's height: a Select near the bottom of a form
  // never flipped above, and the `maxHeight` derived from it was ~403px too generous, so the
  // listbox opened downwards into the dead zone. `readAppViewportHeight` is the same source
  // of truth that publishes `--app-viewport-height` — no second sampler.
  const spaceBelow = readAppViewportHeight(window) - rect.bottom;
  const spaceAbove = rect.top;
  const flip = spaceBelow < FLIP_THRESHOLD && spaceAbove > spaceBelow;
  const available = (flip ? spaceAbove : spaceBelow) - TRIGGER_GAP - VIEWPORT_MARGIN;

  const box = {
    left: Math.max(
      VIEWPORT_MARGIN,
      Math.min(rect.left, window.innerWidth - rect.width - VIEWPORT_MARGIN),
    ),
    width: rect.width,
    maxHeight: Math.max(MIN_POPUP_HEIGHT, Math.min(MAX_POPUP_HEIGHT, available)),
  };

  // REQ-VIEWPORT-SWEEP-1 — `window.innerHeight` HERE IS CORRECT. DO NOT "FIX" IT.
  // The popup is `position: fixed`, and for a fixed box `bottom: B` places the LOWER EDGE at
  // `layoutHeight - B`. To land that edge at `rect.top - TRIGGER_GAP` the offset must be
  // measured from the LAYOUT viewport's bottom, which is what `innerHeight` is. Substituting
  // `readAppViewportHeight` would move the flipped popup DOWN by the keyboard's height —
  // i.e. it would create the very defect this sweep exists to remove. `top` below needs no
  // such term: it is measured from the top edge, which the keyboard does not move.
  return flip
    ? { ...box, bottom: window.innerHeight - rect.top + TRIGGER_GAP }
    : { ...box, top: rect.bottom + TRIGGER_GAP };
}

const TRIGGER_BASE =
  'flex w-full items-center justify-between gap-2 rounded-[var(--radius-md)] border bg-surface ' +
  'text-left text-primary transition duration-fast outline-none cursor-pointer ' +
  'focus-visible:outline-none disabled:opacity-50 disabled:cursor-not-allowed';

const SIZE_CLASSES: Record<Size, string> = {
  sm: 'py-1 pl-2.5 pr-2 text-[length:var(--text-body-sm-size)]',
  md: 'py-2 pl-3 pr-2.5 text-[length:var(--text-body-size)]',
  lg: 'py-2.5 pl-3.5 pr-2.5 text-[length:var(--text-body-size)]',
};

const VALID_CLASSES = 'border-subtle focus-visible:border-accent focus-visible:shadow-focus';
const INVALID_CLASSES = 'border-danger focus-visible:border-danger focus-visible:shadow-focus-danger';

export interface SelectProps
  extends Omit<
      React.HTMLAttributes<HTMLButtonElement>,
      'onChange' | 'className' | 'children'
    >,
    DisableableProps,
    InvalidatableProps,
    RootClassNameProps {
  /** Controlled value. */
  value: string;
  /** Fired with the new string value. */
  onChange: ChangeHandler<string>;
  'data-debug-id'?: string;
  /**
   * The `<option>` / `<optgroup>` elements to choose from. Optional when
   * `options` (the data prop) is supplied instead; provide exactly one.
   */
  children?: React.ReactNode;
  /**
   * Data-driven options, an alternative to `<option>` children — for labels that
   * come from data/fetches and can't be authored as literal `<option>`s. When
   * present, it takes precedence over `children`.
   */
  options?: SelectOption[];
  /** Maps to spacing + type tokens. Default `md`. */
  size?: Size;
  /** `full` = stretches to the container. Default `content`. */
  width?: Width;
  /** Placeholder shown when the value matches no option. */
  placeholder?: string;
  /** Optional form field name (mirrored to a hidden input for form submission). */
  name?: string;
  /** Opt in to the application's modal choice sheet below 768px. */
  mobileSheet?: boolean;
  /** Surviving control to focus if a sheet's trigger was removed or made inert. */
  sheetFocusFallback?: () => HTMLElement | null;
  /**
   * A row under the options that is not an option (e.g. a "Manage groups" link).
   * Clicking anything in it closes the list; the footer handles its own action.
   */
  footer?: React.ReactNode;
}

export const Select = React.forwardRef<HTMLButtonElement, SelectProps>(function Select(
  {
    value,
    onChange,
    children,
    options: optionsProp,
    size = 'md',
    width = 'content',
    invalid = false,
    disabled = false,
    placeholder,
    name,
    mobileSheet = false,
    sheetFocusFallback,
    footer,
    className,
    ...rest
  },
  ref,
) {
  const options = useMemo(
    () => (optionsProp ? normalizeOptions(optionsProp) : parseOptions(children)),
    [optionsProp, children],
  );
  const enabledIndexes = useMemo(
    () => options.map((o, i) => (o.disabled ? -1 : i)).filter((i) => i >= 0),
    [options],
  );
  const selectedIndex = options.findIndex((o) => o.value === value);
  const selected = selectedIndex >= 0 ? options[selectedIndex] : null;

  const [open, setOpen] = useState(false);
  const [narrow, setNarrow] = useState(() => mobileSheet && typeof window !== 'undefined' && window.matchMedia('(max-width: 767px)').matches);
  const sheet = mobileSheet && narrow;
  const [coords, setCoords] = useState<PopupCoords | null>(null);
  const [activeIndex, setActiveIndex] = useState(selectedIndex >= 0 ? selectedIndex : enabledIndexes[0] ?? 0);
  const rootRef = useRef<HTMLDivElement | null>(null);
  const buttonRef = useRef<HTMLButtonElement | null>(null);
  const listboxRef = useRef<HTMLUListElement | null>(null);
  const typeahead = useRef<{ str: string; at: number }>({ str: '', at: 0 });
  const fallbackRef = useRef(sheetFocusFallback);
  fallbackRef.current = sheetFocusFallback;

  useEffect(() => {
    if (!mobileSheet) return;
    const query = window.matchMedia('(max-width: 767px)');
    const update = () => { setOpen(false); setNarrow(query.matches); };
    setNarrow(query.matches);
    query.addEventListener('change', update);
    return () => query.removeEventListener('change', update);
  }, [mobileSheet]);
  useEffect(() => { if (disabled) setOpen(false); }, [disabled]);
  useEffect(() => {
    if (!open || !mobileSheet) return;
    const trigger = buttonRef.current;
    return () => {
      // Drawer restores its captured trigger first. Removal/collapse can make
      // that node unusable; let the scoped caller supply a surviving control.
      queueMicrotask(() => {
        if (!trigger?.isConnected || trigger.closest('[inert], [aria-hidden="true"]') || trigger.disabled) {
          fallbackRef.current?.()?.focus({ preventScroll: true });
        }
      });
    };
  }, [open, mobileSheet]);

  const baseId = useId();
  const listboxId = `${baseId}-listbox`;
  const optionDomId = (index: number) => `${baseId}-opt-${index}`;

  // Merge the forwarded ref with the internal button ref.
  const setButtonRef = (node: HTMLButtonElement | null) => {
    buttonRef.current = node;
    if (typeof ref === 'function') ref(node);
    else if (ref) (ref as React.MutableRefObject<HTMLButtonElement | null>).current = node;
  };

  function openList(toIndex?: number) {
    if (disabled) return;
    setActiveIndex(toIndex ?? (selectedIndex >= 0 && (!sheet || !selected?.disabled) ? selectedIndex : enabledIndexes[0] ?? 0));
    setOpen(true);
  }

  function closeList(restoreFocus = true) {
    setOpen(false);
    if (restoreFocus && !sheet) buttonRef.current?.focus();
  }

  function commit(index: number) {
    if (sheet && !open) return;
    const opt = options[index];
    if (!opt || opt.disabled) return;
    onChange(opt.value);
    closeList();
  }

  function moveActive(delta: number) {
    if (enabledIndexes.length === 0) return;
    const pos = enabledIndexes.indexOf(activeIndex);
    const nextPos = pos < 0
      ? (delta > 0 ? 0 : enabledIndexes.length - 1)
      : Math.min(enabledIndexes.length - 1, Math.max(0, pos + delta));
    setActiveIndex(enabledIndexes[nextPos]);
  }

  function onTypeahead(char: string) {
    const now = Date.now();
    typeahead.current.str = now - typeahead.current.at > 600 ? char : typeahead.current.str + char;
    typeahead.current.at = now;
    const needle = typeahead.current.str.toLowerCase();
    const match = options.findIndex((o) => !o.disabled && o.text.toLowerCase().startsWith(needle));
    if (match >= 0) {
      setActiveIndex(match);
      if (!open) commit(match);
    }
  }

  function onKeyDown(event: React.KeyboardEvent) {
    if (disabled) return;
    const key = event.key;
    if (!open) {
      if (key === 'ArrowDown' || key === 'ArrowUp' || key === 'Enter' || key === ' ') {
        event.preventDefault();
        openList();
      } else if (key.length === 1 && !event.metaKey && !event.ctrlKey && !event.altKey) {
        onTypeahead(key);
      }
      return;
    }
    switch (key) {
      case 'ArrowDown':
        event.preventDefault();
        moveActive(1);
        break;
      case 'ArrowUp':
        event.preventDefault();
        moveActive(-1);
        break;
      case 'Home':
        event.preventDefault();
        setActiveIndex(enabledIndexes[0] ?? 0);
        break;
      case 'End':
        event.preventDefault();
        setActiveIndex(enabledIndexes[enabledIndexes.length - 1] ?? 0);
        break;
      case 'Enter':
      case ' ':
        event.preventDefault();
        commit(activeIndex);
        break;
      case 'Escape':
        event.preventDefault();
        closeList();
        break;
      case 'Tab':
        if (!sheet) closeList(false);
        break;
      default:
        if (key.length === 1 && !event.metaKey && !event.ctrlKey && !event.altKey) onTypeahead(key);
    }
  }

  // Close on outside pointer-down. The listbox lives in a body portal, so it is
  // NOT inside rootRef — both subtrees count as "inside".
  useEffect(() => {
    if (!open || sheet) return;
    const onDown = (e: MouseEvent) => {
      const target = e.target as Node;
      const inside =
        rootRef.current?.contains(target) || listboxRef.current?.contains(target);
      if (!inside) setOpen(false);
    };
    document.addEventListener('mousedown', onDown);
    return () => document.removeEventListener('mousedown', onDown);
  }, [open, sheet]);

  // Pin the popup to the trigger while open. Layout effect so the first paint is
  // already in the right place; capture-phase scroll so scrolling ANY ancestor
  // (a drawer body, a scrollable card) re-places it, not just the window.
  useLayoutEffect(() => {
    if (!open || sheet) {
      setCoords(null);
      return;
    }
    const update = () => {
      const trigger = buttonRef.current;
      if (trigger) setCoords(computeCoords(trigger.getBoundingClientRect()));
    };
    update();
    window.addEventListener('scroll', update, true);
    window.addEventListener('resize', update);
    return () => {
      window.removeEventListener('scroll', update, true);
      window.removeEventListener('resize', update);
    };
  }, [open, sheet]);

  // Keep the active option scrolled into view. `popupMounted` is load-bearing in the
  // dep list: the listbox is gated on `coords`, which the layout effect above sets in a
  // SECOND commit, and React flushes this passive effect after the first one. Without it
  // the effect runs while `listboxRef.current` is still null and the active option is
  // never revealed on open.
  const popupMounted = sheet || coords !== null;
  useEffect(() => {
    if (!open || !popupMounted) return;
    const el = listboxRef.current?.querySelector<HTMLElement>(`#${CSS.escape(optionDomId(activeIndex))}`);
    el?.scrollIntoView({ block: 'nearest' });
  }, [open, popupMounted, activeIndex]);

  useEffect(() => {
    if (open && sheet) listboxRef.current?.focus({ preventScroll: true });
  }, [open, sheet]);

  const triggerClassName = [
    TRIGGER_BASE,
    SIZE_CLASSES[size],
    invalid ? INVALID_CLASSES : VALID_CLASSES,
  ]
    .join(' ')
    .replace(/\s+/g, ' ')
    .trim();

  const wrapperClassName = [
    'relative inline-block',
    width === 'full' ? 'w-full' : '',
    className ?? '',
  ]
    .filter(Boolean)
    .join(' ')
    .replace(/\s+/g, ' ')
    .trim();

  // Render options as a flat, valid listbox: each option is a direct <li> child;
  // an <optgroup> label becomes a presentational separator row before its group.
  const rows: React.ReactNode[] = [];
  let lastGroup: string | undefined;
  options.forEach((opt, index) => {
    if (opt.group && opt.group !== lastGroup) {
      rows.push(
        <li
          key={`grp-${index}`}
          role="presentation"
          className="px-3 pt-2 pb-1 text-[length:var(--text-caption-size)] uppercase tracking-wide text-faint"
        >
          {opt.group}
        </li>,
      );
    }
    lastGroup = opt.group;
    rows.push(renderOption(index));
  });
  const footerRow = footer ? (
    <li key="footer" role="presentation" data-debug-id={rest['data-debug-id'] ? `${rest['data-debug-id']}-footer` : undefined}
      className="mt-1 border-t border-subtle px-1 pt-1" onClick={() => closeList(false)}>
      {footer}
    </li>
  ) : null;

  function renderOption(index: number) {
    const opt = options[index];
    const isSelected = index === selectedIndex;
    const isActive = index === activeIndex;
    return (
      <li
        key={`${opt.value}-${index}`}
        id={optionDomId(index)}
        role="option"
        aria-selected={isSelected}
        aria-disabled={opt.disabled || undefined}
        data-debug-id={rest['data-debug-id'] ? `${rest['data-debug-id']}-option-${index}` : undefined}
        data-value={opt.value}
        onMouseEnter={() => !opt.disabled && setActiveIndex(index)}
        onMouseDown={(e) => e.preventDefault()}
        onClick={() => commit(index)}
        className={[
          'flex cursor-pointer items-center justify-between gap-2 px-3 py-1.5',
          'text-[length:var(--text-body-sm-size)]',
          sheet ? 'min-h-12 py-3' : '',
          opt.disabled ? 'cursor-not-allowed opacity-50' : '',
          isActive && !opt.disabled ? 'bg-surface-raised' : '',
          isSelected ? 'text-accent' : 'text-primary',
        ]
          .filter(Boolean)
          .join(' ')}
      >
        <span className={sheet ? 'min-w-0 break-words whitespace-normal [overflow-wrap:anywhere]' : 'truncate'}>{opt.label}</span>
        {isSelected ? <Icon name="check" size="sm" className="text-accent" /> : null}
      </li>
    );
  }

  return (
    <div ref={rootRef} className={wrapperClassName}>
      <button
        {...rest}
        ref={setButtonRef}
        type="button"
        role="combobox"
        data-value={value}
        aria-haspopup={sheet ? 'dialog' : 'listbox'}
        aria-expanded={open}
        aria-controls={open ? (sheet ? `${baseId}-sheet` : listboxId) : undefined}
        aria-activedescendant={open && !sheet && options[activeIndex] ? optionDomId(activeIndex) : undefined}
        aria-invalid={invalid || undefined}
        disabled={disabled}
        onClick={() => (open ? closeList(false) : openList())}
        onKeyDown={onKeyDown}
        className={triggerClassName}
      >
        <span className={['block truncate', selected ? '' : 'text-muted'].join(' ')}>
          {selected ? selected.label : placeholder ?? ''}
        </span>
        <Icon name="chevron-down" size="sm" className="shrink-0 text-muted" />
      </button>

      {name ? <input type="hidden" name={name} value={value} /> : null}

      {sheet && <Drawer open={open} onOpenChange={setOpen} side="bottom" variant="sheet"
        title={rest['aria-label'] || 'Choose an option'} id={`${baseId}-sheet`}
        autoFocus={false} returnFocusRef={buttonRef} data-debug-id={rest['data-debug-id'] ? `${rest['data-debug-id']}-sheet` : undefined}>
        <ul ref={listboxRef} id={listboxId} role="listbox" tabIndex={0}
          aria-label={rest['aria-label']} aria-labelledby={rest['aria-labelledby']}
          aria-activedescendant={open && options[activeIndex] && !options[activeIndex].disabled ? optionDomId(activeIndex) : undefined}
          onKeyDown={onKeyDown} className="px-2 pb-4 outline-none">
          {rows.length ? rows : <li role="presentation" className="px-3 py-3 text-muted">No options available</li>}
          {footerRow}
        </ul>
      </Drawer>}

      {open && !sheet && coords && typeof document !== 'undefined'
        ? createPortal(
            <ul
              ref={listboxRef}
              id={listboxId}
              role="listbox"
              style={{
                position: 'fixed',
                left: coords.left,
                top: coords.top,
                bottom: coords.bottom,
                width: coords.width,
                maxHeight: coords.maxHeight,
              }}
              className="z-popover overflow-auto rounded-[var(--radius-md)] border border-subtle bg-surface text-primary py-1 shadow-overlay"
            >
              {rows}
              {footerRow}
            </ul>,
            document.body,
          )
        : null}
    </div>
  );
});

export default Select;
