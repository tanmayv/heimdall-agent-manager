/**
 * Import a skill in the browser (docs/plans/skills-catalog-and-usage.md §6.4): a
 * pasted or uploaded SKILL.md, a folder, or a .zip. Frontmatter `name` and
 * `description` fill the form and are stripped from the body; every other file
 * becomes an extra file. Nothing here touches the network: the result is plaintext
 * that the form seals on save.
 */
import { SKILL_BODY_MAX_BYTES, SKILL_FILES_MAX, SKILL_FILES_MAX_BYTES, type SkillFile } from '../../api/skillCatalog';
import { crc32 } from '../../utils/htmlBundle';
import { skillLimitErrors, slugify, validateSkillFilePath } from './skillModel';

export class SkillImportError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'SkillImportError';
  }
}

export interface ImportedSkill {
  slug: string;
  title: string;
  description: string;
  body: string;
  files: SkillFile[];
  /** Non-fatal notes for the user: skipped files, missing name and so on. */
  warnings: string[];
}

/** One file of a folder or archive, path relative to what the user picked. */
export interface ImportEntry {
  path: string;
  bytes: Uint8Array;
}

/* ------------------------------------------------------------------ *
 * Frontmatter
 * ------------------------------------------------------------------ */

function unquote(value: string): string {
  const v = value.trim();
  if (v.length >= 2 && ((v.startsWith('"') && v.endsWith('"')) || (v.startsWith("'") && v.endsWith("'")))) {
    const inner = v.slice(1, -1);
    return v.startsWith('"') ? inner.replace(/\\"/g, '"').replace(/\\n/g, '\n') : inner.replace(/''/g, "'");
  }
  return v;
}

/**
 * Split YAML frontmatter from a SKILL.md. Handles the subset skills use: `key: value`
 * scalars (plain or quoted) and `>` / `|` block scalars. Unknown keys are kept in
 * `data` but ignored by the importer. A file without a closing `---` has no
 * frontmatter and is returned whole as the body.
 */
export function parseSkillFrontmatter(text: string): { data: Record<string, string>; body: string; hasFrontmatter: boolean } {
  const source = text.replace(/^﻿/, '').replace(/\r\n?/g, '\n');
  if (!source.startsWith('---\n')) return { data: {}, body: source, hasFrontmatter: false };
  const end = source.indexOf('\n---', 3);
  if (end < 0) return { data: {}, body: source, hasFrontmatter: false };
  const afterFence = source.indexOf('\n', end + 4);
  const fenceLine = source.slice(end + 1, afterFence < 0 ? undefined : afterFence);
  if (fenceLine.trim() !== '---') return { data: {}, body: source, hasFrontmatter: false };
  const yaml = source.slice(4, end);
  const body = afterFence < 0 ? '' : source.slice(afterFence + 1).replace(/^\n+/, '');

  const data: Record<string, string> = {};
  const lines = yaml.split('\n');
  for (let i = 0; i < lines.length; i += 1) {
    const match = /^([A-Za-z0-9_-]+):\s*(.*)$/.exec(lines[i]);
    if (!match) continue;
    const key = match[1];
    const rest = match[2];
    if (/^[>|][+-]?\s*$/.test(rest)) {
      const folded = rest.startsWith('>');
      const block: string[] = [];
      while (i + 1 < lines.length && (/^\s+\S/.test(lines[i + 1]) || lines[i + 1].trim() === '')) {
        i += 1;
        block.push(lines[i].trim());
      }
      data[key] = (folded ? block.join(' ').replace(/\s+/g, ' ') : block.join('\n')).trim();
      continue;
    }
    // Plain multi-line scalars continue on more-indented lines.
    let value = unquote(rest);
    while (!/^["']/.test(rest.trim()) && i + 1 < lines.length && /^\s+\S/.test(lines[i + 1]) && !/^\s+[A-Za-z0-9_-]+:\s/.test(lines[i + 1])) {
      i += 1;
      value = `${value} ${lines[i].trim()}`.trim();
    }
    data[key] = value;
  }
  return { data, body, hasFrontmatter: true };
}

/** Import one SKILL.md text. `fallbackName` (a folder name) is used when there is no `name`. */
export function importSkillMarkdown(text: string, fallbackName = ''): ImportedSkill {
  const { data, body } = parseSkillFrontmatter(text);
  const warnings: string[] = [];
  const name = data.name || fallbackName;
  const slug = slugify(name);
  if (!name) warnings.push('The SKILL.md has no name in its frontmatter; choose one below.');
  else if (slug !== name) warnings.push(`The name “${name}” was changed to “${slug}” to fit the naming rule.`);
  if (!data.description) warnings.push('The SKILL.md has no description in its frontmatter.');
  return {
    slug,
    title: data.title || '',
    description: data.description || '',
    body,
    files: [],
    warnings,
  };
}

/* ------------------------------------------------------------------ *
 * Folders and archives
 * ------------------------------------------------------------------ */

const utf8Strict = new TextDecoder('utf-8', { fatal: true });

function isJunkPath(path: string): boolean {
  const segments = path.split('/');
  const base = segments[segments.length - 1];
  return segments.includes('__MACOSX') || base === '.DS_Store' || base === 'Thumbs.db' || segments.includes('.git');
}

function dirname(path: string): string {
  const slash = path.lastIndexOf('/');
  return slash < 0 ? '' : path.slice(0, slash);
}

function basename(path: string): string {
  const slash = path.lastIndexOf('/');
  return slash < 0 ? path : path.slice(slash + 1);
}

/**
 * Turn the files of a folder or archive into a skill. The shallowest SKILL.md is the
 * body; its directory is the skill root, and every other text file under that root
 * becomes an extra file at its path relative to the root. Files outside the root and
 * OS junk are skipped with a warning; binary files are refused, because extra files
 * are stored as text.
 */
export function importSkillEntries(entries: readonly ImportEntry[], containerName = ''): ImportedSkill {
  const usable = entries
    .map((entry) => ({ ...entry, path: entry.path.replace(/^\.\//, '').replace(/^\/+/, '') }))
    .filter((entry) => entry.path && !entry.path.endsWith('/') && !isJunkPath(entry.path));
  const skillFiles = usable
    .filter((entry) => basename(entry.path).toLowerCase() === 'skill.md')
    .sort((a, b) => a.path.split('/').length - b.path.split('/').length || a.path.localeCompare(b.path));
  if (skillFiles.length === 0) throw new SkillImportError('No SKILL.md was found. A skill folder needs a SKILL.md at its top level.');
  const main = skillFiles[0];
  const root = dirname(main.path);
  const prefix = root ? `${root}/` : '';

  let text: string;
  try {
    text = utf8Strict.decode(main.bytes);
  } catch {
    throw new SkillImportError('SKILL.md is not valid UTF-8 text.');
  }
  const folderName = root ? basename(root) : containerName.replace(/\.zip$/i, '');
  const skill = importSkillMarkdown(text, folderName);

  const files: SkillFile[] = [];
  const outside: string[] = [];
  const binary: string[] = [];
  for (const entry of usable) {
    if (entry === main) continue;
    if (!entry.path.startsWith(prefix)) {
      outside.push(entry.path);
      continue;
    }
    const rel = entry.path.slice(prefix.length);
    const pathError = validateSkillFilePath(rel);
    if (pathError) throw new SkillImportError(`“${rel}”: ${pathError}`);
    try {
      files.push({ path: rel, content: utf8Strict.decode(entry.bytes) });
    } catch {
      binary.push(rel);
    }
  }
  if (binary.length) throw new SkillImportError(`Extra files must be text. Not text: ${binary.slice(0, 5).join(', ')}${binary.length > 5 ? '…' : ''}`);
  if (outside.length) skill.warnings.push(`Skipped ${outside.length} file${outside.length === 1 ? '' : 's'} outside the skill folder.`);
  files.sort((a, b) => a.path.localeCompare(b.path));
  const limitErrors = skillLimitErrors(skill.body, files);
  if (limitErrors.length) throw new SkillImportError(limitErrors.join(' '));
  return { ...skill, files };
}

/* ------------------------------------------------------------------ *
 * ZIP reading
 * ------------------------------------------------------------------ */

/** Generous bounds: well above the skill limits so the limit check gives the message. */
export const SKILL_ZIP_LIMITS = Object.freeze({
  archiveBytes: 8 * 1024 * 1024,
  entries: 256,
  expandedBytes: SKILL_BODY_MAX_BYTES + SKILL_FILES_MAX_BYTES + 1024 * 1024,
});

async function inflateRaw(raw: Uint8Array, limit: number, path: string): Promise<Uint8Array> {
  const stream = new Blob([raw as unknown as BlobPart]).stream().pipeThrough(new DecompressionStream('deflate-raw'));
  const reader = stream.getReader();
  const out = new Uint8Array(limit);
  let length = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if (length + value.length > limit) {
        await reader.cancel().catch(() => {});
        throw new SkillImportError(`“${path}” expands beyond its declared size.`);
      }
      out.set(value, length);
      length += value.length;
    }
  } catch (err) {
    if (err instanceof SkillImportError) throw err;
    throw new SkillImportError(`“${path}” could not be decompressed.`);
  }
  return out.subarray(0, length);
}

/**
 * Read the files of a ZIP archive: stored and deflate members only, no encryption,
 * no Zip64, bounded entry count and expanded size, CRC checked.
 */
export async function readSkillZip(data: Uint8Array): Promise<ImportEntry[]> {
  if (data.length > SKILL_ZIP_LIMITS.archiveBytes) throw new SkillImportError('The archive is larger than 8 MiB.');
  if (data.length < 22) throw new SkillImportError('This is not a ZIP archive.');
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  const u16 = (o: number) => view.getUint16(o, true);
  const u32 = (o: number) => view.getUint32(o, true);
  let eocd = -1;
  for (let i = data.length - 22; i >= Math.max(0, data.length - 22 - 0xffff); i -= 1) {
    if (u32(i) === 0x06054b50) { eocd = i; break; }
  }
  if (eocd < 0) throw new SkillImportError('This is not a ZIP archive.');
  const count = u16(eocd + 10);
  const cdSize = u32(eocd + 12);
  const cdOffset = u32(eocd + 16);
  if (count === 0xffff || cdOffset === 0xffffffff) throw new SkillImportError('Zip64 archives are not supported.');
  if (count > SKILL_ZIP_LIMITS.entries) throw new SkillImportError(`The archive has ${count} entries; at most ${SKILL_ZIP_LIMITS.entries} are read.`);
  if (cdOffset + cdSize > eocd) throw new SkillImportError('The archive is corrupt.');

  const out: ImportEntry[] = [];
  let expanded = 0;
  let pos = cdOffset;
  const decoder = new TextDecoder('utf-8');
  for (let n = 0; n < count; n += 1) {
    if (pos + 46 > cdOffset + cdSize || u32(pos) !== 0x02014b50) throw new SkillImportError('The archive is corrupt.');
    const flags = u16(pos + 8);
    const method = u16(pos + 10);
    const crc = u32(pos + 16);
    const compressed = u32(pos + 20);
    const size = u32(pos + 24);
    const nameLen = u16(pos + 28);
    const localOffset = u32(pos + 42);
    const path = decoder.decode(data.subarray(pos + 46, pos + 46 + nameLen));
    pos += 46 + nameLen + u16(pos + 30) + u16(pos + 32);
    if (path.endsWith('/')) continue;
    if (flags & 0x0001) throw new SkillImportError(`“${path}” is encrypted; encrypted archives are not supported.`);
    if (method !== 0 && method !== 8) throw new SkillImportError(`“${path}” uses an unsupported compression method.`);
    if (isJunkPath(path)) continue;
    expanded += size;
    if (expanded > SKILL_ZIP_LIMITS.expandedBytes) throw new SkillImportError('The archive expands past the skill size limits.');
    if (localOffset + 30 > data.length || u32(localOffset) !== 0x04034b50) throw new SkillImportError('The archive is corrupt.');
    const dataOffset = localOffset + 30 + u16(localOffset + 26) + u16(localOffset + 28);
    if (dataOffset + compressed > data.length) throw new SkillImportError('The archive is corrupt.');
    const raw = data.subarray(dataOffset, dataOffset + compressed);
    const bytes = method === 0 ? raw : await inflateRaw(raw, size, path);
    if (bytes.length !== size || crc32(bytes) !== crc) throw new SkillImportError(`“${path}” failed its checksum.`);
    out.push({ path, bytes: new Uint8Array(bytes) });
  }
  return out;
}

/* ------------------------------------------------------------------ *
 * Browser File inputs
 * ------------------------------------------------------------------ */

async function fileBytes(file: File): Promise<Uint8Array> {
  return new Uint8Array(await file.arrayBuffer());
}

/**
 * Import whatever the user picked: one SKILL.md / .md file, one .zip, or the files of
 * a folder (`webkitRelativePath` set by a directory input).
 */
export async function importSkillFromFiles(list: ArrayLike<File>): Promise<ImportedSkill> {
  const files = Array.from(list);
  if (files.length === 0) throw new SkillImportError('Choose a SKILL.md, a folder or a .zip.');
  if (files.length === 1 && /\.zip$/i.test(files[0].name)) {
    return importSkillEntries(await readSkillZip(await fileBytes(files[0])), files[0].name);
  }
  if (files.length === 1 && !(files[0] as File & { webkitRelativePath?: string }).webkitRelativePath) {
    const file = files[0];
    if (file.size > SKILL_BODY_MAX_BYTES * 2) throw new SkillImportError('That file is too large to be a SKILL.md.');
    let text: string;
    try {
      text = utf8Strict.decode(await fileBytes(file));
    } catch {
      throw new SkillImportError('That file is not UTF-8 text.');
    }
    const skill = importSkillMarkdown(text, /^skill\.md$/i.test(file.name) ? '' : file.name.replace(/\.(md|markdown)$/i, ''));
    const limitErrors = skillLimitErrors(skill.body, []);
    if (limitErrors.length) throw new SkillImportError(limitErrors.join(' '));
    return skill;
  }
  // Skip OS and VCS junk (.git/, .DS_Store, __MACOSX/) BEFORE the count and size
  // checks: a cloned skill folder carries a .git directory that is never imported.
  const relPath = (file: File) => (file as File & { webkitRelativePath?: string }).webkitRelativePath || file.name;
  const kept = files.filter((file) => !isJunkPath(relPath(file)));
  if (kept.length > SKILL_ZIP_LIMITS.entries) throw new SkillImportError(`That folder has ${kept.length} files; a skill can carry at most ${SKILL_FILES_MAX} extra files.`);
  const total = kept.reduce((sum, file) => sum + file.size, 0);
  if (total > SKILL_ZIP_LIMITS.expandedBytes) throw new SkillImportError('That folder is larger than the skill size limits.');
  const entries: ImportEntry[] = [];
  for (const file of kept) {
    entries.push({ path: relPath(file), bytes: await fileBytes(file) });
  }
  return importSkillEntries(entries);
}
