import { afterAll, beforeAll, expect, test } from 'vitest';
import { readFile, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { fixtureModelID, startHarness } from './harness.js';
import { fakeProvider } from './fake-provider.js';
import { accounts } from './fixtures.js';
import { SelectorClient } from '../../src/service/client.js';
import type { SelectorExportV1 } from '../../src/shared/contracts.js';

let runtime: Awaited<ReturnType<typeof startHarness>>, provider: Awaited<ReturnType<typeof fakeProvider>>;
beforeAll(async () => { provider = await fakeProvider(); runtime = await startHarness(provider.origin, undefined, false, true); });
afterAll(async () => { await runtime?.close(); await provider?.close(); });
async function active() { return (await runtime.api('/api/credential')).data.find((row: any) => row.integrationID === 'openai' && row.active)?.id; }
async function session() {
  const { data: session } = await runtime.api('/api/session', { title: 'Production fixture', model: { providerID: 'openai', id: fixtureModelID }, location: { directory: runtime.locations[0] } });
  return session.id as string;
}
test('paused preview and native Auto prefer full quota over earlier expiry as usage changes', async () => {
  const client = new SelectorClient({ directory: join(runtime.root, 'home/.codexplusbar-selector'), port: runtime.coordinatorPort });
  const recheck = () => client.call('recheck', { operationID: crypto.randomUUID() });
  const original = JSON.parse(await readFile(runtime.snapshotPath, 'utf8')) as SelectorExportV1;
  const snapshot = structuredClone(original), a = snapshot.accounts[0]!, b = snapshot.accounts[1]!;
  const now = Date.now();
  const publish = async () => {
    snapshot.sequence++;
    snapshot.generatedAtMs = Date.now();
    await writeFile(runtime.snapshotPath, JSON.stringify(snapshot), { mode: 0o600 });
  };
  try {
    a.entitlement!.expiresAtMs = now + 18.5 * 86_400_000;
    b.entitlement!.expiresAtMs = now + 2.5 * 86_400_000;
    a.usage!.fiveHour.resetAtMs = now + 4 * 3_600_000;
    b.usage!.fiveHour.resetAtMs = now + 10 * 60_000;
    a.usage!.fiveHour.remainingPercent = 100;
    await runtime.api(`/api/credential/${accounts.B.id}/activate`, {});
    await publish();
    expect(await recheck()).toMatchObject({ mode: 'paused', prioritizesQuotaBeforeExpiry: true,
      activeCredentialID: accounts.B.id, nextCredentialID: accounts.A.id });
    expect(await active()).toBe(accounts.B.id);
    await runtime.rpc('mode', { mode: 'auto' });
    expect((await recheck()).accounts[1]?.fiveHourResetAtMs).toBe(now + 10 * 60_000);
    expect(await active()).toBe(accounts.A.id);
    a.usage!.fiveHour.remainingPercent = 99;
    a.usage!.observedAtMs = Date.now();
    await publish();
    await recheck();
    expect(await active()).toBe(accounts.B.id);
    a.usage!.sevenDay = { state: 'available', remainingPercent: 100, resetAtMs: now + 604_800_000 };
    a.usage!.observedAtMs = Date.now();
    await publish();
    await recheck();
    expect(await active()).toBe(accounts.A.id);
    expect(provider.requests).toHaveLength(0);
    expect(provider.websockets).toHaveLength(0);
  } finally {
    await runtime.rpc('mode', { mode: 'paused' });
    snapshot.accounts = original.accounts;
    // The reader ignores older observations, including restored test data.
    snapshot.accounts[0]!.usage!.observedAtMs = Date.now();
    await publish();
  }
});

test('production prompt selects earliest eligible native identity before first transport', async () => {
  await runtime.api(`/api/credential/${accounts.B.id}/activate`, {});
  expect((await runtime.rpc('status')).mode).toBe('paused');
  await runtime.rpc('mode', { mode: 'auto' });
  const id = await session();
  await runtime.api(`/api/session/${id}/prompt`, { text: 'Fixture.' });
  await runtime.api(`/api/experimental/session/${id}/wait`, {});
  expect(provider.requests.map(row => [row.accountID, row.header]), runtime.diagnostic()).toEqual([[accounts.A.accountID, accounts.A.accountID]]);
  expect(await active()).toBe(accounts.A.id);
});

test('production late quota attribution persists only A and retries already active B', async () => {
  const arrived = Promise.withResolvers<void>(), release = Promise.withResolvers<void>();
  provider.behaviors.push(async () => { arrived.resolve(); await release.promise; return 'quota'; });
  const before = provider.requests.length;
  const initialSwitches = (await runtime.rpc('status')).recentHistory.filter((row: any) => row.code === 'activated').length;
  const id = await session(); await runtime.api(`/api/session/${id}/prompt`, { text: 'Fixture quota.' });
  await arrived.promise;
  let switches = initialSwitches;
  const snapshot = JSON.parse(await readFile(runtime.snapshotPath, 'utf8'));
  try {
    // Complete a real automatic replacement before delivering the late failure.
    // Manual B activation while Auto still prefers healthy A races config.updated
    // and legitimately switches back to A before the quota response arrives.
    snapshot.sequence++; snapshot.generatedAtMs = Date.now();
    snapshot.accounts[0].usage.observedAtMs = Date.now();
    snapshot.accounts[0].usage.fiveHour.remainingPercent = 0;
    await writeFile(runtime.snapshotPath, JSON.stringify(snapshot), { mode: 0o600 });
    await expect.poll(async () => {
      const status = await runtime.rpc('status');
      return { active: status.activeCredentialID, checking: status.checking };
    }, { timeout: 10_000 }).toEqual({ active: accounts.B.id, checking: false });
    switches = (await runtime.rpc('status')).recentHistory.filter((row: any) => row.code === 'activated').length;
    expect(switches).toBe(initialSwitches + 1);
  } finally { release.resolve(); await runtime.api(`/api/experimental/session/${id}/wait`, {}); }
  expect(provider.requests.slice(before).map(row => row.accountID)).toEqual([accounts.A.accountID, accounts.B.accountID]);
  const status = await runtime.rpc('status');
  expect(status.recentHistory.filter((row: any) => row.code === 'activated')).toHaveLength(switches);
  const state = JSON.parse(await readFile(join(runtime.root, 'home/.codexplusbar-selector/state.json'), 'utf8'));
  expect(Object.keys(state.cooldowns)).toEqual([snapshot.accounts[0].identityKey]);
});

test('production reload detects competitor in either location and unload releases private descriptor', async () => {
  await runtime.configure(true, true);
  await expect(runtime.rpc('mode', { mode: 'auto' })).rejects.toThrow();
  expect(await active()).toBe(accounts.B.id);
  await runtime.rpc('mode', { mode: 'paused' });
  await runtime.configure(false);
  await expect(readFile(join(runtime.root, 'home/.codexplusbar-selector/runtime.json'))).rejects.toThrow();
  await runtime.configure(true);
  expect((await runtime.rpc('status')).mode).toBe('paused');
});

test('production ownership refuses a second OS process on the occupied port', async () => {
  const before = await readFile(join(runtime.root, 'home/.codexplusbar-selector/runtime.json'), 'utf8');
  const other = await startHarness(provider.origin, runtime.coordinatorPort, false, true);
  try {
    await expect(other.rpc('mode', { mode: 'auto' })).rejects.toThrow();
    expect((await other.rpc('status')).blockedReason).toBe('ownership-unavailable');
    await expect(readFile(join(other.root, 'home/.codexplusbar-selector/runtime.json'))).rejects.toThrow();
    expect(await readFile(join(runtime.root, 'home/.codexplusbar-selector/runtime.json'), 'utf8')).toBe(before);
  } finally { await other.close(); }
});
