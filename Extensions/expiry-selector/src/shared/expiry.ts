// Match the panel countdown, even when subscriptions expire seconds apart.
export function wholeDaysLeft(expiresAtMs: number, nowMs: number): number {
  return Math.floor((expiresAtMs - nowMs) / 86_400_000);
}
