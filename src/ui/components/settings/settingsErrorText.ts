import { apiErrorText } from '../../api/cookieFetch';

/**
 * An `Error` the app itself threw with a sentence for the user (the device vault's
 * refusals, "Write the words down instead"), as opposed to a fetch failure (`TypeError:
 * Failed to fetch`), a WebCrypto `DOMException` or an HTTP error object carrying
 * `status`/`data`. Known gap: a few internal vault errors ("Fresh directory required")
 * are plain Errors too and still pass; a typed user-facing vault error would close it.
 */
export function isAppWrittenError(err: unknown): boolean {
  if (!(err instanceof Error) || err instanceof TypeError) return false;
  if (typeof DOMException !== 'undefined' && err instanceof DOMException) return false;
  return !('status' in err) && !('data' in err);
}

/**
 * The message a Settings page shows when an action or load fails (REQ-SUI-4).
 *
 * Server and fetch text (`Failed to fetch`, error codes, HTML error pages) is not shown:
 * the user sees `message`, a fixed sentence that says what failed and what to do, and the
 * raw detail goes to the console for debugging. `isHuman` lets a caller keep errors that
 * are written for users, such as `isAppWrittenError`.
 */
export function settingsErrorText(err: unknown, message: string, isHuman?: (err: unknown) => boolean): string {
  if (isHuman?.(err) && err instanceof Error && err.message.trim()) return err.message;
  const detail = apiErrorText(err, '');
  if (detail) console.warn(`Settings: ${message}`, detail);
  return message;
}
