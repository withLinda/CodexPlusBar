import { mkdir, chmod, open, rename, unlink } from 'node:fs/promises';
import { join } from 'node:path';
import { homedir } from 'node:os';
import { randomUUID } from 'node:crypto';
import { limits, periodMs, type Cooldown, type Cooldowns, type Mode } from '../shared/contracts.js';

export type HistoryEntry = { atMs: number; code: string; credentialID: string | null };
export type SelectorState = {
  schemaVersion: 3; policyVersion: 3; desiredMode: Mode; cooldowns: Cooldowns;
  recentHistory: HistoryEntry[]; maintenanceRecovery: boolean; diagnostic?: 'persistence-unavailable';
};
export const initialState = (): SelectorState => ({ schemaVersion: 3, policyVersion: 3, desiredMode: 'paused', cooldowns: {}, recentHistory: [], maintenanceRecovery: false });
const object = (v: unknown): v is Record<string, unknown> => v !== null && typeof v === 'object' && !Array.isArray(v);
const exact = (v: Record<string, unknown>, keys: string[]) => Object.keys(v).length === keys.length && keys.every(key => key in v);
const time = (v: unknown): v is number => typeof v === 'number' && Number.isSafeInteger(v) && v >= 0;
const fields = ['identityKey', 'failedAtMs', 'resetAtMs', 'reason', 'source'];
// The legacy exception is limited to long waits with a plausible absolute
// Codex reset (Unix seconds). This filter alone never proves renewal.
function legacyCandidate(limit: Record<string, unknown>): boolean {
  if (limit.reason !== 'quota' || limit.source !== 'provider' || !time(limit.failedAtMs) || !time(limit.resetAtMs)) return false;
  const duration = limit.resetAtMs - limit.failedAtMs;
  return limit.resetAtMs % 1000 === 0 && duration > periodMs.fiveHour && duration <= periodMs.sevenDay;
}
function validLimit(key: string, limit: unknown): limit is Cooldown {
  if (!object(limit) || limit.identityKey !== key || !time(limit.failedAtMs) || !time(limit.resetAtMs) ||
      limit.resetAtMs <= limit.failedAtMs || limit.resetAtMs - limit.failedAtMs > 31 * 86_400_000 ||
      (limit.reason !== 'quota' && limit.reason !== 'long-rate-limit') ||
      (limit.source !== 'provider' && limit.source !== 'usage' && limit.source !== 'fallback')) return false;
  if ('legacy' in limit) return limit.legacy === true && exact(limit, [...fields, 'legacy']) && legacyCandidate(limit);
  if (!('scope' in limit)) return exact(limit, fields);
  const scope = limit.scope;
  if (!exact(limit, [...fields, 'scope']) || limit.reason !== 'quota' || limit.source !== 'provider' || !object(scope) ||
      (scope.window !== 'fiveHour' && scope.window !== 'sevenDay') || limit.resetAtMs - limit.failedAtMs > periodMs[scope.window] ||
      typeof scope.modelKey !== 'string' || !/^[a-f0-9]{64}$/.test(scope.modelKey)) return false;
  return exact(scope, ['window', 'modelKey']) ||
    (exact(scope, ['window', 'modelKey', 'confirmAfterMs']) && time(scope.confirmAfterMs) &&
     scope.confirmAfterMs > limit.failedAtMs && scope.confirmAfterMs < limit.resetAtMs);
}

// Only a v1 file proves that a timer came from the old single-deadline store.
// v2 unscoped timers may be newer budget failures. Never retag those by shape.
function migrate(value: unknown): unknown {
  if (!object(value) || !object(value.cooldowns) || value.schemaVersion !== value.policyVersion) return value;
  if (value.schemaVersion === 2) {
    if (Object.values(value.cooldowns).some(records => !Array.isArray(records) ||
        records.some(limit => object(limit) && 'legacy' in limit))) return value;
    return { ...value, schemaVersion: 3, policyVersion: 3 };
  }
  if (value.schemaVersion !== 1) return value;
  const cooldowns: Cooldowns = Object.create(null);
  for (const [key, limit] of Object.entries(value.cooldowns)) {
    if (!object(limit) || !exact(limit, fields) || !validLimit(key, limit)) return value;
    cooldowns[key] = [legacyCandidate(limit) ? { ...limit, legacy: true } : limit];
  }
  return { ...value, schemaVersion: 3, policyVersion: 3, cooldowns };
}

function valid(v: unknown): v is SelectorState {
  if (!object(v) || !exact(v, ['schemaVersion', 'policyVersion', 'desiredMode', 'cooldowns', 'recentHistory', 'maintenanceRecovery']) ||
      v.schemaVersion !== 3 || v.policyVersion !== 3 || (v.desiredMode !== 'paused' && v.desiredMode !== 'auto') || typeof v.maintenanceRecovery !== 'boolean' ||
      !object(v.cooldowns) || Object.keys(v.cooldowns).length > 4096 || !Array.isArray(v.recentHistory) || v.recentHistory.length > 100) return false;
  for (const [key, records] of Object.entries(v.cooldowns)) {
    if (!/^[a-f0-9]{64}$/.test(key) || !Array.isArray(records) || !records.length || records.length > limits.cooldownsPerAccount ||
        !records.every(limit => validLimit(key, limit))) return false;
  }
  return v.recentHistory.every(entry => object(entry) && exact(entry, ['atMs', 'code', 'credentialID']) && time(entry.atMs) &&
    typeof entry.code === 'string' && /^[a-z][a-z-]{0,63}$/.test(entry.code) &&
    (entry.credentialID === null || (typeof entry.credentialID === 'string' && entry.credentialID.length > 0 && entry.credentialID.length <= 512)));
}

export class StateStore {
  constructor(private readonly directory = join(homedir(), '.codexplusbar-selector'), private readonly beforeRename = async () => {}) {}

  async loadState(): Promise<SelectorState> {
    let file;
    try {
      file = await open(join(this.directory, 'state.json'), 'r');
      const stat = await file.stat();
      if (!stat.isFile() || stat.size > 1_048_576) throw new Error('Invalid selector state');
      const buffer = Buffer.alloc(1_048_577);
      let offset = 0;
      while (offset < buffer.length) {
        const { bytesRead } = await file.read(buffer, offset, buffer.length - offset, null);
        if (!bytesRead) break;
        offset += bytesRead;
      }
      if (offset > 1_048_576) throw new Error('Invalid selector state');
      const state = migrate(JSON.parse(buffer.subarray(0, offset).toString('utf8')));
      if (!valid(state)) throw new Error('Invalid selector state');
      return state.maintenanceRecovery ? { ...state, desiredMode: 'paused' } : state;
    } catch (error) {
      return (error as NodeJS.ErrnoException).code === 'ENOENT' ? initialState() : { ...initialState(), diagnostic: 'persistence-unavailable' };
    } finally { await file?.close(); }
  }

  async saveState(state: SelectorState): Promise<void> {
    const bounded = { ...state, recentHistory: state.recentHistory.slice(-100) };
    if (!valid(bounded)) throw new Error('Invalid selector state');
    const data = JSON.stringify(bounded);
    if (Buffer.byteLength(data) > 1_048_576) throw new Error('Selector state too large');
    await mkdir(this.directory, { recursive: true, mode: 0o700 });
    await chmod(this.directory, 0o700);
    const temporary = join(this.directory, `.state-${randomUUID()}.tmp`);
    let file;
    try {
      file = await open(temporary, 'wx', 0o600);
      await file.writeFile(data); await file.sync(); await file.close(); file = undefined;
      await this.beforeRename();
      await rename(temporary, join(this.directory, 'state.json'));
    } finally { await file?.close(); await unlink(temporary).catch(() => {}); }
  }
}
const defaultStore = new StateStore();
export const loadState = () => defaultStore.loadState();
export const saveState = (state: SelectorState) => defaultStore.saveState(state);
