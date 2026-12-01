import type { ExperimentFlag } from '../../api/endpoints/settings';
import { APPS_EXPERIMENT_KEY, resolveExperimentFlag, type ExperimentFlagState } from '../settings/experimentFlags';

/** Apps access: the flag state, or 'error' when flags failed to load. Only 'enabled' shows anything. */
export type AppsAccess = ExperimentFlagState | 'error';

export function resolveAppsAccess(flags: readonly ExperimentFlag[] | undefined, isError: boolean): AppsAccess {
  return isError ? 'error' : resolveExperimentFlag(flags, APPS_EXPERIMENT_KEY);
}

/** Drops the Apps destination from a nav list unless Apps is enabled. */
export function filterAppsNavEntries<T extends { path: string }>(items: readonly T[], access: AppsAccess): T[] {
  return access === 'enabled' ? [...items] : items.filter((item) => item.path !== '/apps');
}

export function appsUnavailableMessage(access: Exclude<AppsAccess, 'enabled'>): string {
  switch (access) {
    case 'loading': return 'Checking whether Apps & Scripts is enabled…';
    case 'error': return 'Apps is unavailable because experimental settings could not be loaded.';
    default: return 'Apps & Scripts is experimental. Enable it in Settings > Experimental to use it.';
  }
}
