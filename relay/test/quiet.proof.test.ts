import { env, runInDurableObject } from 'cloudflare:test';
import { afterEach, expect, it, vi } from 'vitest';
import { macIDFor } from '../src/send';
import { LIMITS, type Install } from '../src/install';
import { FRAME, TUNNEL, frame, type Goodbye } from '../src/tunnel';
import { FakeApns, call, paired, phoneCall, putDevice, signed, type Mac } from './helpers';

afterEach(() => vi.restoreAllMocks());

type MacQuietState = 'never' | 'returned' | 'down' | 'stale' | Goodbye;
const minute = 60_000;
const stateOf = (mac: Mac) => env.INSTALLS.get(env.INSTALLS.idFromName(mac.installId));

it('checks the quiet decision for every watch state, preference, pause and send limit', async () => {
  const apns = new FakeApns();
  const { mac, phone } = await paired(apns);
  const object = stateOf(mac);
  const since = Date.now();
  const states: Array<MacQuietState> = ['never', 'returned', 'down', 'stale', 'quit', 'off', 'sleep'];
  const flags = [false, true].flatMap(notifyQuiet => [false, true].flatMap(paused =>
    [false, true].map(limited => ({ notifyQuiet, paused, limited }))));
  for (const { state, notifyQuiet, paused, limited } of states.flatMap(macState => flags.map(flag => ({ state: macState, ...flag })))) {
    expect((await putDevice(mac, phone, { notifyQuiet })).status).toBe(200);
    apns.clear();
    const due = since + 10 * minute;
    // A row that says up with no socket is a relay restart: the outage runs from when it was found.
    const found = state === 'returned' ? since + minute : due - 1;
    const now = state === 'stale' ? found + 10 * minute : state === 'returned' ? found : due;
    const eligible = ['down', 'stale'].includes(state);
    const sends = eligible && notifyQuiet && !paused && !limited;
    await runInDurableObject(object, async (instance: Install, ctx) => {
      const { sql } = ctx.storage;
      const goodbye = state === 'quit' || state === 'off' || state === 'sleep' ? state : null;
      await instance.watch(since); // Initializes the tunnel schema.
      sql.exec('INSERT OR REPLACE INTO tunnel_mac VALUES (1, ?, ?, ?, ?, ?, 0)',
        Number(['returned', 'stale'].includes(state)), since, Number(state !== 'never'), goodbye, goodbye ? since : null);
      sql.exec('DROP TABLE IF EXISTS quiet_told'); // Every case is its own outage, though they all begin at `since`.
      sql.exec('INSERT OR REPLACE INTO state VALUES (1, ?)', JSON.stringify({
        nonces: {}, windows: limited ? { 'send.minute': { start: now, count: LIMITS.sendsPerMinute } } : {},
      }));
      const original = Reflect.get(instance, 'env'); // oxlint-disable-line quality/no-reflect-get -- swaps the Durable Object's private env, set back below
      Reflect.set(instance, 'env', { ...original, RELAY_PAUSED: paused ? '1' : '0' });
      try {
        const early = eligible ? await instance.watch(found) : now;
        // With nobody asking there is nothing to look again for.
        expect(early).toBe(eligible && !notifyQuiet ? null : now);
        expect(await instance.watch(now)).toBe(!notifyQuiet ? null : state === 'returned' ? found + 10 * minute :
          eligible && (paused || limited) ? now + 5 * minute : null);
        await instance.watch(now);
      } finally {
        Reflect.set(instance, 'env', original);
      }
    });
    const pushes = apns.to(phone.apnsToken);
    expect(pushes, JSON.stringify({ state, notifyQuiet, paused, limited })).toHaveLength(Number(sends));
    const alert = sends ? { 'loc-key': 'PUSH_MAC_QUIET' } : undefined;
    expect(pushes[0]?.body.aps.alert).toEqual(alert);
    expect(pushes[0]?.body.aps['interruption-level']).toBe(sends ? 'passive' : undefined);
    expect(pushes[0]?.body.aps.sound).toBeUndefined();
    expect(pushes[0]?.headers['apns-priority']).toBe(sends ? '5' : undefined);
  }
});

it('lets a phone silence notifyQuiet directly via PUT /v1/device/tokens without losing verification', async () => {
  const apns = new FakeApns();
  const { mac, phone } = await paired(apns);
  expect((await putDevice(mac, phone, { notifyQuiet: true })).status).toBe(200);
  apns.clear();
  const disable = await phoneCall(phone, 'PUT', '/v1/device/tokens', { notifyQuiet: false });
  expect(disable.status).toBe(200);
  expect(await disable.json()).toEqual({ verified: true });
  expect(apns.to(phone.apnsToken)).toHaveLength(0);

  const object = stateOf(mac);
  const since = Date.now();
  await runInDurableObject(object, async (instance: Install, ctx) => {
    await instance.watch(since);
    ctx.storage.sql.exec('INSERT OR REPLACE INTO tunnel_mac VALUES (1, 0, ?, 1, NULL, NULL, 0)', since);
    await instance.watch(since + TUNNEL.quietAfter);
  });
  expect(apns.to(phone.apnsToken)).toHaveLength(0);

  const enable = await phoneCall(phone, 'PUT', '/v1/device/tokens', { notifyQuiet: true });
  expect(enable.status).toBe(200);
  expect(await enable.json()).toEqual({ verified: true });
  await runInDurableObject(object, async (instance: Install, ctx) => {
    ctx.storage.sql.exec('INSERT OR REPLACE INTO tunnel_mac VALUES (1, 0, ?, 1, NULL, NULL, 0)', since);
    await instance.watch(since + TUNNEL.quietAfter);
  });
  expect(apns.to(phone.apnsToken)).toHaveLength(1);
});

async function open(mac: Mac) {
  const response = await call(await signed(mac, 'GET', '/v1/tunnel/mac', undefined, { headers: { upgrade: 'websocket' } }));
  if (!response.webSocket) throw new Error(`Missing Mac socket: ${response.status}`);
  response.webSocket.accept();
  return response.webSocket;
}

async function forwarded(ws: WebSocket, ...messages: Array<string | Uint8Array>) {
  const reset = new Promise<void>(resolve => ws.addEventListener('message', function received(event) {
    if (typeof event.data !== 'string') { ws.removeEventListener('message', received); resolve(); }
  }));
  for (const message of messages) ws.send(message);
  ws.send(frame(FRAME.data, 0xffff0001));
  await reset;
}

it('an aged goodbye yields one alert and a matched silent push on return', async () => {
  const apns = new FakeApns();
  const { mac, phone } = await paired(apns);
  await putDevice(mac, phone, { notifyQuiet: true });
  apns.clear();
  const ws = await open(mac);
  await forwarded(ws, JSON.stringify({ type: 'watch' }), JSON.stringify({ type: 'goodbye', reason: 'off' }));
  const object = stateOf(mac);
  const now = Date.now();
  // Auto-response pings update the hibernating socket timestamp. Age the earlier goodbye to
  // exercise the same rule without waiting out the two-minute grace period.
  await runInDurableObject(object, (_: Install, ctx) => {
    ctx.storage.sql.exec('UPDATE tunnel_mac SET goodbye_at = ?', now - TUNNEL.goodbyeWindow - 1);
  });
  ws.close(1000, 'bye');
  let outage: { up: number; since: number; goodbye: string | null } | undefined;
  for (let attempt = 0; attempt < 100 && outage?.up !== 0; attempt++) {
    outage = await runInDurableObject(object, (_: Install, ctx) =>
      ctx.storage.sql.exec<{ up: number; since: number; goodbye: string | null }>('SELECT up, since, goodbye FROM tunnel_mac').one());
  }
  expect(outage).toMatchObject({ up: 0, goodbye: null });
  await runInDurableObject(object, (instance: Install) => instance.watch((outage?.since ?? now) + TUNNEL.quietAfter));
  expect(apns.to(phone.apnsToken)).toHaveLength(1);
  const back = await open(mac);
  await forwarded(back, JSON.stringify({ type: 'watch' }));
  for (let attempt = 0; attempt < 100 && apns.to(phone.apnsToken).length < 2; attempt++) {
    await runInDurableObject(object, (_: Install, ctx) => ctx.storage.getAlarm());
  }
  const clear = apns.to(phone.apnsToken)[1];
  expect(clear?.body).toEqual({ aps: { 'content-available': 1 }, back: await macIDFor(mac.installId) });
  expect(clear?.headers).toMatchObject({ 'apns-push-type': 'background', 'apns-priority': '5' });
  back.close();
});

