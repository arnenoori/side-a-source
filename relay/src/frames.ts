// The tunnel's frame: `type u8 | stream u32 big-endian | payload` (docs/remote/tunnel.md, Frames).
export const FRAME = { open: 1, data: 2, fin: 3, reset: 4, credit: 5 } as const;
export const HEADER = 5;
export const MAX_PAYLOAD = 32 << 10;

export function frame(type: number, stream: number, payload: Uint8Array = new Uint8Array()): Uint8Array {
  const bytes = new Uint8Array(HEADER + payload.length);
  bytes[0] = type;
  new DataView(bytes.buffer).setUint32(1, stream >>> 0);
  bytes.set(payload, HEADER);
  return bytes;
}

export function parseFrame(data: ArrayBuffer | Uint8Array): { type: number; stream: number; payload: Uint8Array } | null {
  const bytes = data instanceof Uint8Array ? data : new Uint8Array(data);
  if (bytes.length < HEADER || bytes.length > HEADER + MAX_PAYLOAD) return null;
  const [type = 0, b1 = 0, b2 = 0, b3 = 0, b4 = 0] = bytes;
  if (type < FRAME.open || type > FRAME.credit) return null;
  return { type, stream: (b1 << 24 | b2 << 16 | b3 << 8 | b4) >>> 0, payload: bytes.subarray(HEADER) };
}
