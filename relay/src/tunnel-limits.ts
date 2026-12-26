// What the tunnel allows and how long it waits (docs/remote/tunnel.md, Limits).
import { MAX_PAYLOAD } from './frames';

export const TUNNEL = {
  maxPayload: MAX_PAYLOAD,
  socketsPerDevice: 2,
  devicesOnline: 8,
  pairSockets: 2,
  pairStreams: 4,
  pairBytes: 2 << 20,
  pairGrace: 60_000,
  ticketLifetime: 10 * 60_000,
  slotQuarantine: 60_000,
  bytesPerSecond: 8 << 20,
  burstBytes: 32 << 20,
  framesPerSecond: 2000,
  burstFrames: 4000,
  macBytesPerSecond: 16 << 20,
  macBurstBytes: 64 << 20,
  macFramesPerSecond: 4000,
  macBurstFrames: 8000,
  dayBytes: 64 * 2 ** 30,
  dayFrames: 30_000_000,
  budgetFlushBytes: 16 << 20,
  budgetFlushFrames: 20_000,
  budgetFlushEvery: 60_000,
  quietAfter: 10 * 60_000,
  // Four of its 25-second pings and then some: macOS may stretch an idle app's timers.
  silentAfter: 120_000,
  // How long a Mac dropped for its silence gets to come back before its phones are told.
  returns: 30_000,
  goodbyeWindow: 2 * 60_000,
};
