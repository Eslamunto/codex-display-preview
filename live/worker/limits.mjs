export const replayWindow = 24 * 60 * 60 * 1000;

// This guard operates on UTC days; the replay window independently crosses midnight.
export function reserve(previous, key, now, dailyLimit) {
  const day = new Date(now).toISOString().slice(0, 10);
  const count = previous?.day === day ? previous.count : 0;
  if (count >= dailyLimit || now < (previous?.next ?? 0)) return null;
  const seen = (previous?.seen ?? []).filter(item => item.expires > now);
  if (seen.some(item => item.key === key)) return null;
  seen.push({ key, expires: now + replayWindow });
  return { day, count: count + 1, next: now + 5000, seen };
}
