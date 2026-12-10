// Store-level memory bounds (REQ-MEM-UI-4, REQ-MEM-UI-5).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

test('REQ-MEM-UI-4: Redux DevTools are enabled only in development builds', () => {
  // store.ts reads import.meta.env (Vite), so the wiring is checked at the source.
  const source = readFileSync(new URL('../src/ui/store/store.ts', import.meta.url), 'utf8');
  const call = source.slice(source.indexOf('export const store = configureStore({'));
  assert.match(call.slice(0, 400), /devTools: import\.meta\.env\.DEV,/);
});
