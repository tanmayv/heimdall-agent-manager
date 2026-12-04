export const UI_SOUND_LABELS = {
  send: 'Click',
  receive: 'Pop',
  'request-answer': 'Alert',
  'action-card': 'Chime',
} as const;

export type UiSound = keyof typeof UI_SOUND_LABELS;
export type UiSoundChoice = UiSound | 'none';

export const UI_SOUND_EVENTS = {
  sent: 'Message sent',
  received: 'Message received',
  requestAnswer: 'Question or options card',
  actionCard: 'Other action card',
} as const;

export type UiSoundEvent = keyof typeof UI_SOUND_EVENTS;
export type UiSoundPreferences = { enabled: boolean; voiceCommandEnabled: boolean; choices: Record<UiSoundEvent, UiSoundChoice> };

const DEFAULT_CHOICES: Record<UiSoundEvent, UiSoundChoice> = {
  sent: 'receive',
  received: 'action-card',
  requestAnswer: 'request-answer',
  actionCard: 'send',
};

export function isUiSoundChoice(value: unknown): value is UiSoundChoice {
  return typeof value === 'string' && (value === 'none' || Object.hasOwn(UI_SOUND_LABELS, value));
}

export function loadUiSoundPreferences(raw: any): UiSoundPreferences {
  const choices = { ...DEFAULT_CHOICES };
  for (const event of Object.keys(choices) as UiSoundEvent[]) {
    const value = raw?.choices?.[event];
    if (isUiSoundChoice(value)) choices[event] = value;
  }
  return { enabled: raw?.enabled !== false, voiceCommandEnabled: raw?.voiceCommandEnabled !== false, choices };
}
