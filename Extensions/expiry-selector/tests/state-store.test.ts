import { readFile, writeFile, mkdtemp, rm, stat } from 'node:fs/promises';
import { join } from 'node:path';
import { expect, test } from 'vitest';
import { StateStore, initialState } from '../src/plugin/state-store.js';

test('private atomic state survives restart; failed write preserves exhaustion', async () => {
  const directory = await mkdtemp(join(process.env.TMPDIR!, 'expiry-state-'));
  try {
    const store = new StateStore(directory), state = initialState();
    expect(await store.loadState()).toEqual(state);
    const key = 'a'.repeat(64);
    state.desiredMode = 'auto';
    state.cooldowns[key] = [{ identityKey: key, failedAtMs: 1_800_000_000_000, resetAtMs: 1_800_003_600_000, reason: 'quota', source: 'fallback' }];
    state.recentHistory = Array.from({ length: 105 }, (_, index) => ({ atMs: 1_800_000_000_000 + index, code: 'cooldown', credentialID: 'fixture-a' }));
    await store.saveState(state);
    const restored = await new StateStore(directory).loadState();
    expect(restored.desiredMode).toBe('auto');
    expect(restored.cooldowns).toEqual(state.cooldowns);
    expect(restored.recentHistory).toHaveLength(100);
    const before = await readFile(join(directory, 'state.json'), 'utf8');
    const failing = new StateStore(directory, async () => { throw new Error('fixture write failure'); });
    await expect(failing.saveState(initialState())).rejects.toThrow();
    expect(await readFile(join(directory, 'state.json'), 'utf8')).toBe(before);
    expect((await stat(join(directory, 'state.json'))).mode & 0o777).toBe(0o600);
    expect((await stat(directory)).mode & 0o777).toBe(0o700);
  } finally { await rm(directory, { recursive: true, force: true }); }
});

test('old timers migrate without guesses or writes, then coexist with scoped cooldowns across restart', async () => {
  const dir = await mkdtemp(join(process.env.TMPDIR!, 'expiry-legacy-'));
  try {
    const key = 'b'.repeat(64), path = join(dir, 'state.json'), store = new StateStore(dir);
    const prior = { identityKey: key, failedAtMs: 1000, resetAtMs: 100_000, reason: 'quota', source: 'provider' };
    const legacy = JSON.stringify({ schemaVersion: 1, policyVersion: 1, desiredMode: 'auto', maintenanceRecovery: false,
      cooldowns: { [key]: prior }, recentHistory: [{ atMs: 1000, code: 'cooldown', credentialID: null }] });
    await writeFile(path, legacy, { mode: 0o600 });
    const state = await store.loadState();
    expect(state).toMatchObject({ schemaVersion: 3, desiredMode: 'auto', cooldowns: { [key]: [prior] }, recentHistory: [{ code: 'cooldown' }] });
    expect(await readFile(path, 'utf8')).toBe(legacy);
    const scoped = { ...prior, reason: 'quota' as const, source: 'provider' as const,
      scope: { window: 'fiveHour' as const, modelKey: 'c'.repeat(64), confirmAfterMs: 2000 } };
    state.cooldowns[key]!.push(scoped);
    await store.saveState(state);
    expect(await new StateStore(dir).loadState()).toEqual(state);
    for (const extra of [{ window: 'all' }, { modelKey: '' }, { confirmAfterMs: 999 }, { confirmAfterMs: 100_001 }, { raw: 'private' }]) {
      await writeFile(path, JSON.stringify({ ...state, cooldowns: { [key]: [{ ...scoped, scope: { ...scoped.scope, ...extra } }] } }));
      expect((await store.loadState()).diagnostic).toBe('persistence-unavailable');
    }
    await writeFile(path, JSON.stringify({ ...JSON.parse(legacy), cooldowns: { [key]: scoped } }));
    expect((await store.loadState()).diagnostic).toBe('persistence-unavailable');
  } finally { await rm(dir, { recursive: true, force: true }); }
});

test('only original v1 long provider quota timers gain legacy provenance, preserved on the first real save', async () => {
  const dir = await mkdtemp(join(process.env.TMPDIR!, 'expiry-provenance-'));
  try {
    const path = join(dir, 'state.json'), store = new StateStore(dir), key = '1'.repeat(64);
    const old = { identityKey: key, failedAtMs: 1_800_000_000_123, resetAtMs: 1_800_086_400_000, reason: 'quota', source: 'provider' };
    const load = async (version: number, record: object) => {
      const bytes = JSON.stringify({ ...initialState(), schemaVersion: version, policyVersion: version,
        cooldowns: { [key]: version === 1 ? record : [record] } });
      await writeFile(path, bytes, { mode: 0o600 });
      const state = await store.loadState();
      expect(await readFile(path, 'utf8')).toBe(bytes);
      return state;
    };
    const migrated = await load(1, old);
    expect(migrated.cooldowns[key]).toEqual([{ ...old, legacy: true }]);
    await store.saveState(migrated);
    expect(await new StateStore(dir).loadState()).toEqual(migrated);
    for (const change of [{ reason: 'long-rate-limit' }, { source: 'usage' }, { source: 'fallback' },
      { resetAtMs: 1_800_018_000_000 }, { resetAtMs: 1_800_604_801_000 }, { resetAtMs: old.resetAtMs + 1 }]) {
      const record = { ...old, ...change };
      expect((await load(1, record)).cooldowns[key]).toEqual([record]);
      expect((await load(3, { ...record, legacy: true })).diagnostic).toBe('persistence-unavailable');
    }
    // 0.6.1 also wrote unscoped budgets. The five old fields alone cannot identify their origin.
    expect((await load(2, old)).cooldowns[key]).toEqual([old]);
    const scoped = { ...old, scope: { window: 'sevenDay', modelKey: 'b'.repeat(64), confirmAfterMs: old.failedAtMs + 20 } };
    expect((await load(2, scoped)).cooldowns[key]).toEqual([scoped]);
    for (const version of [1, 2]) expect((await load(version, { ...old, legacy: true })).diagnostic).toBe('persistence-unavailable');
    for (const invalid of [{ ...old, legacy: false }, { ...scoped, legacy: true }, { ...old, legacy: true, extra: 'raw' }]) {
      expect((await load(3, invalid)).diagnostic).toBe('persistence-unavailable');
    }
  } finally { await rm(dir, { recursive: true, force: true }); }
});

test.each(['{invalid', '{"schemaVersion":2}', '{"access":"not-a-state"}'])('corrupt state %s pauses without silently overwriting it', async content => {
  const directory = await mkdtemp(join(process.env.TMPDIR!, 'expiry-state-'));
  try {
    await writeFile(join(directory, 'state.json'), content);
    const restored = await new StateStore(directory).loadState();
    expect(restored.desiredMode).toBe('paused');
    expect(restored.diagnostic).toBe('persistence-unavailable');
    expect(await readFile(join(directory, 'state.json'), 'utf8')).toBe(content);
  } finally { await rm(directory, { recursive: true, force: true }); }
});

test('maintenance recovery is paused even when saved desired mode is auto', async () => {
  const directory = await mkdtemp(join(process.env.TMPDIR!, 'expiry-state-'));
  try {
    const store = new StateStore(directory), state = initialState();
    state.desiredMode = 'auto'; state.maintenanceRecovery = true;
    await store.saveState(state);
    expect(await store.loadState()).toMatchObject({ desiredMode: 'paused', maintenanceRecovery: true });
    await expect(store.saveState({ ...state, accessToken: 'fixture' } as typeof state)).rejects.toThrow();
  } finally { await rm(directory, { recursive: true, force: true }); }
});
