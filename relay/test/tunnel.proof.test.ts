import { env, runInDurableObject } from 'cloudflare:test';
import { afterEach, describe, expect, it, vi } from 'vitest';
import worker from '../src/index';
import { b64url, sha256, utf8 } from '../src/bytes';
import { CLOSE, FRAME, TUNNEL, Tunnel, frame, parseFrame, take } from '../src/tunnel';
import { BASE, type Mac, type Phone, nth, call, context, incoming, newMac, newPhone, randomId, register, signed } from './helpers';

afterEach(() => vi.restoreAllMocks());
class End {
  messages: Array<string | ArrayBuffer> = [];
  private waiters: Array<() => void> = [];
  private changed() { for (const resume of this.waiters.splice(0)) resume(); }
  closed?: { code: number; reason: string };
  constructor(readonly ws: WebSocket) {
    ws.accept();
    let reading = Promise.resolve();
    ws.addEventListener('message', event => {
      const data = event.data as string | ArrayBuffer | Blob;
      const previous = reading;
      reading = (async () => { await previous; this.messages.push(data instanceof Blob ? await data.arrayBuffer() : data); this.changed(); })();
    });
    ws.addEventListener('close', event => { this.closed = { code: event.code, reason: event.reason }; this.changed(); });
  }

  send(data: string | Uint8Array) { this.ws.send(data); }

  async until<T>(find: () => T | undefined, _what: string): Promise<T> {
    for (;;) {
      const found = find();
      if (found !== undefined) return found;
      await new Promise<void>(resolve => this.waiters.push(resolve));
    }
  }

  control(type: string) {
    return this.until(() => this.messages.filter(m => typeof m === 'string').map(m => JSON.parse(m)).find(m => m.type === type), type);
  }

  frame(type?: number) {
    return this.until(() => {
      const index = this.messages.findIndex(m => typeof m !== 'string' && (type === undefined || parseFrame(m)!.type === type));
      if (index < 0) return undefined;
      return parseFrame(this.messages.splice(index, 1)[0] as ArrayBuffer)!;
    }, `frame ${type}`);
  }

  closing() { return this.until(() => this.closed, 'close'); }
  async processed() {
    const probe = 0xffff0001;
    this.send(frame(FRAME.data, probe));
    await this.until(() => {
      const index = this.messages.findIndex(m => typeof m !== 'string' && parseFrame(m)!.type === FRAME.reset && parseFrame(m)!.stream === probe);
      return index < 0 ? undefined : this.messages.splice(index, 1);
    }, 'the barrier\'s reset');
  }
}
const upgrade = { upgrade: 'websocket' };
async function connectMac(mac: Mac, options: { nonce?: string } = {}) {
  const response = await call(await signed(mac, 'GET', '/v1/tunnel/mac', undefined, { headers: upgrade, nonce: options.nonce }));
  return { response, end: response.webSocket ? new End(response.webSocket) : undefined };
}

async function connectPhone(authorization: string) {
  const response = await call(new Request(BASE + '/v1/tunnel/phone', { headers: { ...upgrade, authorization } }));
  return { response, end: response.webSocket ? new End(response.webSocket) : undefined };
}
const deviceList = async (...phones: Array<Phone>) =>
  JSON.stringify({ type: 'devices', devices: await Promise.all(phones.map(async phone => ({ id: phone.deviceId, secretHash: b64url(await sha256(phone.secret)) }))) });

async function tunnel(phones = 1) {
  const mac = await newMac();
  await register(mac);
  const { end: macEnd } = await connectMac(mac);
  const list = Array.from({ length: phones }, () => newPhone(mac));
  macEnd!.send(await deviceList(...list));
  await macEnd!.processed();
  return { mac, macEnd: macEnd!, phones: list };
}

describe('the Mac socket', () => {
  it('needs a registered install and a fresh signature', async () => {
    const mac = await newMac();
    expect((await connectMac(mac)).response.status).toBe(401);
    await register(mac);
    const nonce = randomId();
    expect((await connectMac(mac, { nonce })).response.status).toBe(101);
    const replay = await connectMac(mac, { nonce });
    expect(replay.response.status).toBe(401);
    expect((await replay.response.json() as any).error.code).toBe('replay');
    const skewed = await call(await signed(mac, 'GET', '/v1/tunnel/mac', undefined, { headers: upgrade, ts: Math.floor(Date.now() / 1000) - 600 }));
    expect((await skewed.json() as any).error.code).toBe('clock_skew');
    expect(skewed.headers.get('date')).toBeTruthy();
    const stranger = await newMac();
    const forged = await signed(mac, 'GET', '/v1/tunnel/mac', undefined, { headers: upgrade, key: stranger.privateKey });
    expect((await call(forged)).status).toBe(401);
  });

});

describe('phones', () => {
  it('connect only when the Mac listed them', async () => {
    const { mac, macEnd, phones } = await tunnel();
    const stranger = newPhone(mac);
    expect((await connectPhone(stranger.bearer)).response.status).toBe(401);
    const wrongSecret = nth(phones, 0).bearer.slice(0, -4) + 'AAAA';
    expect((await connectPhone(wrongSecret)).response.status).toBe(401);
    const phone = (await connectPhone(nth(phones, 0).bearer)).end!;
    expect(await phone.control('mac')).toEqual({ type: 'mac', online: true });
    macEnd.send(await deviceList(nth(phones, 0), stranger));
    await macEnd.processed();
    expect((await connectPhone(stranger.bearer)).response.status).toBe(101);
  });

  it('routes seeded streams sharing a low id only to their owning socket', async () => {
    const { macEnd, phones } = await tunnel(2);
    const ends = await Promise.all(phones.map(async phone => (await connectPhone(phone.bearer)).end!));
    await Promise.all(ends.map(end => end.control('mac')));
    let seed = 13;
    for (let step = 0; step < 32; step++) {
      seed = (Math.imul(seed, 1_664_525) + 1_013_904_223) >>> 0;
      const id = (seed % 65_535) + 1;
      const slots = new Set<number>();
      for (const index of [seed & 1, 1 - (seed & 1)]) {
        const end = nth(ends, index);
        end.send(frame(FRAME.open, id));
        const { stream } = await macEnd.frame(FRAME.open);
        slots.add(stream >>> 16);
        macEnd.send(frame(FRAME.data, stream, utf8(String(index))));
        expect(await end.frame(FRAME.data)).toMatchObject({ stream: id, payload: utf8(String(index)) });
      }
      expect(slots.size).toBe(2);
      expect(ends.flatMap(end => end.messages.filter(message => typeof message !== 'string'))).toEqual([]);
    }
  });
  it("don't get a slot that closed within the quarantine, so late frames for it reach nobody", async () => {
    const { macEnd, phones } = await tunnel();
    const first = (await connectPhone(nth(phones, 0).bearer)).end!;
    await first.control('mac');
    first.send(frame(FRAME.open, 1));
    const { stream } = await macEnd.frame(FRAME.open);
    first.ws.close(1000, '');
    await macEnd.control('gone');
    const second = (await connectPhone(nth(phones, 0).bearer)).end!;
    await second.control('mac');
    second.send(frame(FRAME.open, 1));
    const reopened = await macEnd.frame(FRAME.open);
    expect(reopened.stream >>> 16).not.toBe(stream >>> 16);
    macEnd.send(frame(FRAME.data, stream, utf8('late')));
    expect((await macEnd.frame(FRAME.reset)).stream).toBe(stream);
    expect(second.messages.filter(m => typeof m !== 'string')).toEqual([]);
  });

  it('are closed 4401 when revoked', async () => {
    const { macEnd, phones } = await tunnel(2);
    const kept = (await connectPhone(nth(phones, 0).bearer)).end!;
    const revoked = (await connectPhone(nth(phones, 1).bearer)).end!;
    await kept.control('mac'); await revoked.control('mac');
    macEnd.send(await deviceList(nth(phones, 0)));
    expect((await revoked.closing()).code).toBe(CLOSE.revoked);
    expect(kept.closed).toBeUndefined();
    expect((await connectPhone(nth(phones, 1).bearer)).response.status).toBe(401);
  });
  it('are closed 4409 when their device pairs again under the same id', async () => {
    const { mac, macEnd, phones } = await tunnel(2);
    const old = (await connectPhone(nth(phones, 0).bearer)).end!;
    const other = (await connectPhone(nth(phones, 1).bearer)).end!;
    await old.control('mac'); await other.control('mac');
    const secret = crypto.getRandomValues(new Uint8Array(32));
    const again = { ...nth(phones, 0), secret, bearer: `Bearer d1.${mac.installId}.${nth(phones, 0).deviceId}.${b64url(secret)}` };
    macEnd.send(await deviceList(again, nth(phones, 1)));
    expect((await old.closing()).code).toBe(CLOSE.replaced);
    expect(other.closed).toBeUndefined();
    await macEnd.processed();
    expect((await connectPhone(nth(phones, 0).bearer)).response.status).toBe(401);
    expect((await connectPhone(again.bearer)).response.status).toBe(101);
  });

  it('keep two sockets per device, the oldest making room', async () => {
    const { phones } = await tunnel();
    const first = (await connectPhone(nth(phones, 0).bearer)).end!;
    await first.control('mac');
    const second = (await connectPhone(nth(phones, 0).bearer)).end!;
    await second.control('mac');
    const third = (await connectPhone(nth(phones, 0).bearer)).end!;
    await third.control('mac');
    expect((await first.closing()).code).toBe(CLOSE.replaced);
    expect(second.closed).toBeUndefined();
  });

  it('are closed for an oversized or malformed frame', async () => {
    const { phones } = await tunnel();
    const phone = (await connectPhone(nth(phones, 0).bearer)).end!;
    await phone.control('mac');
    phone.send(frame(FRAME.data, 1, new Uint8Array(TUNNEL.maxPayload + 1)));
    expect((await phone.closing()).code).toBe(CLOSE.tooBig);
    const other = (await connectPhone(nth(phones, 0).bearer)).end!;
    await other.control('mac');
    other.send(frame(9, 1));
    expect((await other.closing()).code).toBe(CLOSE.tooBig);
  });

});

describe('pairing over the relay', () => {
  const ticketed = (mac: Mac, ticket: Uint8Array) => `SideA-Pair ${mac.installId}.${b64url(ticket)}`;
  async function window(macEnd: End, ticket: Uint8Array, seconds = 300) {
    macEnd.send(JSON.stringify({ type: 'pairing', ticketHash: b64url(await sha256(ticket)), expiresAt: Date.now() / 1000 + seconds }));
    await macEnd.processed();
  }

  it('needs the open sheet\'s ticket', async () => {
    const { mac, macEnd } = await tunnel(0);
    const ticket = crypto.getRandomValues(new Uint8Array(16));
    expect((await connectPhone(ticketed(mac, ticket))).response.status).toBe(403);
    await window(macEnd, ticket);
    const { response, end } = await connectPhone(ticketed(mac, ticket));
    expect(response.status).toBe(101);
    await end!.control('mac');
    end!.send(frame(FRAME.open, 1));
    const open = await macEnd.frame(FRAME.open);
    expect(JSON.parse(new TextDecoder().decode(open.payload))).toEqual({ pairing: true });

    macEnd.send(JSON.stringify({ type: 'pairing' }));
    await macEnd.processed();
    expect((await connectPhone(ticketed(mac, ticket))).response.status).toBe(403);
    expect(end!.closed).toBeUndefined();
  });

  it('expires with the window', async () => {
    const { mac, macEnd } = await tunnel(0);
    const ticket = crypto.getRandomValues(new Uint8Array(16));
    await window(macEnd, ticket, -1);
    expect((await connectPhone(ticketed(mac, ticket))).response.status).toBe(403);
  });
  it('can\'t be stopped by anyone guessing tickets', async () => {
    const { mac, macEnd } = await tunnel(0);
    const ticket = crypto.getRandomValues(new Uint8Array(16));
    await window(macEnd, ticket);
    for (let i = 0; i < 20; i++) {
      expect((await connectPhone(ticketed(mac, crypto.getRandomValues(new Uint8Array(16))))).response.status).toBe(403);
    }
    expect((await connectPhone(ticketed(mac, ticket))).response.status).toBe(101);
  });
  it('allows two sockets and four streams', async () => {
    const { mac, macEnd } = await tunnel(0);
    const ticket = crypto.getRandomValues(new Uint8Array(16));
    await window(macEnd, ticket);
    const one = (await connectPhone(ticketed(mac, ticket))).end!;
    await one.control('mac');
    expect((await connectPhone(ticketed(mac, ticket))).response.status).toBe(101);
    expect((await connectPhone(ticketed(mac, ticket))).response.status).toBe(429);
    for (let stream = 1; stream <= TUNNEL.pairStreams + 1; stream++) one.send(frame(FRAME.open, stream));
    const reset = await one.frame(FRAME.reset);
    expect(reset.stream).toBe(TUNNEL.pairStreams + 1);
    expect(new TextDecoder().decode(reset.payload)).toBe('too_many_streams');
  });
  it('carries 2 MiB at most', async () => {
    const { mac, macEnd } = await tunnel(0);
    const ticket = crypto.getRandomValues(new Uint8Array(16));
    await window(macEnd, ticket);
    const phone = (await connectPhone(ticketed(mac, ticket))).end!;
    await phone.control('mac');
    phone.send(frame(FRAME.open, 1));
    const chunk = new Uint8Array(TUNNEL.maxPayload);
    for (let i = 0; i <= TUNNEL.pairBytes / chunk.length; i++) phone.send(frame(FRAME.data, 1, chunk));
    expect((await phone.closing()).code).toBe(CLOSE.limited);
  });
});

describe('what a tunnel can cost', () => {
  const inObject = (mac: Mac, run: (instance: any, state: DurableObjectState) => unknown): Promise<any> =>
    (runInDurableObject as any)(env.INSTALLS.get(env.INSTALLS.idFromName(mac.installId)), run);
  const budget = (mac: Mac, bytes: number, at = Date.now()) => inObject(mac, (instance, state) => {
    instance.tunnel.schema();
    state.storage.sql.exec('INSERT OR REPLACE INTO tunnel_budget VALUES (1, ?, ?, 0)', Math.floor(at / 86_400_000), bytes);
  });

  it('closes a Mac flooding frames, as it does a phone', async () => {
    const { mac, macEnd } = await tunnel(0);
    const probe = frame(FRAME.reset, (0xfffe << 16 | 1) >>> 0).buffer as ArrayBuffer;
    const at = Date.now() + 1000;
    await inObject(mac, async (instance, state) => {
      const ws = nth(state.getWebSockets('mac'), 0);
      for (let i = 0; i < TUNNEL.macBurstFrames; i++) await instance.tunnel.message(ws, probe, at);
      expect(ws.readyState).toBe(WebSocket.OPEN);
      await instance.tunnel.message(ws, probe, at);
    });
    expect((await macEnd.closing()).code).toBe(CLOSE.limited);
  });
  it('closes open sockets when the day runs out, and a new day starts clean', async () => {
    const { mac, macEnd, phones } = await tunnel(1);
    const phone = (await connectPhone(nth(phones, 0).bearer)).end!;
    await phone.control('mac');
    const later = Date.now() + TUNNEL.budgetFlushEvery + 1;
    await budget(mac, TUNNEL.dayBytes - 1, later);
    await inObject(mac, async (instance, state) => {
      await instance.tunnel.message(state.getWebSockets('phone')[0], frame(FRAME.data, 1, new Uint8Array(16)).buffer, later);
    });
    expect((await phone.closing()).code).toBe(CLOSE.limited);
    expect((await macEnd.closing()).code).toBe(CLOSE.limited);
    await inObject(mac, (_, state) => {
      state.storage.sql.exec('UPDATE tunnel_budget SET day = day - 1');
    });
    expect((await connectMac(mac)).response.status).toBe(101);
  });
  it('turns away a malformed pairing header without waking an object', async () => {
    const spy = vi.spyOn(env.INSTALLS, 'get');
    const open = { ...env, TUNNEL_LIMIT: { limit: async () => ({ success: true }) } } as unknown as Env;
    const response = await worker.fetch(incoming(new Request(BASE + '/v1/tunnel/phone', { headers: { ...upgrade, authorization: `SideA-Pair ${randomId()}.nope` } })), open, context);
    expect(response.status).toBe(401);
    expect(spy).not.toHaveBeenCalled();
  });
  it('limits unproved upgrades per network before waking an object', async () => {
    const closed = { ...env, TUNNEL_LIMIT: { limit: async () => ({ success: false }) } } as unknown as Env;
    const get = vi.fn<() => string>();
    const response = await worker.fetch(incoming(new Request(BASE + '/v1/tunnel/phone', {
      headers: { ...upgrade, authorization: `SideA-Pair ${randomId()}.${randomId()}`, 'cf-connecting-ip': '198.51.100.20' },
    // oxlint-disable-next-line typescript/no-misused-spread -- The stand-in needs only get and idFromName.
    })), { ...closed, INSTALLS: { ...env.INSTALLS, get, idFromName: () => 'x' } } as unknown as Env, context);
    expect(response.status).toBe(429);
    expect(response.headers.get('retry-after')).toBe('10');
    expect(get).not.toHaveBeenCalled();
  });
});
describe('the tunnel and the install', () => {
  it('closes every socket when the install is deleted', async () => {
    const { mac, macEnd, phones } = await tunnel();
    const { end: phoneEnd } = await connectPhone(nth(phones, 0).bearer);
    await phoneEnd!.control('mac');
    expect((await call(await signed(mac, 'DELETE', '/v1/installs'))).status).toBe(204);
    expect((await macEnd.closing()).code).toBe(CLOSE.revoked);
    expect((await phoneEnd!.closing()).code).toBe(CLOSE.revoked);
    expect((await connectMac(mac)).response.status).toBe(401);
    const stub = env.INSTALLS.get(env.INSTALLS.idFromName(mac.installId));
    const tables = await runInDurableObject(stub, (_, state) =>
      state.storage.sql.exec<{ name: string }>("SELECT name FROM sqlite_master WHERE type = 'table'").toArray().map(row => row.name));
    expect(tables.filter(name => !name.startsWith('_') && !name.startsWith('sqlite'))).toEqual([]);
  });

  it('refuses a Mac signed with a key that rotated while the signature was checked', async () => {
    const mac = await newMac();
    const next = await newMac();
    let reads = 0;
    const object = new Tunnel({} as DurableObjectState, () => (reads++ === 0 ? mac.publicKey : next.publicKey), () => {}, async () => {});
    const request = await signed(mac, 'GET', '/v1/tunnel/mac', undefined, { headers: upgrade });
    expect(await object.accept(request, 'mac')).toMatchObject({ status: 401, code: 'unauthorized' });
  });
  it("closes the Mac's socket when the install key rotates, and takes one signed with the new key", async () => {
    const { mac, macEnd } = await tunnel();
    const next = await newMac();
    const rotated = await call(await signed(mac, 'POST', '/v1/installs/rotate', { newPublicKey: b64url(next.publicKey) }));
    expect(rotated.status).toBe(200);
    expect((await macEnd.closing()).code).toBe(CLOSE.revoked);
    expect((await connectMac(mac)).response.status).toBe(401);
    const { response } = await connectMac({ ...next, installId: mac.installId });
    expect(response.status).toBe(101);
  });
});
it('checks byte and frame credit against a deficit model at every transition', () => {
  for (const [burst, rate] of [[TUNNEL.burstBytes, TUNNEL.bytesPerSecond], [TUNNEL.burstFrames, TUNNEL.framesPerSecond]] as const) {
    const bucket = { tokens: burst, at: 0 };
    let deficit = 0;
    let seed = 17;
    let now = 0;
    for (let index = 0; index < 1000; index++) {
      seed = (Math.imul(seed, 1_664_525) + 1_013_904_223) >>> 0;
      const elapsed = (seed >>> 24) % 9 * 125;
      now += elapsed;
      deficit = Math.max(0, deficit - elapsed * rate / 1000);
      const cost = seed % (2 * burst) + 1;
      const allowed = deficit + cost <= burst;
      if (allowed) deficit += cost;
      expect(take(bucket, cost, rate, burst, now)).toBe(allowed);
      expect(bucket.tokens + deficit).toBe(burst);
    }
  }
});
