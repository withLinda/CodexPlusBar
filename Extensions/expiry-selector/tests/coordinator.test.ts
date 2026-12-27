import { readFile } from 'node:fs/promises';
import { expect, test } from 'vitest';
import { SelectorCoordinator, type CoordinatorDependencies, type NativeAccess } from '../src/plugin/coordinator.js';
import { initialState } from '../src/plugin/state-store.js';
import type { SelectorExportV1 } from '../src/shared/contracts.js';
const fixture = JSON.parse(await readFile(new URL('./fixtures/selector-v1.json', import.meta.url), 'utf8')) as SelectorExportV1;
const now = 1_800_000_000_000;
const gate = () => Promise.withResolvers<void>();
async function harness(version = '2.2.6') {
  let snapshot = structuredClone(fixture), active = 'credential-b', owns = true, competitor = false, failSave = false, failActivate = false, missing = false;
  let resolveGate: ReturnType<typeof gate> | null = null, activateGate: ReturnType<typeof gate> | null = null;
  const resolveStarted = gate(), activateStarted = gate(), activations: string[] = [], saved: any[] = [];
  const adapter: NativeAccess = {
    locationKey: '/one', version: () => version,
    compatibilityIssue: () => null,
    async pluginIDs() { return competitor ? ['openchamber-limit-failover'] : []; },
    async connections() { return snapshot.accounts.map(row => ({ id: row.credentialID, label: row.label, method: 'oauth' })); },
    async activeID() { return active; },
    async validateIdentity(id) { resolveStarted.resolve(); await resolveGate?.promise;
      const row = snapshot.accounts.find(row => row.credentialID === id)!;
      return { identityKey: row.identityKey, accountID: row.accountID, methodID: 'chatgpt-browser' }; },
    async activate(id) { activateStarted.resolve(); await activateGate?.promise; if (failActivate) throw new Error('fixture activation');
      activations.push(id); if (!missing) active = id; },
  };
  const dependencies: CoordinatorDependencies = {
    now: () => now, owns: () => owns,
    readSnapshot: async () => ({ ok: true, snapshot: structuredClone(snapshot), exclusions: [] }),
    loadState: async () => initialState(), saveState: async value => { if (failSave) throw new Error('fixture persistence'); saved.push(structuredClone(value)); },
  };
  const coordinator = new SelectorCoordinator(dependencies);
  await coordinator.initialize(); const detach = coordinator.attach(adapter);
  return { coordinator, adapter, dependencies, activations, saved, resolveStarted, activateStarted, detach,
    setResolveGate(value: ReturnType<typeof gate>) { resolveGate = value; }, setActivateGate(value: ReturnType<typeof gate>) { activateGate = value; },
    setCompetitor() { competitor = true; }, setFailSave() { failSave = true; }, setFailActivate(value: boolean) { failActivate = value; },
    setMissing() { missing = true; }, setOwner(value: boolean) { owns = value; },
    setActive(value: string) { active = value; }, update(value: SelectorExportV1) { snapshot = value; },
  };
}

test.each(['2.2.6', '2.2.7', '2.3.0', '2.99.0', '3.0.0', '3.0.0-dev', ''])
('capable runtime %s permits preview and selection across locations without a version pin', async version => {
  const h = await harness(version);
  h.coordinator.attach({ ...h.adapter, locationKey: '/two' });
  expect(await h.coordinator.recheck('preview')).toMatchObject({ mode: 'paused', nextCredentialID: 'credential-a' });
  expect(h.activations).toEqual([]);
  await h.coordinator.setMode('auto', 'enable');
  expect(await h.coordinator.requestSelection('prompt', '/two')).toMatchObject({ action: 'activate', credentialID: 'credential-a' });
  expect(h.activations).toEqual(['credential-a']);
});

test.each(['native-api-unavailable', 'hooks-unavailable', 'hooks-not-ready', 'lifecycle-unavailable'] as const)
('runtime issue %s blocks selection and retry in any attached location', async issue => {
  for (const secondary of [false, true]) {
    const h = await harness();
    await h.coordinator.setMode('auto', 'enable');
    if (secondary) h.coordinator.attach({ ...h.adapter, locationKey: '/two', compatibilityIssue: () => issue });
    else h.adapter.compatibilityIssue = () => issue;
    await expect(h.coordinator.setMode('auto', 'resume')).rejects.toThrow(issue);
    expect(await h.coordinator.requestSelection('prompt', '/one')).toMatchObject({ action: 'blocked', code: issue });
    expect(await h.coordinator.handleRetry({ locationKey: '/one', sessionID: 's', modelID: 'm', attempt: 2,
      identityKey: fixture.accounts[1]!.identityKey, errorType: 'provider.quota' })).toBeNull();
    expect(h.activations).toEqual([]);
  }
});

test('losing a required API during identity resolution cancels activation', async () => {
  const h = await harness(); await h.coordinator.setMode('auto', 'enable');
  const resolve = gate(); h.setResolveGate(resolve);
  const selection = h.coordinator.requestSelection('prompt'); await h.resolveStarted.promise;
  h.adapter.compatibilityIssue = () => 'native-api-unavailable';
  resolve.resolve();
  expect(await selection).toMatchObject({ action: 'blocked', code: 'native-api-unavailable' });
  expect(h.activations).toEqual([]);
});

test('50 simultaneous triggers coalesce into one verified native activation', async () => {
  const h = await harness(); await h.coordinator.setMode('auto', 'enable');
  const decisions = await Promise.all(Array.from({ length: 50 }, () => h.coordinator.requestSelection('prompt', '/one')));
  expect(h.activations).toEqual(['credential-a']);
  expect(decisions.every(value => value.action === 'activate' || value.action === 'keep')).toBe(true);
});
test('preview and Auto prefer full weekly quota, then full 5H, then sooner reset, then fewer days left', async () => {
  const h = await harness(), snapshot = structuredClone(fixture);
  const a = snapshot.accounts[0]!.usage!, b = snapshot.accounts[1]!.usage!;
  a.fiveHour.remainingPercent = 100;
  b.sevenDay = { state: 'available', remainingPercent: 100, resetAtMs: now + 604_800_000 };
  b.fiveHour.resetAtMs = now + 10 * 60_000;
  h.update(snapshot); h.setActive('credential-a');
  expect(await h.coordinator.recheck('weekly-preview')).toMatchObject({ mode: 'paused', nextCredentialID: 'credential-b' });
  expect(h.activations).toEqual([]);
  await h.coordinator.setMode('auto', 'enable');
  expect(await h.coordinator.requestSelection('prompt', '/one')).toMatchObject({ action: 'activate', credentialID: 'credential-b' });
  b.sevenDay.remainingPercent = 99;
  b.observedAtMs = now - 1000;
  snapshot.sequence++;
  h.update(snapshot);
  expect(await h.coordinator.requestSelection('snapshot', '/one')).toMatchObject({ action: 'activate', credentialID: 'credential-a' });
  a.fiveHour.remainingPercent = 99;
  a.observedAtMs = now;
  snapshot.sequence++;
  h.update(snapshot);
  expect(await h.coordinator.requestSelection('snapshot', '/one')).toMatchObject({ action: 'activate', credentialID: 'credential-b' });
  b.fiveHour.resetAtMs = a.fiveHour.resetAtMs;
  b.observedAtMs = now;
  snapshot.sequence++;
  h.update(snapshot);
  expect(await h.coordinator.requestSelection('snapshot', '/one')).toMatchObject({ action: 'activate', credentialID: 'credential-a' });
  expect(h.activations).toEqual(['credential-b', 'credential-a', 'credential-b', 'credential-a']);
});
test('the paused 5H choice is rechecked if the reset passes during identity verification', async () => {
  const h = await harness(), snapshot = structuredClone(fixture);
  const a = snapshot.accounts[0]!, b = snapshot.accounts[1]!;
  a.entitlement!.expiresAtMs = b.entitlement!.expiresAtMs! + 30_000;
  a.usage!.fiveHour.resetAtMs = now + 1000;
  h.update(snapshot);
  expect(await h.coordinator.recheck('preview')).toMatchObject({ mode: 'paused', nextCredentialID: 'credential-a' });
  expect(h.activations).toEqual([]);
  await h.coordinator.setMode('auto', 'enable');
  const resolve = gate(); h.setResolveGate(resolve);
  const pending = h.coordinator.requestSelection('prompt'); await h.resolveStarted.promise;
  h.dependencies.now = () => now + 1000;
  resolve.resolve();
  expect(await pending).toMatchObject({ action: 'keep', credentialID: 'credential-b',
    exclusions: expect.arrayContaining([{ credentialID: 'credential-a', code: 'reset-unconfirmed' }]) });
  expect(h.activations).toEqual([]);
});
test('late A failure while healthy B active persists A exhaustion and retries B without activation', async () => {
  const h = await harness(); await h.coordinator.setMode('auto', 'enable');
  const row = fixture.accounts[0]!;
  const result = await h.coordinator.handleRetry({ locationKey: '/one', sessionID: 's', modelID: 'm', attempt: 2,
    identityKey: row.identityKey, errorType: 'provider.quota', proposedDelayMs: 0 });
  expect(result).toEqual({ retry: true, delay: 0 });
  expect(h.activations).toEqual([]);
  expect(h.saved.at(-1).cooldowns[row.identityKey]).toMatchObject([{ failedAtMs: now }]);
});

test('an overlapping 5H denial keeps its own deadline after a renewed week, including across restart', async () => {
  const h = await harness(), snapshot = structuredClone(fixture), a = snapshot.accounts[0]!, usage = a.usage!;
  let time = now;
  h.dependencies.now = () => time;
  const weeklyEnd = now + 86_400_000, fiveEnd = now + 3_600_000;
  const deny = (minutes: number, end: number) => h.coordinator.handleRetry({
    locationKey: '/one', sessionID: `session-${minutes}`, attempt: 2, identityKey: a.identityKey, modelID: 'fixture',
    errorType: 'provider.quota', hints: { error: { type: 'usage_limit_reached', limit_window_minutes: minutes, resets_at: end / 1000 } } });
  await h.coordinator.setMode('auto', 'auto');
  await deny(10080, weeklyEnd);
  time += 1_000;
  await deny(300, fiveEnd);
  const stored = h.saved.at(-1);
  expect(stored.cooldowns[a.identityKey]).toEqual(expect.arrayContaining([
    expect.objectContaining({ failedAtMs: now, resetAtMs: weeklyEnd, scope: expect.objectContaining({ window: 'sevenDay' }) }),
    expect.objectContaining({ failedAtMs: now + 1_000, resetAtMs: fiveEnd, scope: expect.objectContaining({ window: 'fiveHour' }) }),
  ]));
  const restarted = new SelectorCoordinator({ ...h.dependencies, loadState: async () => stored });
  await restarted.initialize(); restarted.attach(h.adapter);
  snapshot.accounts = [a];
  usage.sevenDay = { state: 'available', remainingPercent: 99, resetAtMs: now + 180_000 + 604_800_000 };
  usage.fiveHour.resetAtMs = fiveEnd;
  const check = async (at: number, observed = at) => {
    time = snapshot.generatedAtMs = at; usage.observedAtMs = observed; snapshot.sequence++; h.update(snapshot);
    return (await restarted.recheck(String(at))).nextCredentialID;
  };
  expect(await check(now + 240_000)).toBeNull();
  usage.fiveHour.resetAtMs = fiveEnd + 18_000_000;
  expect(await check(fiveEnd, fiveEnd - 1)).toBeNull();
  expect(await check(fiveEnd + 1)).toBe(a.credentialID);
});

test('a later success only helps its own model after a positive refresh; a new denial wins', async () => {
  const h = await harness(), snapshot = structuredClone(fixture), row = snapshot.accounts[0]!;
  snapshot.accounts = [row]; h.update(snapshot);
  let time = now;
  h.dependencies.now = () => time;
  const { coordinator } = h;
  await coordinator.setMode('auto', 'enable');
  const retry = { locationKey: '/one', sessionID: 'session', modelID: 'm', attempt: 2, identityKey: row.identityKey,
    errorType: 'provider.quota', hints: { error: { type: 'usage_limit_reached', limit_window_minutes: 300, resets_at: now / 1000 + 3600 } } };
  await coordinator.handleRetry(retry);
  await coordinator.setMode('paused', 'pause');
  time += 10_000;
  const success = { locationKey: '/one', identityKey: row.identityKey, credentialID: row.credentialID, modelID: 'm',
    startedAtMs: now + 1000, completedAtMs: now + 2000 };
  row.usage!.observedAtMs = time; snapshot.generatedAtMs = time;
  for (const extra of [{ modelID: 'other' }, { credentialID: 'credential-b' }, { startedAtMs: now - 1 },
    { identityKey: fixture.accounts[1]!.identityKey }, { completedAtMs: time + 1 }]) {
    await coordinator.recordSuccess({ ...success, ...extra });
    expect((await coordinator.recheck(crypto.randomUUID())).nextCredentialID).toBeNull();
  }
  row.usage!.observedAtMs = now + 1999;
  await coordinator.recordSuccess(success);
  expect((await coordinator.recheck('stale')).nextCredentialID).toBeNull();
  row.usage!.observedAtMs = time;
  expect((await coordinator.recheck('confirmed')).nextCredentialID).toBe(row.credentialID);
  expect(h.activations).toEqual([]);
  const restored = new SelectorCoordinator({ ...h.dependencies, loadState: async () => h.saved.at(-1) });
  await restored.initialize(); restored.attach(h.adapter);
  expect((await restored.recheck('restart')).nextCredentialID).toBe(row.credentialID);
  await restored.handleRetry(retry);
  await restored.recordSuccess(success);
  expect((await restored.recheck('failed-again')).nextCredentialID).toBeNull();
  expect(h.activations).toEqual([]);
});

test('model budget remains protected when an overlapping quota failure recovers', async () => {
  const h = await harness(), snapshot = structuredClone(fixture), row = snapshot.accounts[0]!;
  snapshot.accounts = [row]; h.update(snapshot);
  await h.coordinator.setMode('auto', 'enable');
  const retry = { locationKey: '/one', sessionID: 'session', modelID: 'm', attempt: 2, identityKey: row.identityKey };
  await h.coordinator.handleRetry({ ...retry, errorType: 'provider.model-budget-limit', retryAfterMs: 86_400_000 });
  await h.coordinator.handleRetry({ ...retry, errorType: 'provider.quota',
    hints: { error: { type: 'usage_limit_reached', limit_window_minutes: 300, resets_at: now / 1000 + 3600 } } });
  h.dependencies.now = () => now + 10_000;
  row.usage!.observedAtMs = now + 9000;
  await h.coordinator.recordSuccess({ ...retry, credentialID: row.credentialID, startedAtMs: now + 100, completedAtMs: now + 1000 });
  expect((await h.coordinator.recheck('budget')).nextCredentialID).toBeNull();
});

const scopedRetry = { locationKey: '/one', sessionID: 'test', modelID: 'm', attempt: 2, identityKey: fixture.accounts[0]!.identityKey,
  errorType: 'provider.quota', hints: { error: { type: 'usage_limit_reached', limit_window_minutes: 300,
    resets_at: now / 1000 + 3600, resets_in_seconds: 3600 } } };

test.each(['5H', 'provider.model-budget-limit', 'provider.rate-limit', 'provider.quota', 'maintenance'])('paused legacy recovery respects a new %s denial after restart', async kind => {
  const h = await harness(), snapshot = structuredClone(fixture), row = snapshot.accounts[0]!, usage = row.usage!;
  snapshot.accounts = [row]; h.update(snapshot);
  let time = now;
  h.dependencies.now = () => time;
  const state = initialState(), key = row.identityKey;
  const old = { identityKey: key, failedAtMs: now - 86_400_000, resetAtMs: now + 86_400_000,
    reason: 'quota' as const, source: 'provider' as const, legacy: true as const };
  state.cooldowns[key] = [old];
  const start = async () => {
    const coordinator = new SelectorCoordinator({ ...h.dependencies, loadState: async () => h.saved.at(-1) ?? state });
    await coordinator.initialize(); coordinator.attach(h.adapter);
    return coordinator;
  };
  const coordinator = await start();
  await coordinator.recordSuccess({ ...scopedRetry, credentialID: row.credentialID, startedAtMs: now - 60_000, completedAtMs: now - 30_000 });
  expect((await coordinator.recheck('no-week')).nextCredentialID).toBeNull();
  usage.sevenDay = { state: 'available', resetAtMs: now + 604_800_000 - 60_000, remainingPercent: 99 };
  usage.fiveHour.resetAtMs = now + 18_000_000 - 60_000;
  expect(await coordinator.recheck('renewed')).toMatchObject({ mode: 'paused', nextCredentialID: row.credentialID });
  expect(h.saved).toEqual([]);
  const hold = kind === 'maintenance' ? await coordinator.beginMaintenance('hold', 'manual-account-change') : null;
  const retry = kind === '5H' || hold ? scopedRetry : { ...scopedRetry, hints: {}, retryAfterMs: 3_600_000, errorType: kind };
  expect(await coordinator.handleRetry(retry)).toBeNull();
  if (hold) {
    expect(coordinator.status()).toMatchObject({ mode: 'paused', holdsCount: 1, blockedReason: 'maintenance' });
    await coordinator.endMaintenance('release', hold.holdToken);
  }
  expect(h.saved.at(-1).cooldowns[key]).toEqual([old, expect.objectContaining({ failedAtMs: now, resetAtMs: now + 3_600_000 })]);
  const restarted = await start();
  expect((await restarted.recheck('denied')).nextCredentialID).toBeNull();
  time = snapshot.generatedAtMs = now + 3_600_000;
  usage.observedAtMs = snapshot.generatedAtMs - 1;
  expect((await restarted.recheck('too-early')).nextCredentialID).toBeNull();
  usage.observedAtMs++;
  expect((await restarted.recheck('confirmed')).nextCredentialID).toBe(row.credentialID);
  expect(h.activations).toEqual([]);
});

test.each(['pause', 'config', 'resume'])('a new denial survives %s cancellation without authorizing a switch or a retry', async change => {
  const h = await harness(), snapshot = structuredClone(fixture);
  h.update(snapshot); h.setActive('credential-a');
  await h.coordinator.setMode('auto', 'enable');
  snapshot.accounts[1]!.usage!.allowed = false;
  await h.coordinator.handleRetry(scopedRetry);
  h.dependencies.now = () => now + 5000;
  await h.coordinator.recordSuccess({ ...scopedRetry, credentialID: 'credential-a', startedAtMs: now + 1000, completedAtMs: now + 2000 });
  snapshot.accounts[0]!.usage!.observedAtMs = now + 4000;
  expect((await h.coordinator.recheck('before')).nextCredentialID).toBe('credential-a');
  snapshot.accounts[1]!.usage!.allowed = true;
  if (change === 'resume') await h.coordinator.setMode('paused', 'pause-first');
  const resume = change === 'resume' ? h.coordinator.setMode('auto', 'resume') : undefined;
  const pending = h.coordinator.handleRetry(scopedRetry);
  if (change === 'config') h.coordinator.invalidate('checking');
  const pause = change === 'pause' ? h.coordinator.setMode('paused', 'pause') : undefined;
  expect(await pending).toBeNull();
  await Promise.all([pause, resume]);
  expect(h.activations).toEqual([]);
  expect(h.saved.at(-1).cooldowns[scopedRetry.identityKey]).toMatchObject([{ failedAtMs: now + 5000 }]);
  await h.coordinator.setMode('paused', 'inspect');
  expect((await h.coordinator.recheck('after')).nextCredentialID).toBe('credential-b');
});

test('failure time and reset hints stay tied to arrival despite queued work', async () => {
  const h = await harness(), resolve = gate();
  await h.coordinator.setMode('auto', 'enable');
  h.setResolveGate(resolve);
  const work = h.coordinator.requestSelection('prompt'); await h.resolveStarted.promise;
  const failure = h.coordinator.handleRetry(scopedRetry);
  h.dependencies.now = () => now + 45_000;
  resolve.resolve();
  await work; await failure;
  expect(h.activations).toEqual([]);
  expect(h.saved.at(-1).cooldowns[scopedRetry.identityKey]).toMatchObject([
    { failedAtMs: now, resetAtMs: now + 3600_000, scope: { window: 'fiveHour' } }]);
});

test('a denial queued behind another retry cannot be its replacement or be retried', async () => {
  const h = await harness(), resolve = gate();
  await h.coordinator.setMode('auto', 'enable');
  h.setResolveGate(resolve);
  const first = h.coordinator.handleRetry({ ...scopedRetry, identityKey: fixture.accounts[1]!.identityKey });
  await h.resolveStarted.promise;
  const second = h.coordinator.handleRetry({ ...scopedRetry, sessionID: 'other' });
  resolve.resolve();
  expect(await first).toBeNull();
  expect(await second).toBeNull();
  expect(h.activations).toEqual([]);
  expect(Object.keys(h.saved.at(-1).cooldowns)).toHaveLength(2);
});

test('an unrelated network error during resolution does not cancel a healthy choice', async () => {
  const h = await harness(), resolve = gate();
  await h.coordinator.setMode('auto', 'enable');
  h.setResolveGate(resolve);
  const work = h.coordinator.requestSelection('prompt'); await h.resolveStarted.promise;
  const failure = h.coordinator.handleRetry({ ...scopedRetry, errorType: 'provider.network' });
  resolve.resolve();
  expect(await work).toMatchObject({ action: 'activate', credentialID: 'credential-a' });
  expect(await failure).toBeNull();
  expect(h.activations).toEqual(['credential-a']);
});

test('denial during active readback prevents an immediate retry on the newly denied account', async () => {
  const h = await harness(), activate = gate();
  await h.coordinator.setMode('auto', 'enable');
  h.setActivateGate(activate);
  const first = h.coordinator.handleRetry({ ...scopedRetry, identityKey: fixture.accounts[1]!.identityKey });
  await h.activateStarted.promise;
  const second = h.coordinator.handleRetry({ ...scopedRetry, sessionID: 'other' });
  activate.resolve();
  expect(await first).toBeNull();
  expect(await second).toBeNull();
  expect(h.activations).toEqual(['credential-a']); // The native call was already dispatched.
  expect(Object.keys(h.saved.at(-1).cooldowns)).toHaveLength(2);
});

test('a changed binding cannot transfer retry permission from the old identity', async () => {
  const h = await harness(), validating = gate(), proceed = gate();
  const snapshot = structuredClone(fixture), a = snapshot.accounts[0]!;
  await h.coordinator.setMode('auto', 'enable');
  h.adapter.pluginIDs = async () => { validating.resolve(); await proceed.promise; return []; };
  const first = h.coordinator.handleRetry({ ...scopedRetry, identityKey: fixture.accounts[1]!.identityKey });
  await validating.promise;
  a.identityKey = a.usage!.identityKey = '1'.repeat(64);
  snapshot.sequence++; h.update(snapshot);
  const activate = gate(); h.setActivateGate(activate);
  proceed.resolve(); await h.activateStarted.promise;
  const second = h.coordinator.handleRetry({ ...scopedRetry, identityKey: a.identityKey, sessionID: 'other' });
  activate.resolve();
  expect(await first).toBeNull();
  expect(await second).toBeNull();
});

test.each([0, 15_000])('an observation already present at success (%i ms skew) cannot qualify later', async skew => {
  const h = await harness(), snapshot = structuredClone(fixture), row = snapshot.accounts[0]!;
  snapshot.accounts = [row]; h.update(snapshot);
  await h.coordinator.setMode('auto', 'enable');
  await h.coordinator.handleRetry(scopedRetry);
  const completedAtMs = now + 5000;
  h.dependencies.now = () => completedAtMs;
  row.usage!.observedAtMs = completedAtMs + skew;
  await h.coordinator.recordSuccess({ ...scopedRetry, credentialID: row.credentialID, startedAtMs: now + 1000, completedAtMs });
  h.dependencies.now = () => completedAtMs + skew + 1;
  expect((await h.coordinator.recheck('unchanged')).nextCredentialID).toBeNull();
  row.usage!.observedAtMs++;
  expect((await h.coordinator.recheck('fresh')).nextCredentialID).toBe(row.credentialID);
});
test('detaching the reporting location preserves a queued denial for the other location', async () => {
  const h = await harness();
  h.coordinator.attach({ ...h.adapter, locationKey: '/two' });
  await h.coordinator.setMode('auto', 'enable');
  const pending = h.coordinator.handleRetry(scopedRetry);
  await h.detach();
  expect(await pending).toBeNull();
  expect(await h.coordinator.requestSelection('prompt', '/two')).toMatchObject({
    action: 'keep', credentialID: 'credential-b',
    exclusions: expect.arrayContaining([{ credentialID: 'credential-a', code: 'cooldown' }]),
  });
  expect(h.saved.at(-1).cooldowns[scopedRetry.identityKey]).toMatchObject([{ failedAtMs: now }]);
  expect(h.activations).toEqual([]);
});

test('an unowned coordinator or an already detached location cannot record a denial', async () => {
  const h = await harness();
  h.coordinator.attach({ ...h.adapter, locationKey: '/two' });
  await h.coordinator.setMode('auto', 'enable');
  const pending = h.coordinator.handleRetry(scopedRetry);
  h.setOwner(false);
  await h.detach();
  expect(await pending).toBeNull();
  h.setOwner(true);
  expect(await h.coordinator.handleRetry(scopedRetry)).toBeNull();
  expect(h.saved.at(-1).cooldowns).toEqual({});
  expect(h.activations).toEqual([]);
});

test('pause during resolve prevents stale activation and acknowledgement drains queued work', async () => {
  const h = await harness(); await h.coordinator.setMode('auto', 'enable');
  const resolve = gate(); h.setResolveGate(resolve);
  const selection = h.coordinator.requestSelection('prompt'); await h.resolveStarted.promise;
  let acknowledged = false;
  const pause = h.coordinator.setMode('paused', 'pause').then(() => { acknowledged = true; });
  expect(acknowledged).toBe(false); resolve.resolve();
  await selection; await pause;
  expect(h.activations).toEqual([]);
  expect(h.coordinator.status().mode).toBe('paused');
});

test('pause invalidates selection even before the queued job starts', async () => {
  const h = await harness(); await h.coordinator.setMode('auto', 'enable');
  const selection = h.coordinator.requestSelection('prompt');
  const pause = h.coordinator.setMode('paused', 'pause');
  await selection; await pause;
  expect(h.activations).toEqual([]);
});

test('paused recheck computes the candidate and active status without activating, idempotently', async () => {
  const h = await harness();
  const status = await h.coordinator.recheck('recheck');
  expect(status).toMatchObject({ mode: 'paused', activeCredentialID: 'credential-b', nextCredentialID: 'credential-a' });
  h.setActive('credential-c');
  expect(await h.coordinator.recheck('recheck')).toEqual(status);
  expect(h.activations).toEqual([]);
});

test('status exposes bounded account evidence without identities, and recheck observes selection during maintenance', async () => {
  const h = await harness();
  await h.coordinator.recheck('inspect');
  const status = h.coordinator.status();
  expect(status.accounts[0]).toMatchObject({ credentialID: 'credential-a', expiresAtMs: fixture.accounts[0]!.entitlement!.expiresAtMs,
    fiveHourRemaining: fixture.accounts[0]!.usage!.fiveHour.remainingPercent, fiveHourResetAtMs: now + 3_600_000 });
  expect(status.accounts[2]).toMatchObject({ fiveHourResetAtMs: null });
  expect(JSON.stringify(status)).not.toContain(fixture.accounts[0]!.identityKey);
  expect(JSON.stringify(status)).not.toContain(fixture.accounts[0]!.accountID);
  await h.coordinator.beginMaintenance('hold', 'manual-account-change');
  h.setActive('credential-c'); await h.coordinator.recheck('after-use');
  expect(h.coordinator.status()).toMatchObject({ activeCredentialID: 'credential-c', blockedReason: 'maintenance', nextCredentialID: null });
  expect(h.activations).toEqual([]);
});
test('pause and last detach wait for activation already dispatched', async () => {
  const h = await harness(); await h.coordinator.setMode('auto', 'enable');
  const activation = gate(); h.setActivateGate(activation);
  const selection = h.coordinator.requestSelection('prompt'); await h.activateStarted.promise;
  let paused = false, detached = false;
  const pause = h.coordinator.setMode('paused', 'pause').then(() => { paused = true; });
  const unload = h.detach().then(() => { detached = true; });
  expect(paused || detached).toBe(false);
  activation.resolve(); await selection; await pause; await unload;
  expect(h.activations).toEqual(['credential-a']);
  expect(h.coordinator.status().mode).toBe('paused');
});
test('unloading during identity resolution prevents activation', async () => {
  const h = await harness(); await h.coordinator.setMode('auto', 'enable');
  const resolve = gate(); h.setResolveGate(resolve);
  const selection = h.coordinator.requestSelection('tick'); await h.resolveStarted.promise;
  const unload = h.detach(); resolve.resolve(); await selection; await unload;
  expect(h.activations).toEqual([]);
});
test('missing activation readback and thrown activation never announce success or poison the queue', async () => {
  const h = await harness(); await h.coordinator.setMode('auto', 'enable');
  h.setFailActivate(true);
  expect((await h.coordinator.requestSelection('prompt')).action).toBe('blocked');
  h.setFailActivate(false); h.setMissing();
  expect(await h.coordinator.requestSelection('prompt')).toMatchObject({ action: 'blocked', code: 'activation-unconfirmed' });
  await expect(h.coordinator.setMode('paused', 'pause')).resolves.toMatchObject({ mode: 'paused' });
});
test('competitor or failed persistence prevents activation and retry override', async () => {
  for (const reason of ['competitor', 'save']) {
    const h = await harness(); await h.coordinator.setMode('auto', 'enable');
    if (reason === 'competitor') h.setCompetitor(); else h.setFailSave();
    expect(await h.coordinator.handleRetry({ locationKey: '/one', sessionID: 's', modelID: 'm', attempt: 2,
      identityKey: fixture.accounts[1]!.identityKey, errorType: 'provider.quota' })).toBeNull();
    expect(h.activations).toEqual([]);
  }
});
test('maintenance operations are idempotent, prevent resume, and release leaves paused', async () => {
  const h = await harness(); await h.coordinator.setMode('auto', 'enable');
  const hold = await h.coordinator.beginMaintenance('operation', 'manual-account-change');
  expect(await h.coordinator.beginMaintenance('operation', 'manual-account-change')).toEqual(hold);
  await expect(h.coordinator.setMode('auto', 'resume')).rejects.toThrow();
  await h.coordinator.endMaintenance('end', hold.holdToken);
  expect(h.coordinator.status()).toMatchObject({ mode: 'paused', holdsCount: 0 });
  expect(h.saved.at(-1)).toMatchObject({ desiredMode: 'paused', maintenanceRecovery: false });
});
test('corrupt persisted state cannot enable automatic selection', async () => {
  const h = await harness();
  const coordinator = new SelectorCoordinator({ ...h.dependencies, loadState: async () => ({ ...initialState(), diagnostic: 'persistence-unavailable' }) });
  await coordinator.initialize(); coordinator.attach(h.adapter);
  await expect(coordinator.setMode('auto', 'enable')).rejects.toThrow();
  expect((await coordinator.requestSelection('tick')).action).toBe('blocked');
});
test('native budget, unrecognized failures and ownership loss preserve native retry', async () => {
  const h = await harness(); await h.coordinator.setMode('auto', 'enable');
  const base = { locationKey: '/one', sessionID: 's', modelID: 'm', identityKey: fixture.accounts[0]!.identityKey };
  expect(await h.coordinator.handleRetry({ ...base, attempt: 11, errorType: 'provider.quota' })).toBeNull();
  expect(await h.coordinator.handleRetry({ ...base, attempt: 2, errorType: 'provider.auth' })).toBeNull();
  h.setOwner(false);
  expect(await h.coordinator.handleRetry({ ...base, attempt: 2, errorType: 'provider.quota' })).toBeNull();
  expect(h.activations).toEqual([]);
});

test('snapshot changes during resolution recompute, and repeated churn stops after two recomputations', async () => {
  const h = await harness(); await h.coordinator.setMode('auto', 'enable');
  const resolve = gate(); h.setResolveGate(resolve);
  const pending = h.coordinator.requestSelection('prompt'); await h.resolveStarted.promise;
  const next = structuredClone(fixture); next.sequence++; next.accounts[0]!.usage!.fiveHour.remainingPercent = 0;
  h.update(next); resolve.resolve();
  expect(await pending).toMatchObject({ action: 'keep', credentialID: 'credential-b' });
  expect(h.activations).toEqual([]);
  let reads = 0;
  const coordinator = new SelectorCoordinator({ ...h.dependencies, readSnapshot: async () => ({ ok: true,
    snapshot: { ...fixture, sequence: ++reads }, exclusions: [] }) });
  await coordinator.initialize(); coordinator.attach(h.adapter); await coordinator.setMode('auto', 'enable');
  expect(await coordinator.requestSelection('tick')).toMatchObject({ action: 'blocked', code: 'snapshot-changed' });
  expect(reads).toBeLessThanOrEqual(8);
});

test('failed native identity excludes that candidate and uses the next healthy identity', async () => {
  const h = await harness();
  const validate = h.adapter.validateIdentity;
  h.adapter.validateIdentity = async id => { if (id === 'credential-a') throw new Error('identity-mismatch'); return validate(id); };
  await h.coordinator.setMode('auto', 'enable');
  expect(await h.coordinator.requestSelection('prompt')).toMatchObject({ action: 'keep', credentialID: 'credential-b',
    exclusions: expect.arrayContaining([{ credentialID: 'credential-a', code: 'native-unavailable' }]) });
});

test('retry cooldown is committed before any activation and survives all identities failing', async () => {
  const h = await harness();
  const saved = gate(), started = gate();
  const coordinator = new SelectorCoordinator({ ...h.dependencies, saveState: async state => {
    if (Object.keys(state.cooldowns).length) { started.resolve(); await saved.promise; }
    await h.dependencies.saveState(state);
  } });
  await coordinator.initialize(); coordinator.attach(h.adapter); await coordinator.setMode('auto', 'enable');
  const base = { locationKey: '/one', sessionID: 's', modelID: 'm', errorType: 'provider.quota' };
  const retry = coordinator.handleRetry({ ...base, attempt: 2, identityKey: fixture.accounts[1]!.identityKey });
  await started.promise; expect(h.activations).toEqual([]); saved.resolve();
  expect(await retry).toEqual({ retry: true, delay: 0 });
  expect(await coordinator.handleRetry({ ...base, attempt: 3, identityKey: fixture.accounts[0]!.identityKey })).toBeNull();
  expect(h.activations).toEqual(['credential-a']);
});

test('an enable interrupted during its snapshot read cannot restore auto', async () => {
  const h = await harness(), started = gate(), release = gate();
  const coordinator = new SelectorCoordinator({ ...h.dependencies, readSnapshot: async now => {
    started.resolve(); await release.promise; return h.dependencies.readSnapshot(now);
  } });
  await coordinator.initialize(); coordinator.attach(h.adapter);
  const enable = coordinator.setMode('auto', 'enable');
  await started.promise;
  const pause = coordinator.setMode('paused', 'pause');
  release.resolve();
  await expect(enable).rejects.toThrow(); await pause;
  expect(h.saved.every(state => state.desiredMode === 'paused')).toBe(true);
});

test('a competitor in any live location blocks all locations', async () => {
  const h = await harness();
  h.coordinator.attach({ ...h.adapter, locationKey: '/two', pluginIDs: async () => ['openchamber-limit-failover'] });
  await expect(h.coordinator.setMode('auto', 'enable')).rejects.toThrow('competing-switcher');
  expect(h.activations).toEqual([]);
});

test('active maintenance receipts survive the bounded control cache', async () => {
  const h = await harness();
  const held = await h.coordinator.beginMaintenance('hold', 'manual-account-change');
  for (let index = 0; index < 300; index++) await h.coordinator.recheck(`recheck-${index}`);
  expect(await h.coordinator.beginMaintenance('hold', 'manual-account-change')).toEqual(held);
  expect(h.coordinator.status().holdsCount).toBe(1);
});

test('a late failure keeps any healthy replacement already active rather than optimizing expiry again', async () => {
  const h = await harness();
  const snapshot = structuredClone(fixture), row = snapshot.accounts[2]!;
  row.usage = { ...structuredClone(snapshot.accounts[1]!.usage!), identityKey: row.identityKey };
  row.entitlement = { ...snapshot.accounts[1]!.entitlement!, accountID: row.accountID, expiresAtMs: now + 10 * 86400000 };
  h.update(snapshot); h.setActive('credential-c'); await h.coordinator.setMode('auto', 'enable');
  expect(await h.coordinator.handleRetry({ locationKey: '/one', sessionID: 's', modelID: 'm', attempt: 2,
    identityKey: snapshot.accounts[0]!.identityKey, errorType: 'provider.quota' })).toEqual({ retry: true, delay: 0 });
  expect(h.activations).toEqual([]);
  expect(h.coordinator.status().activeCredentialID).toBe('credential-c');
});
