// Who counts as one sender when the relay limits by address.
import { b64url, utf8 } from './bytes';

// An IPv6 customer usually holds a whole /64, so that's what counts as one address.
export function network(ip: string): string {
  if (!ip.includes(':')) return ip;
  const [head, tail = ''] = ip.toLowerCase().split('::');
  const left = head ? head.split(':') : [];
  const right = tail ? tail.split(':') : [];
  const groups = [...left, ...Array(Math.max(0, 8 - left.length - right.length)).fill('0'), ...right];
  return groups.slice(0, 4).map(group => group.replace(/^0+(?=.)/, '')).join(':');
}

// A /48 is what one IPv6 site gets, and holds 65,536 of those networks. Null for IPv4.
export function site(ip: string): string | null {
  return ip.includes(':') ? `${network(ip).split(':').slice(0, 3).join(':')}/48` : null;
}

// The IP is only ever held as HMAC(today's key, network) for the rest of the day, never logged.
export const clientKey = (env: Env, ip: string, day: number) => dayKey(env, network(ip), day);

export async function dayKey(env: Env, name: string, day: number): Promise<string> {
  const hmac = async (secret: Uint8Array, text: string) => {
    const key = await crypto.subtle.importKey('raw', secret, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
    return new Uint8Array(await crypto.subtle.sign('HMAC', key, utf8(text)));
  };
  const todaysKey = await hmac(utf8(env.RATE_KEY), `register day ${day}`);
  return b64url(await hmac(todaysKey, name));
}
