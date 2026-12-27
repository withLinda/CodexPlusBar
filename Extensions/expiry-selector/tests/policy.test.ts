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
  value.cooldowns[row.identityKey] = [{ identityKey: row.identityKey, failedAtMs: now - 2000, resetAtMs: now - 1000, reason: 'quota', source: 'provider' }];
  row.credentialID = 'recreated'; value.connections[0]!.id = 'recreated';
  expect(selectAccount(value)).toMatchObject({ credentialID: 'credential-b' });
  row.usage!.observedAtMs = now - 1000;
  expect(selectAccount(value)).toMatchObject({ credentialID: 'recreated' });
  row.usage!.fiveHour.remainingPercent = 0;
  expect(selectAccount(value)).toMatchObject({ credentialID: 'credential-b' });
});

function renewed() {
  const value = input(), row = value.snapshot.accounts[0]!, usage = row.usage!;
  const weekly = { identityKey: row.identityKey, failedAtMs: now - 600_000, resetAtMs: now + 86_400_000,
    reason: 'quota' as const, source: 'provider' as const, scope: { window: 'sevenDay' as const, modelKey: 'a'.repeat(64) } };
  usage.sevenDay = { state: 'available', remainingPercent: 99, resetAtMs: now + 604_800_000 - 120_000 };
  usage.fiveHour = { remainingPercent: 96, resetAtMs: now + 18_000_000 - 120_000 };
  value.snapshot.accounts = [row];
  value.cooldowns[row.identityKey] = [weekly];
  return { value, row, usage, weekly };
}

test('fresh evidence of a new weekly period retires only that period; retry chains stay blocked', () => {
  const { value, row, weekly } = renewed();
  expect(selectAccount(value).action).toBe('activate');
  value.failedIdentityKeys.add(row.identityKey);
  expect(selectAccount(value).action).toBe('blocked');
  value.failedIdentityKeys.clear();
  const { scope, ...unknown } = weekly;
  value.cooldowns[row.identityKey] = [weekly, unknown];
  expect(selectAccount(value).action).toBe('blocked');
  value.cooldowns[row.identityKey] = [weekly, { ...unknown, reason: 'long-rate-limit' }];
  expect(selectAccount(value).action).toBe('blocked');
});

test('new 5H can recover independently, but an unchanged 7D restriction still blocks', () => {
  const { value, row, weekly, usage } = renewed();
  const five = { ...weekly, resetAtMs: now + 3600000, scope: { ...weekly.scope, window: 'fiveHour' as const } };
  usage.sevenDay = { state: 'available', remainingPercent: 75, resetAtMs: now + 86_400_000 };
  value.cooldowns[row.identityKey] = [five];
  expect(selectAccount(value).action).toBe('activate');
  value.cooldowns[row.identityKey] = [weekly, five];
  expect(selectAccount(value).action).toBe('blocked');
});

test.each(['same-period', 'missing', 'clock-skew', 'before-start', 'future', 'denied', 'empty', 'stale'])('no early release on %s evidence', kind => {
  const { value, usage } = renewed();
  if (usage.sevenDay.state !== 'available') throw new Error('expected weekly period');
  if (kind === 'same-period') usage.sevenDay.resetAtMs = now + 604_800_000 - 3_600_000;
  if (kind === 'clock-skew') usage.sevenDay.resetAtMs = now + 604_800_000 - 570_000;
  if (kind === 'missing') usage.sevenDay = { state: 'not-applicable' };
  if (kind === 'before-start') usage.observedAtMs = now - 120_001;
  if (kind === 'future') usage.observedAtMs = now + 1;
  if (kind === 'denied') usage.allowed = false;
  if (kind === 'empty') usage.fiveHour.remainingPercent = 0;
  if (kind === 'stale') usage.observedAtMs = now - 900_001;
  expect(selectAccount(value).action).toBe('blocked');
});

function legacyRenewal() {
  const { value, row, usage, weekly } = renewed();
  const { scope, ...prior } = weekly;
  const old = { ...prior, legacy: true as const, failedAtMs: now - 2 * 86_400_000 };
  value.cooldowns[row.identityKey] = [old];
  return { value, row, usage, old };
}

test('a used, renewed week and a renewed 5H restore a long v1 quota timer without deleting it', () => {
  const { value, row, usage, old } = legacyRenewal();
  const before = structuredClone(value.cooldowns);
  expect(selectAccount(value)).toMatchObject({ action: 'activate', credentialID: row.credentialID });
  usage.fiveHour.remainingPercent = 100; // Another new 5H within the same used week.
  expect(selectAccount(value).action).toBe('activate');
  value.failedIdentityKeys.add(row.identityKey);
  expect(selectAccount(value).action).toBe('blocked');
  expect(value.cooldowns).toEqual(before);
  value.failedIdentityKeys.clear();
  const { legacy, ...unclassified } = old;
  value.cooldowns[row.identityKey] = [unclassified];
  expect(selectAccount(value).action).toBe('blocked');
});

test.each(['old-5h', 'old-week', 'missing-week', 'untouched-week', 'week-skew', '5h-skew', 'future-5h',
  'future-week', 'future-reading', 'stale', 'denied', 'limit', 'empty', 'empty-week', 'wrong-identity', 'wrong-binding',
  'expired', 'conflict', 'stale-publisher', 'other-restriction'])('legacy recovery rejects %s', kind => {
  const { value, usage, row, old } = legacyRenewal();
  if (usage.sevenDay.state !== 'available') throw new Error('missing week');
  old.failedAtMs = now - 18_010_000;
  usage.observedAtMs = now;
  if (kind === 'old-5h') usage.fiveHour.resetAtMs = now - 1;
  if (kind === 'old-week') usage.sevenDay.resetAtMs = old.resetAtMs;
  if (kind === 'untouched-week') usage.sevenDay.remainingPercent = 100;
  if (kind === 'week-skew') usage.sevenDay.resetAtMs = old.failedAtMs + 604_800_000 + 30_000;
  if (kind === '5h-skew') usage.fiveHour.resetAtMs = old.failedAtMs + 18_000_000 + 30_000;
  if (kind === 'future-5h') usage.fiveHour.resetAtMs = usage.observedAtMs + 18_000_001;
  if (kind === 'future-week') usage.sevenDay.resetAtMs = usage.observedAtMs + 604_800_001;
  if (kind === 'future-reading') usage.observedAtMs = now + 1;
  if (kind === 'stale') usage.observedAtMs = now - 900_001;
  if (kind === 'denied') usage.allowed = false;
  if (kind === 'limit') usage.limitReached = true;
  if (kind === 'empty') usage.fiveHour.remainingPercent = 0;
  if (kind === 'empty-week') usage.sevenDay.remainingPercent = 0;
  if (kind === 'missing-week') usage.sevenDay = { state: 'not-applicable' };
  if (kind === 'wrong-identity') usage.identityKey = 'f'.repeat(64);
  if (kind === 'wrong-binding') row.entitlement!.accountID = 'different';
  if (kind === 'expired') row.entitlement!.expiresAtMs = now;
  if (kind === 'conflict') value.snapshot.accounts.push(structuredClone(row));
  if (kind === 'stale-publisher') value.snapshot.generatedAtMs = now - 90_001;
  if (kind === 'other-restriction') value.cooldowns[row.identityKey]!.push({ identityKey: row.identityKey,
    source: 'provider', reason: 'quota', resetAtMs: now + 60_000, failedAtMs: now - 60_000 });
  expect(selectAccount(value).action).toBe('blocked');
});

test('a legacy deadline cannot shorten a possible overlapping five-hour denial', () => {
  const { value, usage, old } = legacyRenewal();
  old.failedAtMs = now - 18_000_000;
  usage.observedAtMs = now - 1;
  expect(selectAccount(value).action).toBe('blocked');
  usage.observedAtMs = now;
  expect(selectAccount(value).action).toBe('activate');
});

test('v1 still needs a new reading at its deadline when the periods did not renew early', () => {
  const { value, usage, old } = legacyRenewal();
  usage.sevenDay = { state: 'not-applicable' };
  old.resetAtMs = now;
  usage.observedAtMs = now - 1;
  expect(selectAccount(value).action).toBe('blocked');
  usage.observedAtMs = now;
  expect(selectAccount(value).action).toBe('activate');
});

test('no eligible candidate returns blocked without a mutation target', () => {
  const value = input(); value.snapshot.accounts.forEach(row => { row.usage = null; });
  expect(selectAccount(value)).toMatchObject({ action: 'blocked' });
  expect(selectAccount(value)).not.toHaveProperty('credentialID');
});
