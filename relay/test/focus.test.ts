// The Live Activity's focus (protocol, Live Activity content state): an opaque per-phone tag, a phase and a time, and an
// alerting update when a turn finishes. Words stay out; the protocol package's fixtures are what the Mac sends.
import { afterEach, describe, expect, it, vi } from 'vitest';
import done from '../../Packages/SideAProtocol/Sources/SideAProtocolFixtures/Fixtures/v1/ActivityContentState.done-focus.json';
import working from '../../Packages/SideAProtocol/Sources/SideAProtocolFixtures/Fixtures/v1/ActivityContentState.working-focus.json';
import { ACTIVITY_DONE_SOUND, FEATURES } from '../src/send';
import { FakeApns, call, hexToken, nth, paired, phoneCall, randomId, signed, type Mac, type Phone } from './helpers';

afterEach(() => vi.restoreAllMocks());

const send = async (mac: Mac, body: unknown) => call(await signed(mac, 'POST', '/v1/send', body));
const result = async (response: Response) => (await response.json<{ results: { result: string }[] }>()).results[0]?.result;
const message = async (response: Response) => (await response.json<{ error: { message: string } }>()).error.message;
const lastTo = (apns: FakeApns, token: string) => nth(apns.to(token), apns.to(token).length - 1);

async function withActivity() {
  const apns = new FakeApns();
  const { mac, phone } = await paired(apns);
  const activityId = randomId();
  const updateToken = hexToken();
  await phoneCall(phone, 'PUT', `/v1/device/activities/${activityId}`, { updateToken });
  return { apns, mac, phone, activityId, updateToken };
}

const update = (phone: Phone, activityId: string, contentState: unknown, extra: Record<string, unknown> = {}) =>
  ({ devices: [phone.deviceId], kind: 'liveactivity', event: 'update', activityId, contentState, priority: 10, ...extra });

describe('Live Activity focus', () => {
  it('relays the fixtures the Mac sends as they are', async () => {
    const { apns, mac, phone, activityId, updateToken } = await withActivity();
    for (const state of [working, done]) {
      expect(await result(await send(mac, update(phone, activityId, state)))).toBe('ok');
      expect(lastTo(apns, updateToken).body.aps['content-state']).toEqual(state);
    }
  });

  it('refuses a focus that could be a session id or words', async () => {
    const { mac, phone, activityId } = await withActivity();
    const refused = async (state: Record<string, unknown>) => {
      const response = await send(mac, update(phone, activityId, { working: 1, waiting: 0, ...state }));
      expect(response.status).toBe(400);
      return message(response);
    };
    expect(await refused({ focus: '8c1d2f3e-4a5b-4c6d-8e7f-9a0b1c2d3e4f' })).toMatch(/16-character tag/);
    expect(await refused({ focus: 'tmux-fix-login' })).toMatch(/16-character tag/);
    expect(await refused({ focus: 'fix the login b!' })).toMatch(/16-character tag/);
    expect(await refused({ focusPhase: 'Fixing the login bug' })).toMatch(/working or done/);
    expect(await refused({ focusSince: '812345600' })).toMatch(/whole number/);
    expect(await refused({ focusSince: 812345600.5 })).toMatch(/whole number/);
    expect(await refused({ focusSince: 1e300 })).toMatch(/whole number/);
    expect(await refused({ focusSince: -1 })).toMatch(/whole number/);
    expect(await refused({ focusTitle: 'Fix the login bug' })).toMatch(/unknown field focusTitle/);
  });

  it('lights the phone up when a turn finishes, with fixed words and a silent sound', async () => {
    const { apns, mac, phone, activityId, updateToken } = await withActivity();
    expect(await result(await send(mac, update(phone, activityId, done, { alert: 'done' })))).toBe('ok');
    const push = lastTo(apns, updateToken);
    expect(push.headers['apns-priority']).toBe('10');
    expect(push.body.aps).toEqual({
      timestamp: expect.any(Number), event: 'update', 'content-state': done,
      alert: { title: { 'loc-key': 'ACTIVITY_DONE_TITLE' }, body: { 'loc-key': 'ACTIVITY_DONE_BODY' }, sound: ACTIVITY_DONE_SOUND },
    });
  });

  it('drops the alert when the budget sends the update at priority 5', async () => {
    const { apns, mac, phone, activityId, updateToken } = await withActivity();
    expect(await result(await send(mac, update(phone, activityId, working)))).toBe('ok');
    expect(lastTo(apns, updateToken).headers['apns-priority']).toBe('10');
    expect(await result(await send(mac, update(phone, activityId, done, { alert: 'done' })))).toBe('ok');
    const push = lastTo(apns, updateToken);
    expect(push.headers['apns-priority']).toBe('5');
    expect(push.body.aps.alert).toBeUndefined();
  });

  it('takes the alert only on an update, and only the one word', async () => {
    const { mac, phone, activityId } = await withActivity();
    const start = await send(mac, { devices: [phone.deviceId], kind: 'liveactivity', event: 'start', contentState: done, alert: 'done' });
    expect(start.status).toBe(400);
    const other = await send(mac, update(phone, activityId, done, { alert: 'Fix the login bug is done' }));
    expect(other.status).toBe(400);
    const end = await send(mac, { ...update(phone, activityId, done, { alert: 'done' }), event: 'end' });
    expect(end.status).toBe(400);
  });

  it('says on every answer which newer shapes it takes', async () => {
    const { mac, phone, activityId } = await withActivity();
    expect(FEATURES).toContain('activity.focus');
    const sent = await send(mac, update(phone, activityId, working));
    expect(sent.headers.get('sidea-features')?.split(' ')).toContain('activity.focus');
    const refused = await send(mac, { kind: 'raw' });
    expect(refused.status).toBe(400);
    expect(refused.headers.get('sidea-features')?.split(' ')).toContain('activity.focus');
    const self = await call(await signed(mac, 'GET', '/v1/installs/self'));
    expect(self.headers.get('sidea-features')?.split(' ')).toContain('activity.focus');
  });
});
