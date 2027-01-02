// What a New project form hands to the launcher that starts the project's
// coordinator, and the plain rules of the form's Context section.

import { buildRouteHash } from '../../utils/appLocation';
import { navigateToHash } from '../../utils/conversationUrl';
import { newProjectCoordinatorSearch } from './projectChains';

/** A folder on one of the user's machines, named as context for the project. */
export interface ContextFolder { bridgeId: string; machine: string; path: string }

/** A project made a moment ago, waiting for its coordinator's first message. */
export interface ProjectStart {
  projectId: string;
  /** The first message; '' when the form said nothing about the work. */
  body: string;
  artifacts: Array<{ id: string; name: string }>;
  /** The machine the named folder is on; '' leaves the launcher's own choice. */
  bridgeId: string;
  /** Send `body` as soon as the launcher is ready. Cleared once it fires. */
  auto: boolean;
}

const starts = new Map<string, ProjectStart>();

export function setProjectStart(start: ProjectStart): void { starts.set(start.projectId, start); }
/** Kept until the coordinator is launched, so leaving the launcher loses nothing. */
export function projectStartFor(projectId: string): ProjectStart | undefined { return starts.get(projectId); }
export function clearProjectStart(projectId: string): void { starts.delete(projectId); }

/** Opens the launcher set to start the new project's coordinator. */
export function startProjectCoordinator(start: ProjectStart): void {
  setProjectStart(start);
  navigateToHash(buildRouteHash('/new', newProjectCoordinatorSearch(start.projectId)));
}

/**
 * The project's description: what to work on, then the folders by machine. Every
 * agent of the project reads it at launch, so the coordinator can put the right
 * folder on each task chain itself.
 */
export function projectBrief(work: string, folders: ReadonlyArray<ContextFolder>): string {
  const parts = [work.trim()];
  if (folders.length) parts.push(`Folders:\n${folders.map(f => `- ${f.path} (on ${f.machine})`).join('\n')}`);
  return parts.filter(Boolean).join('\n\n');
}

/** The first folder of each machine: where the project's agents find it there. */
export function folderPerMachine(folders: ReadonlyArray<ContextFolder>): ContextFolder[] {
  return folders.filter((f, i) => folders.findIndex(other => other.bridgeId === f.bridgeId) === i);
}

/** More files than this in one dropped folder is a checkout, not context. */
export const DROPPED_FOLDER_MAX_FILES = 40;
const SKIPPED = new Set(['node_modules', '__pycache__']);

export interface DroppedFiles { files: Array<{ file: File; name: string }>; tooBig: string[] }

/** The files of a drop. A folder is read through, without hidden or vendored entries. */
export async function readDrop(data: DataTransfer | null): Promise<DroppedFiles> {
  const out: DroppedFiles = { files: [], tooBig: [] };
  if (!data) return out;
  // Entries must be taken before the first await: the list is emptied after the event.
  const entries = Array.from(data.items || [])
    .filter(item => item.kind === 'file')
    .map(item => ({ entry: item.webkitGetAsEntry?.() ?? null, file: item.getAsFile?.() ?? null }));
  if (!entries.length) return { files: Array.from(data.files || []).map(file => ({ file, name: file.name })), tooBig: [] };
  for (const { entry, file } of entries) {
    if (!entry?.isDirectory) { if (file) out.files.push({ file, name: file.name }); continue; }
    const found: DroppedFiles['files'] = [];
    if (await readFolder(entry as FileSystemDirectoryEntry, entry.name, found)) out.files.push(...found);
    else out.tooBig.push(entry.name);
  }
  return out;
}

/** False once the folder holds more than DROPPED_FOLDER_MAX_FILES. */
async function readFolder(dir: FileSystemDirectoryEntry, path: string, found: DroppedFiles['files']): Promise<boolean> {
  const reader = dir.createReader();
  for (;;) {
    // One call returns only part of a large folder; an empty answer ends it.
    const batch = await new Promise<FileSystemEntry[]>((resolve, reject) => reader.readEntries(resolve, reject));
    if (!batch.length) return true;
    for (const entry of batch) {
      if (entry.name.startsWith('.') || SKIPPED.has(entry.name)) continue;
      const name = `${path}/${entry.name}`;
      if (entry.isDirectory) {
        if (!await readFolder(entry as FileSystemDirectoryEntry, name, found)) return false;
      } else {
        if (found.length >= DROPPED_FOLDER_MAX_FILES) return false;
        found.push({ name, file: await new Promise<File>((resolve, reject) => (entry as FileSystemFileEntry).file(resolve, reject)) });
      }
    }
  }
}
