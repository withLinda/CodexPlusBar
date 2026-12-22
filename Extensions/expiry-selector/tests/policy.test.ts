import { readFile } from 'node:fs/promises';
import { expect, test } from 'vitest';
import { selectAccount, type SelectionInput } from '../src/policy/eligibility.js';
import type { SelectorExportV1 } from '../src/shared/contracts.js';
const now = 1_800_000_000_000;
const fixture = JSON.parse(await readFile(new URL('./fixtures/selector-v1.json', import.meta.url), 'utf8')) as SelectorExportV1;
function input(): SelectionInput {
  const snapshot = structuredClone(fixture);
  snapshot.accounts[0]!.usage!.fiveHour.remainingPercent = 1;
  snapshot.accounts[1]!.usage!.fiveHour.remainingPercent = 90;
  return { snapshot, connections: snapshot.accounts.map(row => ({ id: row.credentialID, label: row.label, method: 'chatgpt-browser' })),
    activeCredentialID: null, cooldowns: {}, failedIdentityKeys: new Set(), nowMs: now };
}

test('with equal resets, fewer days left wins even at 1% against a later 90% account', () => {
  expect(selectAccount(input())).toMatchObject({ action: 'activate', credentialID: 'credential-a' });
});

test('when both quota checks and resets tie, expiry breaks the tie at exactly 24 hours', () => {
  const value = input(), earlier = value.snapshot.accounts[0]!, later = value.snapshot.accounts[1]!;
  earlier.entitlement!.expiresAtMs = now + 86_400_000 - 1;
  later.entitlement!.expiresAtMs = now + 86_400_000;
  value.activeCredentialID = 'credential-b';
  expect(selectAccount(value)).toMatchObject({ action: 'activate', credentialID: 'credential-a' });
  later.entitlement!.expiresAtMs = now + 86_400_000 - 2;
  value.activeCredentialID = 'credential-a';
  expect(selectAccount(value)).toMatchObject({ action: 'keep', credentialID: 'credential-a' });
});

test.each(['partial', 'not-applicable'] as const)('full weekly quota beats %s despite lower 5H quota, later reset and later expiry', state => {
  const value = input(), earlier = value.snapshot.accounts[0]!, later = value.snapshot.accounts[1]!;
  earlier.usage!.sevenDay = state === 'partial'
    ? { state: 'available', remainingPercent: 99, resetAtMs: now + 604_800_000 }
    : { state: 'not-applicable' };
  earlier.usage!.fiveHour.remainingPercent = 100;
  later.usage!.sevenDay = { state: 'available', remainingPercent: 100, resetAtMs: now + 604_800_000 };
  later.usage!.fiveHour.remainingPercent = 1;
  later.usage!.fiveHour.resetAtMs = now + 4 * 3_600_000;
  value.activeCredentialID = 'credential-a';
  expect(selectAccount(value)).toMatchObject({ action: 'activate', credentialID: 'credential-b' });
  value.snapshot.accounts.reverse();
  expect(selectAccount(value)).toMatchObject({ action: 'activate', credentialID: 'credential-b' });
});

test('weekly usage below 100% lets the sooner 5H reset decide when both 5H quotas are partial', () => {
  const value = input(), later = value.snapshot.accounts[1]!;
  value.activeCredentialID = 'credential-b';
  later.usage!.fiveHour.resetAtMs = now + 4 * 3_600_000;
  later.usage!.sevenDay = { state: 'available', remainingPercent: 100, resetAtMs: now + 604_800_000 };
  expect(selectAccount(value)).toMatchObject({ action: 'keep', credentialID: 'credential-b' });
  later.usage!.sevenDay.remainingPercent = 99;
  later.usage!.observedAtMs = now;
  value.snapshot.sequence++;
  expect(selectAccount(value)).toMatchObject({ action: 'activate', credentialID: 'credential-a' });
});

test('fewer days left wins when weekly quotas are full and 5H preferences and resets tie', () => {
  const value = input();
  for (const row of value.snapshot.accounts.slice(0, 2)) {
    row.usage!.sevenDay = { state: 'available', remainingPercent: 100, resetAtMs: now + 604_800_000 };
  }
  value.activeCredentialID = 'credential-b';
  expect(selectAccount(value)).toMatchObject({ action: 'activate', credentialID: 'credential-a' });
});

test.each([false, true])('100% 5H beats 99% despite a later reset and expiry (full weekly: %s)', fullWeekly => {
  const value = input(), a = value.snapshot.accounts[0]!, b = value.snapshot.accounts[1]!;
  if (fullWeekly) for (const row of [a, b]) {
    row.usage!.sevenDay = { state: 'available', remainingPercent: 100, resetAtMs: now + 604_800_000 };
  }
  a.usage!.fiveHour = { remainingPercent: 99, resetAtMs: now + 10 * 60_000 };
  b.usage!.fiveHour = { remainingPercent: 100, resetAtMs: now + 4 * 3_600_000 };
  value.activeCredentialID = 'credential-a';
  expect(selectAccount(value)).toMatchObject({ action: 'activate', credentialID: 'credential-b' });
  value.snapshot.accounts.reverse();
  expect(selectAccount(value)).toMatchObject({ action: 'activate', credentialID: 'credential-b' });

  a.usage!.fiveHour.remainingPercent = 100;
  value.activeCredentialID = 'credential-b';
  expect(selectAccount(value)).toMatchObject({ action: 'activate', credentialID: 'credential-a' });
});

test.each([false, true])('sooner 5H reset beats earlier expiry between partial 5H quotas (full weekly: %s)', full => {
  const value = input(), a = value.snapshot.accounts[0]!, b = value.snapshot.accounts[1]!;
  a.entitlement!.expiresAtMs = b.entitlement!.expiresAtMs! + 86_400_000;
  a.usage!.fiveHour.resetAtMs = now + 10 * 60_000;
  b.usage!.fiveHour.resetAtMs = now + 4 * 3_600_000;
  a.usage!.sevenDay = { state: 'available', remainingPercent: full ? 100 : 73, resetAtMs: now + 604_800_000 };
  b.usage!.sevenDay = { state: 'available', remainingPercent: full ? 100 : 99, resetAtMs: now + 60_000 };
  value.activeCredentialID = 'credential-b';
  expect(selectAccount(value)).toMatchObject({ action: 'activate', credentialID: 'credential-a' });
  value.snapshot.accounts.reverse();
  value.activeCredentialID = null;
  expect(selectAccount(value)).toMatchObject({ action: 'activate', credentialID: 'credential-a' });
});

test('a 1 ms earlier reset beats earlier expiry when both 5H quotas are full', () => {
  const value = input(), a = value.snapshot.accounts[0]!, b = value.snapshot.accounts[1]!;
  a.usage!.fiveHour.remainingPercent = b.usage!.fiveHour.remainingPercent = 100;
  b.usage!.fiveHour.resetAtMs = a.usage!.fiveHour.resetAtMs - 1;
  value.activeCredentialID = 'credential-a';
  expect(selectAccount(value)).toMatchObject({ action: 'activate', credentialID: 'credential-b' });
});

test.each([
  ['5H empty', (v: SelectionInput) => { v.snapshot.accounts[0]!.usage!.fiveHour.remainingPercent = 0; }, 'five-hour-empty'],
  ['7D empty', (v: SelectionInput) => { v.snapshot.accounts[0]!.usage!.sevenDay = { state: 'available', remainingPercent: 0, resetAtMs: now + 1000 }; }, 'seven-day-empty'],
  ['expired', (v: SelectionInput) => { v.snapshot.accounts[0]!.entitlement!.expiresAtMs = now; }, 'expired'],
  ['unknown expiry', (v: SelectionInput) => { v.snapshot.accounts[0]!.entitlement!.expiresAtMs = null; }, 'expiry-unknown'],
  ['denied', (v: SelectionInput) => { v.snapshot.accounts[0]!.usage!.allowed = false; }, 'usage-denied'],
  ['reached', (v: SelectionInput) => { v.snapshot.accounts[0]!.usage!.limitReached = true; }, 'usage-denied'],
  ['reset needs observation', (v: SelectionInput) => { v.snapshot.accounts[0]!.usage!.fiveHour.resetAtMs = now; }, 'reset-unconfirmed'],
  ['weekly reset needs observation', (v: SelectionInput) => { v.snapshot.accounts[0]!.usage!.sevenDay = { state: 'available', remainingPercent: 100, resetAtMs: now }; }, 'reset-unconfirmed'],
  ['stale usage', (v: SelectionInput) => { v.snapshot.accounts[0]!.usage!.observedAtMs = now - 900_001; }, 'usage-stale'],
  ['inactive', (v: SelectionInput) => { v.snapshot.accounts[0]!.entitlement!.active = false; }, 'inactive'],
  ['deactivated', (v: SelectionInput) => { v.snapshot.accounts[0]!.entitlement!.deactivated = true; }, 'unusable'],
  ['missing credential', (v: SelectionInput) => { v.connections.shift(); }, 'binding-missing'],
  ['unsupported method', (v: SelectionInput) => { v.connections[0]!.method = 'api-key'; }, 'native-unavailable'],
  ['failed in this chain', (v: SelectionInput) => { v.failedIdentityKeys.add(v.snapshot.accounts[0]!.identityKey); }, 'cooldown'],
])('%s excludes A from priority and selects B', (_name, mutate, code) => {
  const value = input();
  value.snapshot.accounts[0]!.usage!.sevenDay = { state: 'available', remainingPercent: 100, resetAtMs: now + 604_800_000 };
  mutate(value);
  expect(selectAccount(value)).toMatchObject({ action: 'activate', credentialID: 'credential-b',
    exclusions: expect.arrayContaining([{ credentialID: 'credential-a', code }]) });
});

test.each([false, true])('a four-way tie keeps the current account, then uses stable identity order (full weekly: %s)', fullWeekly => {
  const value = input(); value.snapshot.accounts[1]!.entitlement!.expiresAtMs = value.snapshot.accounts[0]!.entitlement!.expiresAtMs;
  if (fullWeekly) for (const row of value.snapshot.accounts.slice(0, 2)) {
    row.usage!.sevenDay = { state: 'available', remainingPercent: 100, resetAtMs: now + 604_800_000 };
  }
  value.activeCredentialID = 'credential-a';
  expect(selectAccount(value)).toMatchObject({ action: 'keep', credentialID: 'credential-a' });
  value.activeCredentialID = 'credential-b';
  expect(selectAccount(value)).toMatchObject({ action: 'keep', credentialID: 'credential-b' });
  value.activeCredentialID = null;
  expect(selectAccount(value)).toMatchObject({ action: 'activate', credentialID: 'credential-b' });
  value.snapshot.accounts.reverse();
  expect(selectAccount(value)).toMatchObject({ action: 'activate', credentialID: 'credential-b' });
});

test.each([
  ['heartbeat', 90_000], ['usage', 900_000], ['entitlement', 86_400_000],
] as const)('%s maximum age is inclusive', (kind, age) => {
  const value = input(); value.snapshot.accounts = [value.snapshot.accounts[0]!];
  const set = (time: number) => {
    if (kind === 'heartbeat') value.snapshot.generatedAtMs = time;
    else value.snapshot.accounts[0]![kind]!.observedAtMs = time;
  };
  set(now - age);
  expect(selectAccount(value).action).toBe('activate');
  set(now - age - 1);
  expect(selectAccount(value).action).toBe('blocked');
  set(now + 30_000);
  expect(selectAccount(value).action).toBe('activate');
  set(now + 30_001);
  expect(selectAccount(value).action).toBe('blocked');
  set(Number.NaN);
  expect(selectAccount(value).action).toBe('blocked');
  set(Number.MAX_SAFE_INTEGER + 1);
  expect(selectAccount(value).action).toBe('blocked');
});

test('cooldown follows identity across credential recreation and needs positive post-reset evidence', () => {
  const value = input(), row = value.snapshot.accounts[0]!;
  value.cooldowns[row.identityKey] = { identityKey: row.identityKey, failedAtMs: now - 2000, resetAtMs: now - 1000, reason: 'quota', source: 'provider' };
  row.credentialID = 'recreated'; value.connections[0]!.id = 'recreated';
  expect(selectAccount(value)).toMatchObject({ credentialID: 'credential-b' });
  row.usage!.observedAtMs = now - 1000;
  expect(selectAccount(value)).toMatchObject({ credentialID: 'recreated' });
  row.usage!.fiveHour.remainingPercent = 0;
  expect(selectAccount(value)).toMatchObject({ credentialID: 'credential-b' });
});

test('no eligible candidate returns blocked without a mutation target', () => {
  const value = input(); value.snapshot.accounts.forEach(row => { row.usage = null; });
  expect(selectAccount(value)).toMatchObject({ action: 'blocked' });
  expect(selectAccount(value)).not.toHaveProperty('credentialID');
});
