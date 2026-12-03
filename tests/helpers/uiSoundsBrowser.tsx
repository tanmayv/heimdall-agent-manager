import React from 'react';
import { createRoot } from 'react-dom/client';
import { Provider } from 'react-redux';
import { configureStore } from '@reduxjs/toolkit';
import NotificationsPanel from '../../src/ui/components/settings/NotificationsPanel';
import notifications from '../../src/ui/store/notificationsSlice';
import { installUiSoundUnlock, uiSoundPlayer } from '../../src/ui/services/uiSounds/playback';
import '../../src/ui/styles.css';

installUiSoundUnlock(document);
const store = configureStore({ reducer: { notifications } });
createRoot(document.querySelector('#root')!).render(<Provider store={store}><NotificationsPanel /></Provider>);

Object.assign(window, { soundFixtureCue: (id: string) => uiSoundPlayer.cue(
  { event: 'sent', id },
  store.getState().notifications.sounds,
) });
