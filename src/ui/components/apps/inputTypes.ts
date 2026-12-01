/** Script inputs as a manifest declares them (src/lib/app_manifest/inputs.odin), and their form values. */

interface InputBase {
  name: string;
  label: string;
  help?: string;
  required?: boolean;
}

/** One entry of a script manifest's `inputs`. The Run form is generated from these. */
export type InputDef =
  | (InputBase & { type: 'text' | 'longtext'; default?: string; minLength?: number; maxLength?: number; pattern?: string; patternHint?: string })
  | (InputBase & { type: 'number'; default?: number; min?: number; max?: number; step?: number; unit?: string })
  | (InputBase & { type: 'choice'; default?: string; options: string[] })
  | (InputBase & { type: 'multi-choice'; default?: string[]; options: string[] })
  | (InputBase & { type: 'toggle'; default?: boolean })
  | (InputBase & { type: 'date'; default?: string; min?: string; max?: string })
  | (InputBase & { type: 'file'; accept?: string[]; maxFiles?: number; maxSizeMb?: number })
  | (InputBase & { type: 'secret' });

/** A chosen file. Only the name and size are ever recorded; `file` is read once, when a run is started. */
export interface PickedFile {
  name: string;
  sizeBytes: number;
  file?: File;
}

export type InputValue = string | string[] | boolean | PickedFile[];
export type InputValues = Record<string, InputValue>;
