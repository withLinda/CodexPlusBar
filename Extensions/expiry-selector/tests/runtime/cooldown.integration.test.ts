import { readFile, rename, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { expect, test } from 'vitest';
import { SelectorClient } from '../../src/service/client.js';
import type { SelectorExportV1 } from '../../src/shared/contracts.js';
import { fakeProvider } from './fake-provider.js';
import { accounts } from './fixtures.js';
import { fixtureModelID, startHarness } from './harness.js';

test('installed package restores only the renewed v1 account in preview and Auto across a restart', async () => {
  const provider = await fakeProvider();
  const rt = await startHarness(provider.origin, undefined, true, false, true).catch(async error => { await provider.close(); throw error; });
  try {
    const directory = join(rt.root, 'home/.codexplusbar-selector'), stateFile = join(directory, 'state.json');
    const client = new SelectorClient({ directory, port: rt.coordinatorPort });
    const recheck = () => client.call('recheck', { operationID: crypto.randomUUID() });
    const snapshot = JSON.parse(await readFile(rt.snapshotPath, 'utf8')) as SelectorExportV1;
    const a = snapshot.accounts[0]!, b = snapshot.accounts[1]!, now = Date.now();
    const old = (identityKey: string, failedAtMs: number) => ({ identityKey, failedAtMs,
      resetAtMs: Math.floor(now / 1000) * 1000 + 86_400_000, reason: 'quota', source: 'provider' });
    const legacy = JSON.stringify({ schemaVersion: 1, policyVersion: 1, desiredMode: 'paused', maintenanceRecovery: false, recentHistory: [],
      cooldowns: { [a.identityKey]: old(a.identityKey, now - 60_000), [b.identityKey]: old(b.identityKey, now - 86_400_000) } });
    for (const row of [a, b]) {
      row.usage!.observedAtMs = now;
      row.usage!.sevenDay = { state: 'available', remainingPercent: 98, resetAtMs: now + 604_800_000 - 600_000 };
      row.usage!.fiveHour.resetAtMs = now + 18_000_000 - 600_000;
    }
    snapshot.sequence++; snapshot.generatedAtMs = now;
    await writeFile(rt.snapshotPath, JSON.stringify(snapshot), { mode: 0o600 });
    await writeFile(stateFile, legacy, { mode: 0o600 });
    await rt.restart();
    expect(await recheck()).toMatchObject({ mode: 'paused', activeCredentialID: a.credentialID, nextCredentialID: b.credentialID,
      exclusions: [{ credentialID: a.credentialID, code: 'cooldown' }] });
    expect(await readFile(stateFile, 'utf8')).toBe(legacy);
    await client.call('mode', { operationID: crypto.randomUUID(), mode: 'auto' });
    expect((await recheck()).activeCredentialID).toBe(b.credentialID);
    await client.call('mode', { operationID: crypto.randomUUID(), mode: 'paused' });
    const saved = JSON.parse(await readFile(stateFile, 'utf8'));
    expect(saved.cooldowns[b.identityKey]).toEqual([{ ...JSON.parse(legacy).cooldowns[b.identityKey], legacy: true }]);
    await rt.restart();
    expect(await recheck()).toMatchObject({ mode: 'paused', activeCredentialID: b.credentialID, nextCredentialID: b.credentialID });
    expect(provider.requests).toHaveLength(0);
  } finally {
    try { await rt.close(); } finally { await provider.close(); }
  }
});

test('a delayed 5H error cannot inherit a weekly deadline or replace its failure time across restart', async () => {
  const provider = await fakeProvider();
  const rt = await startHarness(provider.origin, undefined, false, true).catch(async error => { await provider.close(); throw error; });
  const arrived = Promise.withResolvers<void>(), release = Promise.withResolvers<void>();
  try {
    const session = async () => (await rt.api('/api/session', { title: 'Concurrent quota fixture',
      model: { providerID: 'openai', id: fixtureModelID }, location: { directory: rt.locations[0] } })).data.id;
    const wait = (id: string) => rt.api(`/api/experimental/session/${id}/wait`, {});
    const stateFile = join(rt.root, 'home/.codexplusbar-selector/state.json');
    const snapshot = JSON.parse(await readFile(rt.snapshotPath, 'utf8')) as SelectorExportV1;
    const read = async () => JSON.parse(await readFile(stateFile, 'utf8')).cooldowns[snapshot.accounts[0]!.identityKey];
    const now = Math.floor(Date.now() / 1000), weekly = now + 86_000, five = now + 13_700;
    provider.behaviors.push(async () => { arrived.resolve(); await release.promise; return { minutes: 300, resetSeconds: five }; },
      async () => ({ minutes: 10080, resetSeconds: weekly }));
    await rt.rpc('mode', { mode: 'auto' });
    const slow = await session(), fast = await session();
    await rt.api(`/api/session/${slow}/prompt`, { text: 'Fixture.' });
    await Promise.race([arrived.promise, wait(slow).then(() => { throw new Error('Missing first request'); })]);
    await rt.api(`/api/session/${fast}/prompt`, { text: 'Fixture.' });
    await wait(fast);
    const first = await read();
    expect(first).toMatchObject([{ resetAtMs: weekly * 1000, scope: { window: 'sevenDay' } }]);
    release.resolve();
    await wait(slow);
    expect(provider.requests.map(row => row.accountID)).toEqual(
      [accounts.A.accountID, accounts.A.accountID, accounts.B.accountID, accounts.B.accountID]);
    const both = await read();
    expect(both).toMatchObject([first[0], { resetAtMs: five * 1000, scope: { window: 'fiveHour' } }]);
    expect(both[1].failedAtMs).toBeGreaterThan(both[0].failedAtMs);
    await rt.restart();
    expect(await read()).toEqual(both);
    const client = new SelectorClient({ directory: join(rt.root, 'home/.codexplusbar-selector'), port: rt.coordinatorPort });
    expect((await client.call('recheck', { operationID: crypto.randomUUID() })).exclusions)
      .toContainEqual({ credentialID: accounts.A.id, code: 'cooldown' });
  } finally {
    release.resolve();
    try { await rt.close(); } finally { await provider.close(); }
  }
});

test('native quota retry on B cannot clear A; a new A response and fresh quota restore the paused preview', async () => {
  const provider = await fakeProvider();
  const rt = await startHarness(provider.origin, undefined, false, true).catch(async error => { await provider.close(); throw error; });
  try {
    const directory = join(rt.root, 'home/.codexplusbar-selector');
    const client = new SelectorClient({ directory, port: rt.coordinatorPort });
    const snapshot = JSON.parse(await readFile(rt.snapshotPath, 'utf8')) as SelectorExportV1;
    const a = snapshot.accounts[0]!, b = snapshot.accounts[1]!;
    const publish = async () => {
      snapshot.sequence++;
      snapshot.generatedAtMs = a.usage!.observedAtMs = Date.now();
      await writeFile(rt.snapshotPath + '.tmp', JSON.stringify(snapshot), { mode: 0o600 });
      await rename(rt.snapshotPath + '.tmp', rt.snapshotPath);
    };
    const recheck = () => client.call('recheck', { operationID: crypto.randomUUID() });
    const request = async () => {
      const { data } = await rt.api('/api/session', { title: 'Quota fixture', model: { providerID: 'openai', id: fixtureModelID },
        location: { directory: rt.locations[0] } });
      await rt.api(`/api/session/${data.id}/prompt`, { text: 'Fixture.' });
      await rt.api(`/api/experimental/session/${data.id}/wait`, {});
    };
    const resetSeconds = Math.floor(Date.now() / 1000) + 86_000;
    a.usage!.sevenDay = { state: 'available', remainingPercent: 5, resetAtMs: resetSeconds * 1000 };
    await publish();
    provider.behaviors.push(async () => ({ minutes: 10080, resetSeconds }));
    await rt.rpc('mode', { mode: 'auto' });
    await request();
    expect(provider.requests.map(row => row.accountID)).toEqual([accounts.A.accountID, accounts.B.accountID]);
    await rt.rpc('mode', { mode: 'paused' });
    b.usage!.allowed = false;
    await publish();
    expect((await recheck()).blockedReason).toBe('no-eligible-account');
    const state = JSON.parse(await readFile(join(directory, 'state.json'), 'utf8'));
    expect(state.cooldowns[a.identityKey]).toMatchObject([{ resetAtMs: resetSeconds * 1000, scope: { window: 'sevenDay' } }]);
    await rt.api(`/api/credential/${accounts.A.id}/activate`, {});
    await request();
    expect(provider.requests.map(row => row.accountID)).toEqual([accounts.A.accountID, accounts.B.accountID, accounts.A.accountID]);
    await expect.poll(async () => {
      const saved = JSON.parse(await readFile(join(directory, 'state.json'), 'utf8'));
      return saved.cooldowns[a.identityKey][0].scope.confirmAfterMs;
    }).toBeGreaterThan(a.usage!.observedAtMs);
    expect((await recheck()).nextCredentialID).toBeNull();
    await publish();
    await expect.poll(async () => (await recheck()).nextCredentialID).toBe(accounts.A.id);
    await rt.restart();
    expect(await recheck()).toMatchObject({ mode: 'paused', nextCredentialID: accounts.A.id });
    expect(provider.requests).toHaveLength(3);
  } finally {
    try { await rt.close(); } finally { await provider.close(); }
  }
});
