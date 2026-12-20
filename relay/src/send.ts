// What the Mac may ask for, and the only APNs payloads the relay builds from it. The Mac never
// sends an `aps` dictionary or any visible text.
import { ID } from './auth';
import { b64url, fromB64url, sha256 } from './bytes';

export const MAX_DEVICES = 10;
export const MAX_SEALED = 3000;
export const MAX_APNS_PAYLOAD = 4096;

// The App Store app. A token belongs to one app and one APNs environment, so each registration says
// which; the topic is that bundle id, plus a suffix for Live Activities.
export const DEFAULT_BUNDLE = 'com.arnenoori.sidea.remote';
export const DEFAULT_BUNDLES = [DEFAULT_BUNDLE, `${DEFAULT_BUNDLE}.dev`];
const activityTopic = (bundle: string) => `${bundle}.push-type.liveactivity`;

// Shown when the Notification Service Extension can't run; the words live in the app's
// Localizable.strings.
export const FALLBACK: Record<string, string> = {
  REQUEST: 'PUSH_REQUEST_FALLBACK',
  REQUEST_DESTRUCTIVE: 'PUSH_REQUEST_FALLBACK',
  QUESTION: 'PUSH_QUESTION_FALLBACK',
  PLAN: 'PUSH_PLAN_FALLBACK',
  FINISHED: 'PUSH_FINISHED_FALLBACK',
  LIMIT: 'PUSH_LIMIT_FALLBACK',
  HEALTH: 'PUSH_HEALTH_FALLBACK',
  ROTATION: 'PUSH_ROTATION_FALLBACK',
  TEST: 'PUSH_TEST_FALLBACK',
};
export const ANSWERED = 'PUSH_ANSWERED';
// The relay's own pushes about a Mac going quiet: no envelope, no mutable-content, words fixed here and in the app's
// Localizable.strings. The Mac can't ask for any of them, so none is in FALLBACK. Each Mac has its own collapse id
// (`mac-quiet-<macID>`), so two Macs never replace one another's notice and the phone knows which one to remove.
export const QUIET_CATEGORY = 'MAC_QUIET';
export const QUIET_COLLAPSE = 'mac-quiet';
export const QUIET = { quiet: 'PUSH_MAC_QUIET', asleep: 'PUSH_MAC_ASLEEP' } as const;
export type Quiet = keyof typeof QUIET | 'back';
const LEVELS = ['passive', 'active', 'time-sensitive'];
const PASSIVE = ['TEST'];
// Health is never time-sensitive: a message that didn't send may be active, the rest the Mac sends passive.
const CALM = ['HEALTH'];

function levelOf(category: string, asked: string): string {
  if (PASSIVE.includes(category)) return 'passive';
  return CALM.includes(category) && asked === 'time-sensitive' ? 'active' : asked;
}
const OPAQUE = /^[A-Za-z0-9_-]{1,64}$/;
// ActivityFocusTag: 12 bytes of an HMAC under the phone's push key, base64url. Exactly that, so a session id the Mac
// forgot to tag (a UUID, `tmux-<name>`) is refused rather than relayed.
const FOCUS_TAG = /^[A-Za-z0-9_-]{16}$/;
const PHASES = ['working', 'done'];
// focusSince is whole seconds since 2001 (ActivityKit's Date); beyond this a phone's timer range could not be built.
const LAST_FOCUS_SINCE = 2 ** 32;
// What this relay takes beyond what every shipped Mac sends, said on every response (`sidea-features`), so a Mac
// sends the newer shape only to a relay that knows it and keeps working against one deployed before.
export const FEATURES = ['activity.focus'];
// In the app bundle from the build that first sends `activity.focus`, the only phones a done alert goes to.
export const ACTIVITY_DONE_SOUND = 'Silence.caf';

interface Common {
  devices: Array<string>;
  priority: 5 | 10;
  expiresIn: number;
}

export interface Alert extends Common {
  kind: 'alert';
  category: string;
  collapseId: string;
  sound: boolean;
  level: string;
  sealed: Record<string, string>;
}

export interface Dismiss extends Common {
  kind: 'dismiss';
  collapseId: string;
}

export interface ContentState {
  working: number;
  waiting: number;
  topRequest?: string | null;
  soonestReset?: number | null;
  tightestPercent?: number | null;
  focus?: string | null;
  focusPhase?: string | null;
  focusSince?: number | null;
}

// The phone reports an activity's id after its start, so only an update or an end names one.
export type LiveActivity = Common & {
  kind: 'liveactivity';
  contentState: ContentState;
  staleDate?: number;
  dismissalDate?: number;
  relevance?: number;
  // A turn finished on a phone that was sent no notification for it: the phone lights up with the activity, silently.
  // Words fixed here; the view says which session.
  alert?: 'done';
} & ({ event: 'start'; activityId?: undefined } | { event: 'update' | 'end'; activityId: string });

export type Send = Alert | Dismiss | LiveActivity;

export class Invalid extends Error {}

function fail(message: string): never {
  throw new Invalid(message);
}
export const isObject = (value: unknown): value is Record<string, unknown> =>
  typeof value === 'object' && value !== null && !Array.isArray(value);
const isCount = (value: unknown, max = 10_000) => Number.isInteger(value) && (value as number) >= 0 && (value as number) <= max;
const isTime = (value: unknown) => isCount(value, 2 ** 32);

function only(value: Record<string, unknown>, keys: Array<string>, what: string) {
  for (const key of Object.keys(value)) if (!keys.includes(key)) fail(`${what}: unknown field ${key}`);
}

function sealedEnvelope(value: unknown): string {
  if (typeof value !== 'string' || value.length > MAX_SEALED) return fail('sealed: too long or not a string');
  const bytes = fromB64url(value);
  // 0x02 ‖ keyId(4) ‖ nonce(12) ‖ ciphertext ‖ tag(16). Version 1's AAD joined its fields bare; phones refuse it.
  if (!bytes || bytes.length < 1 + 4 + 12 + 1 + 16 || bytes[0] !== 0x02) fail('sealed: not a v2 envelope');
  return value;
}

function contentState(value: unknown): ContentState {
  if (!isObject(value)) return fail('contentState: not an object');
  only(value, ['working', 'waiting', 'topRequest', 'soonestReset', 'tightestPercent', 'focus', 'focusPhase', 'focusSince'], 'contentState');
  const { working, waiting, topRequest, soonestReset, tightestPercent, focus, focusPhase, focusSince } = value;
  if (!isCount(working) || !isCount(waiting)) fail('contentState: working and waiting are counts');
  if (topRequest != null && (typeof topRequest !== 'string' || !OPAQUE.test(topRequest))) fail('contentState: topRequest is an opaque id');
  if (soonestReset != null && (typeof soonestReset !== 'number' || !Number.isFinite(soonestReset))) fail('contentState: soonestReset is a number');
  if (tightestPercent != null && !isCount(tightestPercent, 100)) fail('contentState: tightestPercent is 0-100');
  if (focus != null && (typeof focus !== 'string' || !FOCUS_TAG.test(focus))) fail('contentState: focus is a 16-character tag');
  if (focusPhase != null && (typeof focusPhase !== 'string' || !PHASES.includes(focusPhase))) fail('contentState: focusPhase is working or done');
  if (focusSince != null && (typeof focusSince !== 'number' || !Number.isInteger(focusSince) || focusSince < 0 || focusSince > LAST_FOCUS_SINCE)) {
    fail('contentState: focusSince is a whole number of seconds since 2001');
  }
  return value as unknown as ContentState; // oxlint-disable-line quality/no-chained-type-assertions -- every field is checked above
}

function liveActivity(value: Record<string, unknown>, common: Common): LiveActivity {
  only(value, ['devices', 'kind', 'event', 'activityId', 'contentState', 'staleDate', 'dismissalDate', 'relevance', 'priority', 'expiresIn', 'alert'],
    'liveactivity');
  const { event, activityId, staleDate, dismissalDate, relevance, alert } = value;
  if (event !== 'start' && event !== 'update' && event !== 'end') return fail('event: start, update or end');
  if (event === 'start' && activityId !== undefined) fail('activityId: the phone reports it after a start');
  if (alert !== undefined && (alert !== 'done' || event !== 'update')) fail('alert: done, on an update');
  if (staleDate !== undefined && !isTime(staleDate)) fail('staleDate: unix seconds');
  if (dismissalDate !== undefined && !isTime(dismissalDate)) fail('dismissalDate: unix seconds');
  if (relevance !== undefined && !isCount(relevance, 100)) fail('relevance: 0-100');
  const activity = {
    ...common, kind: 'liveactivity' as const, contentState: contentState(value.contentState), staleDate: staleDate as number | undefined,
    dismissalDate: dismissalDate as number | undefined, relevance: relevance as number | undefined, alert: alert === 'done' ? 'done' as const : undefined,
  };
  if (event === 'start') return { ...activity, event };
  if (typeof activityId !== 'string' || !OPAQUE.test(activityId)) return fail('activityId: required for update and end');
  return { ...activity, event, activityId };
}

export function parseSend(value: unknown): Send {
  if (!isObject(value)) return fail('body: not an object');
  const { devices, kind } = value;
  if (!Array.isArray(devices) || devices.length === 0 || devices.length > MAX_DEVICES) fail(`devices: 1 to ${MAX_DEVICES}`);
  if (!(devices as Array<unknown>).every(id => typeof id === 'string' && ID.test(id))) fail('devices: not device ids');
  if (new Set(devices).size !== (devices as Array<string>).length) fail('devices: duplicates');
  const priority = value.priority ?? (kind === 'alert' ? 10 : 5);
  if (priority !== 5 && priority !== 10) fail('priority: 5 or 10');
  const expiresIn = value.expiresIn ?? 3600;
  if (!isCount(expiresIn, 86_400)) fail('expiresIn: 0 to 86400 seconds');
  const common = { devices: devices as Array<string>, priority: priority as 5 | 10, expiresIn: expiresIn as number };

  if (kind === 'alert') {
    only(value, ['devices', 'kind', 'category', 'collapseId', 'priority', 'expiresIn', 'sound', 'level', 'sealed'], 'alert');
    const { category, collapseId, sound = true, level = 'active', sealed } = value;
    if (typeof category !== 'string' || !Object.hasOwn(FALLBACK, category)) fail('category: unknown');
    if (typeof collapseId !== 'string' || !OPAQUE.test(collapseId)) fail('collapseId: an opaque id up to 64 characters');
    if (typeof sound !== 'boolean') fail('sound: a boolean');
    if (typeof level !== 'string' || !LEVELS.includes(level)) fail('level: passive, active or time-sensitive');
    if (!isObject(sealed)) return fail('sealed: an object of device id to envelope');
    only(sealed, common.devices, 'sealed');
    const envelopes: Record<string, string> = {};
    for (const id of common.devices) envelopes[id] = sealedEnvelope(sealed[id]);
    return { ...common, kind, category: category as string, collapseId: collapseId as string, sound, level: level as string, sealed: envelopes };
  }
  if (kind === 'dismiss') {
    only(value, ['devices', 'kind', 'collapseId', 'priority', 'expiresIn'], 'dismiss');
    if (typeof value.collapseId !== 'string' || !OPAQUE.test(value.collapseId)) fail('collapseId: an opaque id up to 64 characters');
    return { ...common, kind, collapseId: value.collapseId as string };
  }
  if (kind === 'liveactivity') return liveActivity(value, common);
  return fail('kind: alert, dismiss or liveactivity');
}

export interface ApnsRequest {
  pushType: 'alert' | 'liveactivity' | 'background';
  topic: string;
  priority: 5 | 10;
  expiration: number;
  collapseId?: string;
  payload: string;
}

export function alertRequest(send: Alert | Dismiss, deviceId: string, now: number, bundle = DEFAULT_BUNDLE): ApnsRequest {
  const aps: Record<string, unknown> = send.kind === 'alert'
    ? {
        alert: { 'loc-key': FALLBACK[send.category] },
        'mutable-content': 1,
        category: send.category,
        ...(send.sound ? { sound: 'default' } : {}),
        'interruption-level': levelOf(send.category, send.level),
      }
    : { alert: { 'loc-key': ANSWERED }, category: 'ANSWERED', 'interruption-level': 'passive' };
  const body = send.kind === 'alert' ? { aps, e: send.sealed[deviceId] } : { aps };
  return {
    pushType: 'alert', topic: bundle, priority: send.priority, collapseId: send.collapseId,
    expiration: send.expiresIn ? now + send.expiresIn : 0, payload: JSON.stringify(body),
  };
}

// A Mac went quiet or has slept a day: an alert. When it is back, a silent background push instead: the phone removes
// that Mac's delivered notice and shows nothing, since an all-clear makes people ask why it was off. `q` and `back` are
// the same macID a Live Activity names, so the phone can open or match that Mac. Says nothing but what the loc-key says.
export function quietRequest(kind: Quiet, macID: string, now: number, bundle = DEFAULT_BUNDLE): ApnsRequest {
  if (kind === 'back') {
    return {
      pushType: 'background', topic: bundle, priority: 5, expiration: now + 3600,
      payload: JSON.stringify({ aps: { 'content-available': 1 }, back: macID }),
    };
  }
  const collapseId = `${QUIET_COLLAPSE}-${macID}`;
  const aps = {
    alert: { 'loc-key': QUIET[kind] }, category: QUIET_CATEGORY, 'thread-id': collapseId, 'interruption-level': 'passive',
  };
  return {
    pushType: 'alert', topic: bundle, priority: 5, collapseId, expiration: now + 6 * 3600, payload: JSON.stringify({ aps, q: macID }),
  };
}

// The only identity a Live Activity's plaintext attributes carry; the phone computes the same.
export const macIDFor = async (installId: string) => b64url((await sha256(`SideA macID v1\n${installId}`)).slice(0, 12));

export function activityRequest(send: LiveActivity, priority: 5 | 10, macID: string, now: number, bundle: string): ApnsRequest {
  const aps: Record<string, unknown> = { timestamp: now, event: send.event, 'content-state': send.contentState };
  if (send.staleDate !== undefined) aps['stale-date'] = send.staleDate;
  if (send.dismissalDate !== undefined) aps['dismissal-date'] = send.dismissalDate;
  if (send.relevance !== undefined) aps['relevance-score'] = send.relevance;
  if (send.event === 'start') {
    aps['attributes-type'] = 'MacActivityAttributes';
    aps.attributes = { macID };
    aps.alert = { title: { 'loc-key': 'ACTIVITY_START_TITLE' }, body: { 'loc-key': 'ACTIVITY_START_BODY' } };
  }
  // Only at priority 10: past the budget the update goes at 5, quietly, and an alert there would light the phone anyway.
  // Explicitly silent: Apple's "Starting and updating Live Activities with ActivityKit push notifications" puts `sound`
  // inside `alert`, and ActivityKit's AlertConfiguration.AlertSound has only `.default` and `.named(_:)`; neither says
  // what an alert without `sound` plays, so this names a silent file the app ships.
  if (send.alert === 'done' && priority === 10) {
    aps.alert = { title: { 'loc-key': 'ACTIVITY_DONE_TITLE' }, body: { 'loc-key': 'ACTIVITY_DONE_BODY' }, sound: ACTIVITY_DONE_SOUND };
  }
  return {
    pushType: 'liveactivity', topic: activityTopic(bundle), priority,
    expiration: send.expiresIn ? now + send.expiresIn : 0, payload: JSON.stringify({ aps }),
  };
}

// The silent push that proves a phone holds a token: the app posts `challenge` back to
// POST /v1/device/verify. Background pushes must go at priority 5.
export function challengeRequest(installId: string, deviceId: string, challenge: string, bundle: string): ApnsRequest {
  return {
    pushType: 'background', topic: bundle, priority: 5, expiration: 0,
    payload: JSON.stringify({ aps: { 'content-available': 1 }, verify: { install: installId, device: deviceId, challenge } }),
  };
}
