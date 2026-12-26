// What the Worker asks an install's object for, and what it answers: the two sides of its RPC.
import type { Delivery, Environment, Outcome } from './apns';
import type { Send } from './send';

export interface Reply {
  status: number;
  code?: string;
  message?: string;
  retryAfter?: number;
  body?: unknown;
}

export interface Signed {
  message: Uint8Array;
  sig: Uint8Array;
  nonce: string;
  ts: number;
}

export interface ApnsRoute {
  bundle: string;
  environment: Environment;
}

export interface DeviceInput extends ApnsRoute {
  apnsToken: string;
  secretHash: Uint8Array;
  pushToStartToken?: string;
  appVersion: string;
  // The phone asked to hear when its Mac goes quiet; undefined from a Mac that doesn't say, which leaves it as it was.
  quiet?: boolean;
}

export type MacOp =
  | { op: 'register'; publicKey: Uint8Array; fullFor: number }
  | { op: 'rotate'; newPublicKey: Uint8Array }
  | { op: 'delete' }
  | { op: 'self'; paused: boolean }
  | { op: 'putDevice'; deviceId: string; device: DeviceInput }
  | { op: 'deleteDevice'; deviceId: string }
  | { op: 'send'; send: Send };

export type PhoneOp =
  | { op: 'tokens'; apnsToken?: string; pushToStartToken?: string; quiet?: boolean; route: Partial<ApnsRoute> }
  | { op: 'verify'; challenge: Uint8Array }
  | { op: 'putActivity'; activityId: string; updateToken: string; route: Partial<ApnsRoute> }
  | { op: 'deleteActivity'; activityId: string }
  | { op: 'unpair' };

export type TokenKind = 'device' | 'start' | 'activity' | 'challenge';

export type Target = {
  deviceId: string;
  // A Live Activity token can't be challenged, so it's tied to the proven APNs token that first uses it (src/ledger.ts).
  owner?: string;
  delivery: Delivery;
} & ({ kind: Exclude<TokenKind, 'activity'> } | { kind: 'activity'; activityId: string; ending: boolean });

// The awaited parts of an op, made before the state is read so the read, change and save never yield.
export type ReadyMacOp = Exclude<MacOp, { op: 'putDevice' }> | (Extract<MacOp, { op: 'putDevice' }> & { fresh: Fresh });
export type ReadyPhoneOp =
  | Exclude<PhoneOp, { op: 'tokens' | 'verify' }>
  | (Extract<PhoneOp, { op: 'tokens' }> & { fresh: Fresh })
  | (Extract<PhoneOp, { op: 'verify' }> & { proof: Uint8Array });

export type DeviceResult =
  | { device: string; result: 'ok'; apnsId?: string }
  | { device: string; result: 'gone'; reason?: string }
  | { device: string; result: 'unverified' }
  | { device: string; result: 'retry'; after: number }
  | { device: string; result: 'rejected'; reason: string };

export interface Plan {
  targets: Array<Target>;
  results: Array<DeviceResult>;
}

export interface Answer {
  reply: Reply;
  challenge?: Target;
}

export interface Report {
  target: Target;
  outcome: Outcome;
}

// A fresh challenge and its hash, made before the object reads its state: see `Install.mac`.
export interface Fresh {
  challenge: Uint8Array;
  hash: Uint8Array;
}
