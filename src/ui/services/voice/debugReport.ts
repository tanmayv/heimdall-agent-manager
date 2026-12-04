export type DebugFields = Record<string, string | number | boolean | undefined | readonly number[]>;
export interface VoiceDebugEntry {
  elapsedMs: number;
  at: string;
  kind: string;
  turnId?: string;
  turnSeq?: number;
  fields: DebugFields;
}
export interface VoiceDebugReport {
  version: 1;
  startedAt: string;
  endedAt?: string;
  omitted: number;
  omittedAlerts: number;
  counts: Record<string, number>;
  entries: VoiceDebugEntry[];
}

// Limit both object overhead and JSON size. UTF-8 needs at most three
// bytes per UTF-16 unit, including when JSON escapes a control character.
const MAX_ENTRIES = 2048;
const MAX_JSON_BYTES = 1024 * 1024;

export class VoiceDebugRecorder {
  readonly startedAt = new Date().toISOString();
  private readonly start = performance.now();
  private readonly entries: VoiceDebugEntry[] = [];
  private readonly counts: Record<string, number> = Object.create(null);
  private omitted = 0;
  private omittedAlerts = 0;
  private bytes = 0;
  private endedAt?: string;

  add(kind: string, fields: DebugFields, turn?: { id: string; seq?: number }) {
    if (!this.endedAt) this.append(kind, fields, turn);
  }

  // Operations observed before hangup can settle after the call_end entry.
  addSettlement(kind: 'reply_observation' | 'call_release' | 'warning', fields: DebugFields, turn?: { id: string; seq?: number }) {
    this.append(kind, fields, turn);
  }

  addOmitted(kind: string) {
    this.counts[kind] = (this.counts[kind] ?? 0) + 1;
    this.omit(kind);
  }

  private omit(kind: string) {
    this.omitted++;
    if (kind === 'error' || kind === 'warning') this.omittedAlerts++;
  }

  private append(kind: string, fields: DebugFields, turn?: { id: string; seq?: number }) {
    this.counts[kind] = (this.counts[kind] ?? 0) + 1;
    const terminal = kind === 'call_end';
    if (!terminal && (this.entries.length >= MAX_ENTRIES - 1 ||
        Object.values(fields).some(value => typeof value === 'string' && value.length > MAX_JSON_BYTES / 3))) {
      this.omit(kind);
      return;
    }
    const entry: VoiceDebugEntry = {
      elapsedMs: Math.round(performance.now() - this.start),
      at: new Date().toISOString(), kind, turnId: turn?.id, turnSeq: turn?.seq, fields,
    };
    const bytes = JSON.stringify(entry).length * 3 + 1;
    if (!terminal && this.bytes + bytes > MAX_JSON_BYTES - 512) { this.omit(kind); return; }
    this.entries.push(entry);
    this.bytes += bytes;
  }

  finish(fields: DebugFields, turn?: { id: string; seq?: number }) {
    this.add('call_end', fields, turn);
    this.endedAt = new Date().toISOString();
    return this.snapshot();
  }

  snapshot(): VoiceDebugReport {
    return {
      version: 1, startedAt: this.startedAt, endedAt: this.endedAt,
      omitted: this.omitted, omittedAlerts: this.omittedAlerts,
      counts: { ...this.counts }, entries: this.entries.slice(),
    };
  }
}

export function voiceDebugSetting(userId: string, enabled?: boolean): boolean {
  if (!userId) return false;
  try {
    const key = 'heimdall-voice-debug-report:' + userId;
    if (enabled === true) localStorage.setItem(key, '1');
    else if (enabled === false) localStorage.removeItem(key);
    return localStorage.getItem(key) === '1';
  } catch { return false; }
}

// Local, fixed messages and stack frames only. Arbitrary exception messages
// may contain a provider URL, request parameters, or credentials.
export function debugStack(error: unknown): string | undefined {
  if (!(error instanceof Error) || typeof error.stack !== 'string') return;
  return error.stack.split('\n').slice(1, 9)
    .map(line => line.match(/(?:^|[/\\])([\w.-]+)(?:\?[^\s)]*)?(:\d+:\d+)\)?$/)?.slice(1).join(''))
    .filter(Boolean).join('\n') || undefined;
}
