import { createContext, useContext, type Dispatch } from 'react';
import type { Action } from './store';
import type { App, AppsState, ViewerId } from './types';

export interface AppsContextValue {
  state: AppsState;
  dispatch: Dispatch<Action>;
  viewer: ViewerId;
  /** Opens `hash` as another viewer (mock only; a real visitor is on their own device). */
  viewAs: (viewer: ViewerId, hash?: string) => void;
  toast: (message: string) => void;
  openShare: (app: App) => void;
}

const AppsContext = createContext<AppsContextValue | null>(null);
export const AppsProvider = AppsContext.Provider;

export function useApps(): AppsContextValue {
  const value = useContext(AppsContext);
  if (!value) throw new Error('useApps must be used inside <AppsProvider>');
  return value;
}
