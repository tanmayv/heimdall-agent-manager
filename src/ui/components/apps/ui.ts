/**
 * `@ui` without its `patterns` layer. The full barrel pulls the API slice and the vault
 * into the bundle (ScopeField, CommandPalette), which the dev mock must not carry.
 */
export * from '@ui/primitives';
export * from '@ui/composites';
export type { ButtonVariant, Tone } from '@ui/types';
