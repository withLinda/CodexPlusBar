import { expect, test } from 'vitest';
import { addCooldown, classifyLimitFailure } from '../src/policy/limit-failure.js';
const now = 1_800_000_000_000;
const identityKey = 'a'.repeat(64);
const classify = (extra = {}) => classifyLimitFailure({ identityKey, errorType: 'provider.quota', nowMs: now, ...extra });

test.each(['provider.quota', 'provider.free-limit', 'provider.budget-limit', 'provider.model-budget-limit'])('%s without hint waits one hour', errorType => {
  expect(classify({ errorType })).toEqual({ identityKey, failedAtMs: now, resetAtMs: now + 3_600_000, reason: 'quota', source: 'fallback' });
});
test.each(['provider.auth', 'provider.network', 'provider.server', 'provider.context-length', 'cancelled', 'parse'])('%s is not exhaustion', errorType => {
  expect(classify({ errorType })).toBeNull();
});
test('rate-limit threshold is exactly 60 seconds', () => {
  expect(classify({ errorType: 'provider.rate-limit', retryAfterMs: 59_999 })).toBeNull();
  expect(classify({ errorType: 'provider.rate-limit', retryAfterMs: 60_000 })).toMatchObject({ resetAtMs: now + 60_000, reason: 'long-rate-limit' });
  expect(classify({ errorType: 'provider.rate-limit', proposedDelayMs: 60_000 })).toMatchObject({ resetAtMs: now + 60_000 });
});
test.each([1_800_000_120, 1_800_000_120_000, '1800000120', '1800000120000', new Date(now + 120_000).toISOString()])('reset hint %s uses explicit provider time', reset_at => {
  expect(classify({ hints: { error: { reset_at } } })).toMatchObject({ resetAtMs: now + 120_000, source: 'provider' });
});
test.each(['garbage', '', -1, 0, now - 1000, Infinity, Number.MAX_SAFE_INTEGER + 1, now + 31 * 86_400_000 + 1])('invalid reset hint %s falls back', reset_at => {
  expect(classify({ hints: { reset_at } })).toMatchObject({ resetAtMs: now + 3_600_000, source: 'fallback' });
});
test('latest known exhausted window reset wins only without provider timing', () => {
  const usage = { observedAtMs: now - 1000, identityKey, allowed: false, limitReached: true,
    fiveHour: { remainingPercent: 0, resetAtMs: now + 2000 },
    sevenDay: { state: 'available', remainingPercent: 0, resetAtMs: now + 5000 } };
  expect(classify({ usage })).toMatchObject({ resetAtMs: now + 5000, source: 'usage' });
  expect(classify({ usage, hints: { retry_after: '120' } })).toMatchObject({ resetAtMs: now + 120_000, source: 'provider' });
  expect(classify({ usage: { ...usage, identityKey: 'b'.repeat(64) } })).toMatchObject({ source: 'fallback' });
});

const quota = { type: 'usage_limit_reached', limit_window_minutes: 300, resets_at: now / 1000 + 3600, resets_in_seconds: 3600 };
test.each([[300, 'fiveHour'], [10080, 'sevenDay']] as const)('binds an explicit %i minute usage limit to its model', (minutes, window) => {
  const result = classify({ modelID: 'model-one', hints: { error: { ...quota, limit_window_minutes: minutes } } });
  expect(result).toMatchObject({ resetAtMs: now + 3_600_000, scope: { window, modelKey: expect.stringMatching(/^[a-f0-9]{64}$/) } });
  expect(JSON.stringify(result)).not.toContain('model-one');
});

test.each([
  { errorType: 'provider.model-budget-limit' }, { errorType: 'provider.budget-limit' }, { errorType: 'provider.rate-limit' },
  { retryAfterMs: 60_000 }, { hints: { error: { ...quota, type: 'insufficient_quota' } } },
  { hints: { error: { ...quota, limit_window_minutes: 301 } } },
  { hints: { error: { ...quota, resets_in_seconds: 100 } } },
  { hints: { error: { ...quota, resets_at: now / 1000 + 20_000, resets_in_seconds: 20_000 } } },
  { hints: { reset_at: now / 1000 + 500, error: quota } },
  { hints: { error: { ...quota, retry_after: 3600 } } },
])('ambiguous or independent restriction stays protected: %j', extra => {
  const result = classify({ modelID: 'one', hints: { error: quota }, ...extra });
  expect(result).not.toBeNull();
  expect(result).not.toHaveProperty('scope');
});

test('repeated denials supersede an earlier success only for that model and period', () => {
  const first = classify({ modelID: 'one', hints: { error: quota } })!;
  const second = classify({ modelID: 'two', hints: { error: quota } })!;
  first.scope!.confirmAfterMs = second.scope!.confirmAfterMs = now + 1000;
  const again = classify({ modelID: 'one', nowMs: now + 2000, hints: { error: quota } })!;
  expect(addCooldown([first, second], again)).toEqual([second, again]);
  expect(again.scope).not.toHaveProperty('confirmAfterMs');
});

test('a burst of model limits stays bounded and keeps the full longest restriction', () => {
  const budget = classify({ errorType: 'provider.budget-limit', retryAfterMs: 86_400_000 })!;
  let records = [budget];
  for (let i = 0; i < 16; i++) {
    records = addCooldown(records, classify({ modelID: `model-${i}`, hints: { error: quota } })!);
  }
  expect(records).toEqual([budget]);
  const fallback = classify({ nowMs: now + 10_000 })!;
  expect(addCooldown(records, fallback)).toEqual([budget]);
});

test('a longer legacy deadline cannot hide a shorter budget, rate limit or unknown denial', () => {
  const legacy = { ...classify({ retryAfterMs: 86_400_000 })!, legacy: true as const };
  for (const errorType of ['provider.model-budget-limit', 'provider.budget-limit', 'provider.free-limit', 'provider.rate-limit', 'provider.quota']) {
    const fresh = classify({ errorType, retryAfterMs: 60_000 })!;
    expect(addCooldown([legacy], fresh)).toEqual([legacy, fresh]);
    expect(addCooldown([legacy, fresh], classify({ errorType, retryAfterMs: 120_000 })!)).toEqual([
      legacy, expect.objectContaining({ resetAtMs: now + 120_000 })]);
  }
  let records = [legacy] as ReturnType<typeof addCooldown>;
  for (let i = 0; i < 16; i++) records = addCooldown(records, classify({ modelID: `model-${i}`, hints: { error: quota } })!);
  expect(records).toEqual([classify({ retryAfterMs: 86_400_000 })]);
});
