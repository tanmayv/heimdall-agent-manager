import { useState } from 'react';
import { useFetchExperimentsQuery, useSetExperimentMutation } from '../../api/endpoints/settings';
import { EXPERIMENTAL_FLAGS } from './experimentFlags';
import { Alert, Button, EmptyState, Panel, Spinner, Text, Toggle } from '@ui';
import { SETTINGS_TAP_TARGET, SettingsRow } from './SettingsRow';
import { settingsErrorText } from './settingsErrorText';

// REQ-EXP-2: Experimental flags panel. Absent key from the API means disabled —
// we never treat absence as indeterminate or as an error. Default-on flags (today:
// streaming_terminal_pane) are listed by the hub as enabled until the user turns them off.
// The settings modal owns the page title and description.
const KNOWN_FLAGS = EXPERIMENTAL_FLAGS;

export default function ExperimentalPanel() {
  const { data, isLoading, isError, refetch } = useFetchExperimentsQuery();
  const [setExperiment] = useSetExperimentMutation();
  const [toggleError, setToggleError] = useState<string | null>(null);

  function isEnabled(key: string): boolean {
    if (!data?.flags) return false;
    const match = data.flags.find((f) => f.key === key);
    return match ? match.enabled : false;
  }

  async function onToggle(key: string, next: boolean) {
    setToggleError(null);
    try {
      await setExperiment({ key, enabled: next }).unwrap();
    } catch (err) {
      setToggleError(settingsErrorText(err, 'Could not save the change. Check your connection, then try again.'));
    }
  }

  return (
    <div data-debug-id="settings-experimental-panel" className="space-y-4 text-left">
      {isLoading ? (
        <div role="status" className="flex items-center gap-2">
          <Spinner size="sm" /> <Text as="span" role="body-sm" tone="muted">Loading experimental features…</Text>
        </div>
      ) : isError ? (
        <div data-debug-id="settings-experimental-error">
          <Alert tone="danger" title="Could not load experimental features">
            Check your connection, then try again.
            <div className="mt-2"><Button size="sm" variant="secondary" className={SETTINGS_TAP_TARGET} data-debug-id="settings-experimental-retry" onClick={() => void refetch()}>Try again</Button></div>
          </Alert>
        </div>
      ) : KNOWN_FLAGS.length === 0 ? (
        <EmptyState title="No experimental features right now" />
      ) : (
        <>
          {toggleError && (
            <div data-debug-id="settings-experimental-toggle-error"><Alert tone="danger">{toggleError}</Alert></div>
          )}
          <Panel>
            <div className="divide-y divide-subtle">
              {KNOWN_FLAGS.map((flag) => (
                <SettingsRow
                  key={flag.key}
                  label={flag.label}
                  description={flag.description}
                  control={<Toggle
                    checked={isEnabled(flag.key)}
                    onChange={(next) => void onToggle(flag.key, next)}
                    data-debug-id={`settings-experimental-toggle-${flag.key}`}
                    aria-label={flag.label}
                    mobileTouchTarget
                  />}
                />
              ))}
            </div>
          </Panel>
        </>
      )}
    </div>
  );
}
