import React from 'react';
import { useDispatch, useSelector } from 'react-redux';
import { externalKeyboardSet, selectUseExternalKeyboard } from '../../store/inputPreferencesSlice';
import { Badge, Checkbox, Panel, SectionHeader, StatusPill, Text } from '@ui';
import { useTheme } from '../../store/themeSlice';
import { ThemeDefinition } from '../../theme/registry';

/** The colors each theme card previews (the theme's own values, not this page's styling). */
const SWATCHES = ['surface', 'accent', 'success', 'warning', 'danger', 'info'] as const;
const SWATCH_LABEL: Record<(typeof SWATCHES)[number], string> = {
  surface: 'Surface', accent: 'Accent', success: 'Success', warning: 'Warning', danger: 'Danger', info: 'Info',
};

// The settings modal owns the page title and description.
export function AppearanceSettings() {
  const dispatch = useDispatch();
  const useExternalKeyboard = useSelector(selectUseExternalKeyboard);
  const { themeId, setTheme, themes } = useTheme();

  return (
    <div data-debug-id="appearance-settings" className="space-y-6 text-left">
      <section aria-labelledby="appearance-theme-heading" className="space-y-3">
        <SectionHeader title={<span id="appearance-theme-heading">Theme</span>} />
        <div className="grid grid-cols-1 gap-3 sm:grid-cols-2 lg:grid-cols-3" data-debug-id="theme-grid">
          {themes.map((t: ThemeDefinition) => {
            const isSelected = t.id === themeId;
            return (
              <Panel
                key={t.id}
                data-debug-id={`theme-card-${t.id}`}
                aria-pressed={isSelected}
                onClick={() => setTheme(t.id)}
              >
                <span className="flex w-full flex-wrap items-center gap-2">
                  <Text as="span" role="title">{t.label}</Text>
                  <Badge>{t.appearance === 'light' ? 'Light' : 'Dark'}</Badge>
                  {isSelected ? <StatusPill tone="success" className="ml-auto" data-debug-id={`theme-active-indicator-${t.id}`}>In use</StatusPill> : null}
                </span>
                <span
                  data-debug-id={`theme-swatches-${t.id}`}
                  aria-hidden="true"
                  className="mt-3 flex items-center gap-1.5 rounded-[var(--radius-md)] border border-subtle p-2"
                  style={{ backgroundColor: t.tokens.canvas }}
                >
                  {SWATCHES.map((key) => (
                    <span key={key} title={SWATCH_LABEL[key]} className="h-4 w-4 rounded-full border border-subtle" style={{ backgroundColor: t.tokens[key] }} />
                  ))}
                  <span className="ml-auto font-mono text-label font-semibold" style={{ color: t.tokens.textPrimary }}>Aa</span>
                </span>
              </Panel>
            );
          })}
        </div>
      </section>

      <Panel aria-labelledby="appearance-input-heading">
        <SectionHeader title={<span id="appearance-input-heading">Input</span>} className="mb-2" />
        <Checkbox
          data-debug-id="settings-external-keyboard-checkbox"
          checked={useExternalKeyboard}
          onChange={(checked) => dispatch(externalKeyboardSet(checked))}
          aria-describedby="appearance-external-keyboard-help"
          className="min-h-11"
        >
          Use external keyboard
        </Checkbox>
        <Text as="p" role="body-sm" tone="muted" id="appearance-external-keyboard-help">
          Hide the on-screen keyboard in message composers. Turn off to type on screen.
        </Text>
      </Panel>
    </div>
  );
}

export default AppearanceSettings;
