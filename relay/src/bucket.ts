// A token bucket: `burst` at most, refilled at `rate` a second.
export interface Bucket { tokens: number; at: number }

export function take(bucket: Bucket, cost: number, rate: number, burst: number, now: number): boolean {
  bucket.tokens = Math.min(burst, bucket.tokens + (now - bucket.at) / 1000 * rate);
  bucket.at = now;
  if (bucket.tokens < cost) return false;
  bucket.tokens -= cost;
  return true;
}
