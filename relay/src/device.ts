// A phone as the install's object stores it.
import type { Environment } from './apns';
import { sha256 } from './bytes';
import type { Fresh } from './ops';

export interface DeviceRow {
  id: string;
  apns_token: string | null;
  bundle: string;
  environment: Environment;
  gone_reason: string | null;
  secret_hash: ArrayBuffer;
  push_to_start: string | null;
  token_updated: number;
  verified: number;
  challenge_hash: ArrayBuffer | null;
  challenge_route: string | null;
  challenge_sent: number | null;
  [key: string]: SqlStorageValue;
}

// The token, app and host a challenge went to. A proof only counts for the route it was sent on, which `settle` moves with a flip.
export const routeOf = (device: { apns_token: string | null; bundle: string; environment: string }, environment = device.environment) =>
  `${device.apns_token} ${device.bundle} ${environment}`;

export async function freshChallenge(): Promise<Fresh> {
  const challenge = crypto.getRandomValues(new Uint8Array(16));
  return { challenge, hash: await sha256(challenge) };
}
