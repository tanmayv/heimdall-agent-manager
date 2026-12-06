/**
 * Pixel avatars for agents: one original 12x12 critter per provider, in that
 * provider's brand colours (no logos or mascots). Pure data and helpers; the
 * component is PixelAvatar.tsx (tests/ui_agents_widget_test.ts).
 *
 * Sprite cells: `.` empty, `X` body, `S` shade, `A` accent, `O` dark (static),
 * `E` eye (dark), `G` glowing eye (accent), `W` eye shine. E, G and W blink.
 */

export const AGENT_SPRITES = {
  // Claude Code: a round clay critter with little feet.
  critter: [
    '............',
    '...XXXXXX...',
    '..XXXXXXXX..',
    '.XXAXXXXXXX.',
    '.XXEWXXEWXX.',
    'XXXXXXXXXXXX',
    'XXXXXSSXXXXX',
    '.XXXXXXXXXX.',
    '.XXXXXXXXXX.',
    '..XSSXXSSX..',
    '..XX....XX..',
    '............',
  ],
  // Codex: a boxy robot with a dark visor and an antenna.
  robot: [
    '.....AA.....',
    '.....SS.....',
    '..XXXXXXXX..',
    '.XXXXXXXXXX.',
    '.XOOOOOOOOX.',
    '.XOGOOOOGOX.',
    '.XOOOOOOOOX.',
    '.XXXXXXXXXX.',
    'SXXXXAAXXXXS',
    '.XXXXXXXXXX.',
    '..XX....XX..',
    '..SS....SS..',
  ],
  // Antigravity / Gemini: a floating jellyfish.
  jelly: [
    '....XXXX....',
    '..XXXXXXXX..',
    '.XXAAXXXXXX.',
    '.XXXXXXXXXX.',
    'XXXEWXXEWXXX',
    'XXXXXXXXXXXX',
    '.XSXSXXSXSX.',
    '.X.X.XX.X.X.',
    '.A.X..X.X.A.',
    '...A..A.A...',
    '......A.....',
    '............',
  ],
  // Pi: a sand-coloured owl.
  owl: [
    '.X........X.',
    '.XX......XX.',
    '.XXXXXXXXXX.',
    'XXWWWXXWWWXX',
    'XXWEWXXWEWXX',
    'XXWWWAAWWWXX',
    '.XXXXAAXXXX.',
    '.XXSXXXXSXX.',
    '.XXSSXXSSXX.',
    '..XXXXXXXX..',
    '...AA..AA...',
    '............',
  ],
  // Copilot: a moth with wide wings.
  moth: [
    '............',
    '..A......A..',
    '...A....A...',
    'SS..XXXX..SS',
    'SSS.XXXX.SSS',
    'SSSXEXXEXSSS',
    'SSSXXXXXXSSS',
    '.SSXXAAXXSS.',
    '..SXXXXXXS..',
    '....XXXX....',
    '....X..X....',
    '............',
  ],
  // Grok: a big-headed alien behind a dark visor.
  alien: [
    '..XXXXXXXX..',
    '.XXXXXXXXXX.',
    'XXAXXXXXXXXX',
    'XXOOOOOOOOXX',
    'XXOGGOOGGOXX',
    'XXXXXXXXXXXX',
    '.XXXXXXXXXX.',
    '..XXXSSXXX..',
    '...XXXXXX...',
    '..SX....XS..',
    '.SS......SS.',
    '............',
  ],
  // Kiro: a small horned imp.
  imp: [
    '.A........A.',
    '.AA......AA.',
    '..XXXXXXXX..',
    '.XXXXXXXXXX.',
    '.XXEWXXEWXX.',
    'XXXXXXXXXXXX',
    'XXXXSAASXXXX',
    '.XXXXXXXXXX.',
    '..XXXXXXXX..',
    '..X.XXXX.X..',
    '.SS......SS.',
    '............',
  ],
  // OpenCode: a frog.
  frog: [
    '............',
    '.XXX....XXX.',
    'XWEWX..XWEWX',
    'XXXXXXXXXXXX',
    'XXXXXXXXXXXX',
    'XAXXXXXXXXAX',
    '.XSSSSSSSSX.',
    '..XXXXXXXX..',
    '.XXXXXXXXXX.',
    'XX.XX..XX.XX',
    '............',
    '............',
  ],
  // Any other provider: a neutral slime.
  slime: [
    '............',
    '............',
    '....XXXX....',
    '..XXXXXXXX..',
    '.XXAXXXXXXX.',
    '.XXEXXXXEXX.',
    'XXXXXXXXXXXX',
    'XXXXXSSXXXXX',
    'XXXXXXXXXXXX',
    '.XXXXXXXXXX.',
    '............',
    '............',
  ],
} as const;
export type AgentSprite = keyof typeof AGENT_SPRITES;

export interface AvatarPalette { body: string; shade: string; accent: string }
export interface ProviderAvatar extends AvatarPalette { sprite: AgentSprite }

/** Brand-matched colours per provider; unknown providers get the neutral slime. */
const PROVIDER_AVATARS: Record<string, ProviderAvatar> = {
  claude: { sprite: 'critter', body: '#d97757', shade: '#b85c3e', accent: '#f2b8a0' },
  codex: { sprite: 'robot', body: '#ececec', shade: '#b5b5b5', accent: '#10a37f' },
  antigravity: { sprite: 'jelly', body: '#4285f4', shade: '#2f6ad0', accent: '#8ab4f8' },
  gemini: { sprite: 'jelly', body: '#4285f4', shade: '#2f6ad0', accent: '#8ab4f8' },
  pi: { sprite: 'owl', body: '#e3cfa6', shade: '#bfa77b', accent: '#f29a3a' },
  copilot: { sprite: 'moth', body: '#c867e8', shade: '#9a45bd', accent: '#f0c2ff' },
  grok: { sprite: 'alien', body: '#d9dadc', shade: '#a9abaf', accent: '#e8f0ff' },
  kiro: { sprite: 'imp', body: '#8b5cf6', shade: '#6b3fd4', accent: '#c4b5fd' },
  opencode: { sprite: 'frog', body: '#7fd27a', shade: '#57a853', accent: '#c9f2c6' },
};
const NEUTRAL: ProviderAvatar = { sprite: 'slime', body: '#a3a3a9', shade: '#7d7d84', accent: '#d4d4d8' };

/** Matches a provider id or profile ("claude-secondary" → claude). */
export function providerAvatar(provider: string): ProviderAvatar {
  const key = String(provider || '').toLowerCase();
  if (PROVIDER_AVATARS[key]) return PROVIDER_AVATARS[key];
  const prefix = Object.keys(PROVIDER_AVATARS).find((name) => key.startsWith(name));
  return prefix ? PROVIDER_AVATARS[prefix] : NEUTRAL;
}

const EYE = new Set(['E', 'G', 'W']);
const DARK = '#141414';

export interface SpriteCell { x: number; y: number; fill: string; eye: boolean }

/** The filled cells of a sprite in a palette, eyes marked so they can blink. */
export function spriteCells(sprite: AgentSprite, palette: AvatarPalette): SpriteCell[] {
  const fill: Record<string, string> = {
    X: palette.body, S: palette.shade, A: palette.accent, O: DARK, E: DARK, G: palette.accent, W: '#ffffff',
  };
  const cells: SpriteCell[] = [];
  AGENT_SPRITES[sprite].forEach((row, y) => row.split('').forEach((c, x) => {
    if (fill[c]) cells.push({ x, y, fill: fill[c], eye: EYE.has(c) });
  }));
  return cells;
}
