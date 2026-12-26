// Sockets that die badly, and telling of an outage around restarts, retries and rollbacks, in the Workers runtime. A socket
// whose other end lost its network is a half-open one here: it never answers the relay's close.
import { env, evictDurableObject, runDurableObjectAlarm, runInDurableObject } from 'cloudflare:test';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { b64url, sha256 } from '../src/bytes';
import { Install } from '../src/install';
import { CLOSE, FRAME, TUNNEL, frame, parseFrame } from '../src/tunnel';
import { BASE, FakeApns, call, newMac, newPhone, nth, paired, phoneCall, putDevice, register, signed, stub, type Mac, type Phone } from './helpers';

afterEach(() => vi.restoreAllMocks());

const minute = 60_000;
const upgrade = { upgrade: 'websocket' };

class End {
  readonly heard: Array<string | ArrayBuffer> = [];
  constructor(readonly ws: WebSocket, halfOpen = false) {
    ws.binaryType = 'arraybuffer';
    ws.accept({ allowHalfOpen: halfOpen });
    ws.addEventListener('message', event => { this.heard.push(event.data as string | ArrayBuffer); });
  }

  words(type: string) {
    return this.heard.filter(message => typeof message === 'string').map(message => JSON.parse(message)).filter(message => message.type === type);
  }

  frames(type: number) {
    return this.heard.flatMap(message => typeof message === 'string' ? [] : [parseFrame(message)!]).filter(parsed => parsed.type === type);
  }
}

async function connectMac(mac: Mac, halfOpen = false) {
  const response = await call(await signed(mac, 'GET', '/v1/tunnel/mac', undefined, { headers: upgrade }));
  return new End(response.webSocket!, halfOpen);
}

async function connectPhone(phone: Phone, halfOpen = false) {
  const response = await call(new Request(`${BASE}/v1/tunnel/phone`, { headers: { ...upgrade, authorization: phone.bearer } }));
  return new End(response.webSocket!, halfOpen);
}

const listed = async (phone: Phone) => JSON.stringify({ type: 'devices', devices: [{ id: phone.deviceId, secretHash: b64url(await sha256(phone.secret)) }] });
const inObject = <T>(mac: Mac, run: (instance: Install, state: DurableObjectState) => T | Promise<T>) => runInDurableObject(stub(mac.installId), run);
const row = (state: DurableObjectState) => state.storage.sql.exec<{ up: number; since: number; watch: number; goodbye: string | null }>('SELECT up, since, watch, goodbye FROM tunnel_mac').one();
const tables = (state: DurableObjectState) => state.storage.sql.exec<{ name: string }>("SELECT name FROM sqlite_master WHERE type = 'table'").toArray()
  .map(({ name }) => name).filter(name => !name.startsWith('_') && !name.startsWith('sqlite'));

// A Mac that went away without a word at `since`, with two phones that asked to hear of it.
async function goneQuiet(apns: FakeApns) {
  const { mac, phone } = await paired(apns, undefined, { notifyQuiet: true });
  const second = newPhone(mac);
  await putDevice(mac, second, { notifyQuiet: true });
  await phoneCall(second, 'POST', '/v1/device/verify', { challenge: apns.last(second.apnsToken)!.body.verify.challenge });
  apns.clear();
  const since = Date.now() - TUNNEL.quietAfter;
  await inObject(mac, async (instance, { storage }) => {
    await instance.watch(since);
    storage.sql.exec('INSERT INTO tunnel_mac VALUES (1, 0, ?, 1, NULL, NULL, 0)', since);
  });
  return { mac, phones: [phone, second] as const };
}

describe('a socket the relay closed', () => {
  it('keeps its slot until its end answers, so no other phone gets its streams', async () => {
    const mac = await newMac();
    await register(mac);
    const macEnd = await connectMac(mac);
    const phone = newPhone(mac);
    macEnd.ws.send(await listed(phone));
    const barrier = 0xffff0001;
    macEnd.ws.send(frame(FRAME.data, barrier));
    await vi.waitFor(() => expect(macEnd.frames(FRAME.reset)).toHaveLength(1));
    const ends = [await connectPhone(phone, true), await connectPhone(phone, true)];
    // The third and the fourth push the first two out, which have lost their network and never answer.
    ends.push(await connectPhone(phone), await connectPhone(phone));
    for (const end of ends.slice(2)) end.ws.send(frame(FRAME.open, 1));
    await vi.waitFor(() => expect(macEnd.frames(FRAME.open)).toHaveLength(2));
    const slots = await inObject(mac, (_, state) => state.getWebSockets('phone').map(ws => (ws.deserializeAttachment() as { slot: number }).slot));
    expect(new Set(slots)).toEqual(new Set([1, 2, 3, 4]));
  });

  it('is gone to the phones at once when it was the Mac', async () => {
    const mac = await newMac();
    await register(mac);
    const macEnd = await connectMac(mac, true);
    const phone = newPhone(mac);
    macEnd.ws.send(await listed(phone));
    macEnd.ws.send(frame(FRAME.data, 0xffff0001));
    await vi.waitFor(() => expect(macEnd.frames(FRAME.reset)).toHaveLength(1));
    const end = await connectPhone(phone);
    await vi.waitFor(() => expect(end.words('mac')).toEqual([{ type: 'mac', online: true }]));
    const next = await newMac();
    expect((await call(await signed(mac, 'POST', '/v1/installs/rotate', { newPublicKey: b64url(next.publicKey) }))).status).toBe(200);
    await vi.waitFor(() => expect(end.words('mac').at(-1)).toEqual({ type: 'mac', online: false }));
  });
});

// A Mac that lost its network `quietFor` ago: its socket is still open here, and nothing answers on it.
async function lostNetwork(quietFor: number) {
  const mac = await newMac();
  await register(mac);
  const macEnd = await connectMac(mac, true);
  const phone = newPhone(mac);
  macEnd.ws.send(await listed(phone));
  macEnd.ws.send(frame(FRAME.data, 0xffff0001));
  await vi.waitFor(() => expect(macEnd.frames(FRAME.reset)).toHaveLength(1));
  const lost = Date.now() - quietFor;
  // Asleep since, as an object with no traffic is, so nothing in memory says otherwise.
  const lose = async () => {
    await inObject(mac, (_, state) => nth(state.getWebSockets('mac'), 0).serializeAttachment({ kind: 'mac', opened: lost }));
    await evictDurableObject(stub(mac.installId));
  };
  return { mac, macEnd, phone, lost, lose };
}

describe('a Mac that lost its network', () => {
  it('is offline to the next phone that connects, and its outage runs from its last word', async () => {
    const { mac, macEnd, phone, lost, lose } = await lostNetwork(TUNNEL.silentAfter + 1000);
    const closed = new Promise<number>(resolve => macEnd.ws.addEventListener('close', event => resolve(event.code)));
    await lose();
    const end = await connectPhone(phone);
    await vi.waitFor(() => expect(end.words('mac')).toEqual([{ type: 'mac', online: false }]));
    expect(await closed).toBe(CLOSE.silent);
    expect(await inObject(mac, (_, state) => row(state))).toMatchObject({ up: 0, since: lost });
  });

  it('is offline to a phone already connected as soon as it opens a stream, and online again once it is back', async () => {
    const { mac, phone, lose } = await lostNetwork(TUNNEL.silentAfter + 1000);
    const end = await connectPhone(phone);
    await vi.waitFor(() => expect(end.words('mac')).toEqual([{ type: 'mac', online: true }]));
    await lose();
    end.ws.send(frame(FRAME.open, 1));
    await vi.waitFor(() => expect(end.frames(FRAME.reset)).toHaveLength(1));
    expect(end.words('mac').at(-1)).toEqual({ type: 'mac', online: false });
    await connectMac(mac);
    await vi.waitFor(() => expect(end.words('mac').at(-1)).toEqual({ type: 'mac', online: true }));
  });

  it('is online while its data still arrives, however long its ping is held up behind it', async () => {
    const { macEnd, phone, lose } = await lostNetwork(TUNNEL.silentAfter + 1000);
    await lose();
    macEnd.ws.send(frame(FRAME.data, 0xffff0001));
    await vi.waitFor(() => expect(macEnd.frames(FRAME.reset)).toHaveLength(2));
    const end = await connectPhone(phone);
    await vi.waitFor(() => expect(end.words('mac')).toEqual([{ type: 'mac', online: true }]));
  });

  it('gets a moment to come back before its phones are told it went quiet', async () => {
    const { mac, phone, lose } = await lostNetwork(TUNNEL.quietAfter + 60_000);
    const apns = new FakeApns();
    await putDevice(mac, phone, { notifyQuiet: true });
    await inObject(mac, (_, state) => { state.storage.sql.exec('UPDATE tunnel_mac SET watch = 1'); });
    await lose();
    const asked = Date.now();
    await connectPhone(phone);
    const alarm = () => inObject(mac, (_, state) => state.storage.getAlarm());
    await vi.waitFor(async () => expect(await alarm()).toBeLessThan(asked + TUNNEL.quietAfter / 2));
    expect(await alarm()).toBeGreaterThanOrEqual(asked + TUNNEL.returns);
    expect(apns.to(phone.apnsToken).filter(push => push.body.aps?.alert)).toEqual([]);
  });

  it('is still taken for online while a late ping could explain the silence', async () => {
    const { phone, lose } = await lostNetwork(TUNNEL.silentAfter - 10_000);
    await lose();
    const end = await connectPhone(phone);
    await vi.waitFor(() => expect(end.words('mac')).toEqual([{ type: 'mac', online: true }]));
  });
});

describe('an outage', () => {
  it('is not one when the Mac said goodbye, however late the relay hears its socket end', async () => {
    const mac = await newMac();
    await register(mac);
    await connectMac(mac);
    const said = Date.now() - 5 * minute;
    const outage = await inObject(mac, async (instance, state) => {
      const ws = nth(state.getWebSockets('mac'), 0);
      ws.serializeAttachment({ kind: 'mac', opened: said - minute });
      state.storage.sql.exec("UPDATE tunnel_mac SET watch = 1, goodbye = 'sleep', goodbye_at = ?", said);
      ws.close(1000, '');
      await instance.webSocketClose(ws, 1006);
      return row(state);
    });
    expect(outage).toMatchObject({ up: 0, goodbye: 'sleep' });
  });

  it('wakes the object to look for it only once a phone has asked to hear of one', async () => {
    const { mac, phone } = await paired(new FakeApns());
    const macEnd = await connectMac(mac);
    macEnd.ws.send(JSON.stringify({ type: 'watch' }));
    await vi.waitFor(async () => expect((await inObject(mac, (_, state) => row(state))).watch).toBe(1));
    const alarm = () => inObject(mac, (_, state) => state.storage.getAlarm());
    expect(await runDurableObjectAlarm(stub(mac.installId))).toBe(true);
    expect(await alarm()).toBeGreaterThan(Date.now() + 23 * 60 * minute);
    expect((await phoneCall(phone, 'PUT', '/v1/device/tokens', { notifyQuiet: true })).status).toBe(200);
    expect(await alarm()).toBeLessThanOrEqual(Date.now() + TUNNEL.quietAfter);
  });

  it('is not told to a phone that first asks when the outage is already old', async () => {
    const apns = new FakeApns();
    const { mac, phone } = await paired(apns);
    await connectMac(mac);
    await inObject(mac, (_, state) => { state.storage.sql.exec('UPDATE tunnel_mac SET up = 0, watch = 1, since = ?', Date.now() - TUNNEL.quietAfter - minute); });
    await phoneCall(phone, 'PUT', '/v1/device/tokens', { notifyQuiet: true });
    expect(await inObject(mac, instance => instance.watch(Date.now()))).toBeNull();
    expect(apns.pushes).toHaveLength(0);
  });

  it('is told ten minutes in to a phone that asks when it has just begun', async () => {
    const apns = new FakeApns();
    const { mac, phone } = await paired(apns);
    await connectMac(mac);
    const since = Date.now() - minute;
    await inObject(mac, (_, state) => { state.storage.sql.exec('UPDATE tunnel_mac SET up = 0, watch = 1, since = ?', since); });
    await phoneCall(phone, 'PUT', '/v1/device/tokens', { notifyQuiet: true });
    expect(await inObject(mac, (_, state) => state.storage.getAlarm())).toBe(since + TUNNEL.quietAfter);
    await inObject(mac, instance => instance.watch(since + TUNNEL.quietAfter));
    expect(apns.to(phone.apnsToken)).toHaveLength(1);
  });

  it('is looked for even when the alarm ran before the Mac asked to be watched', async () => {
    const { mac } = await paired(new FakeApns(), undefined, { notifyQuiet: true });
    const macEnd = await connectMac(mac);
    expect(await runDurableObjectAlarm(stub(mac.installId))).toBe(true);
    macEnd.ws.send(JSON.stringify({ type: 'watch' }));
    await vi.waitFor(async () => expect((await inObject(mac, (_, state) => row(state))).watch).toBe(1));
    const alarm = await inObject(mac, (_, state) => state.storage.getAlarm());
    expect(alarm).toBeLessThanOrEqual(Date.now() + TUNNEL.quietAfter);
  });

  it('is told to each phone once when Apple puts one of them off', async () => {
    const apns = new FakeApns();
    const { mac, phones: [first, second] } = await goneQuiet(apns);
    apns.answer(second.apnsToken, { status: 429, reason: 'TooManyRequests' });
    await inObject(mac, async instance => {
      const now = Date.now();
      const again = await instance.watch(now);
      expect(again).toBe(now + minute);
      expect(await instance.watch(now + minute)).toBeNull();
    });
    expect(apns.to(first.apnsToken)).toHaveLength(1);
    expect(apns.to(second.apnsToken)).toHaveLength(2);
  });

  it('is cleared after its alert, not before, when the Mac comes back while Apple is being told', async () => {
    const apns = new FakeApns();
    const { mac, phones } = await goneQuiet(apns);
    let accept = () => {};
    const accepted = new Promise<{ status: number }>(resolve => { accept = () => resolve({ status: 200 }); });
    for (const phone of phones) apns.answer(phone.apnsToken, () => accepted);
    const watching = inObject(mac, instance => instance.watch(Date.now()));
    await vi.waitFor(() => expect(apns.pushes).toHaveLength(2));
    await connectMac(mac);
    await inObject(mac, (_, state) => state.storage.getAlarm());
    expect(apns.pushes).toHaveLength(2);
    accept();
    await watching;
    await vi.waitFor(() => expect(apns.pushes).toHaveLength(4));
    for (const phone of phones) expect(apns.to(phone.apnsToken).map(({ body }) => 'back' in body)).toEqual([false, true]);
  });

  // The empty table is a rollback's: this relay ran, the one before it told of the outage, and this one is back.
  it.each([false, true])('that a relay from before kept only on the row is still cleared (after a rollback: %s)', async rolledBack => {
    const apns = new FakeApns();
    const { mac, phones } = await goneQuiet(apns);
    await inObject(mac, (_, state) => {
      state.storage.sql.exec('UPDATE tunnel_mac SET alerted = 1');
      if (rolledBack) state.storage.sql.exec('CREATE TABLE quiet_told(id TEXT PRIMARY KEY, outage INTEGER)');
    });
    await connectMac(mac);
    await vi.waitFor(() => expect(apns.pushes).toHaveLength(2));
    for (const phone of phones) expect(apns.last(phone.apnsToken)?.body.back).toBeDefined();
  });

  it('is cleared when the relay restarted before it heard that Apple took the alert', async () => {
    const apns = new FakeApns();
    const { mac, phones } = await goneQuiet(apns);
    for (const phone of phones) apns.answer(phone.apnsToken, () => new Promise(() => {}));
    await inObject(mac, async (instance, state) => {
      void instance.watch(Date.now());
      await vi.waitFor(() => expect(apns.pushes).toHaveLength(2));
      for (const phone of phones) apns.answer(phone.apnsToken, { status: 200 });
      await new Install(state, env)['allClear'](false, Date.now());
    });
    for (const phone of phones) expect(apns.to(phone.apnsToken).map(({ body }) => 'back' in body)).toEqual([false, true]);
  });

  it('leaves nothing of a phone that unpairs while its Mac is away', async () => {
    const apns = new FakeApns();
    const { mac, phones: [phone] } = await goneQuiet(apns);
    await inObject(mac, instance => instance.watch(Date.now()));
    expect((await phoneCall(phone, 'DELETE', '/v1/device')).status).toBe(204);
    const left = await inObject(mac, (_, { storage }) => storage.sql.exec<{ id: string }>('SELECT id FROM quiet_told').toArray());
    expect(left.map(({ id }) => id)).not.toContain(phone.deviceId);
    expect(left).toHaveLength(1);
  });

  it('leaves nothing behind when the install is deleted while Apple is being told', async () => {
    const apns = new FakeApns();
    const { mac, phones } = await goneQuiet(apns);
    let accept = () => {};
    const accepted = new Promise<{ status: number }>(resolve => { accept = () => resolve({ status: 200 }); });
    for (const phone of phones) apns.answer(phone.apnsToken, () => accepted);
    const alarm = inObject(mac, instance => instance.alarm());
    await vi.waitFor(() => expect(apns.pushes).toHaveLength(2));
    expect((await call(await signed(mac, 'DELETE', '/v1/installs'))).status).toBe(204);
    accept();
    await alarm;
    expect(await inObject(mac, (_, state) => tables(state))).toEqual([]);
  });
});
