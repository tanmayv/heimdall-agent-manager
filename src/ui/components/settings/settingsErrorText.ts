import { apiErrorText } from '../../api/cookieFetch';

/**
 * The message a Settings page shows when an action or load fails (REQ-SUI-4).
 *
 * Server and fetch text (`Failed to fetch`, error codes, HTML error pages) is not shown:
 * the user sees `message`, a fixed sentence that says what failed and what to do, and the
 * raw detail goes to the console for debugging. `isHuman` lets a caller keep errors that
 * are written for users, such as a vault `FlowRefused`.
 */
/**
 * An `Error` the app itself threw with a sentence for the user (the device vault's
 * refusals, "Write the words down instead"), as opposed to a fetch failure (`TypeError:
 * Failed to fetch`) or an HTTP error object carrying `status`/`data`.
 */
export function isAppWrittenError(err: unknown): boolean {
  return err instanceof Error && !(err instanceof TypeError) && !('status' in err) && !('data' in err);
}

export function settingsErrorText(err: unknown, message: string, isHuman?: (err: unknown) => boolean): string {
  if (isHuman?.(err) && err instanceof Error && err.message.trim()) return err.message;
  const detail = apiErrorText(err, '');
  if (detail) console.warn(`Settings: ${message}`, detail);
  return message;
}
