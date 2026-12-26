export type Ask = { kind: 'ask'; agent: 'claude' | 'codex'; title: string; place: string; cmd: string; prompt: string; ran: string; always: string; lasting: string };
type Done = { kind: 'done'; agent: 'claude' | 'codex'; title: string; summary: string; prompt: string };
export type Item = Ask | Done;

export const items: Array<Item> = [
  { kind: 'ask', agent: 'claude', title: 'api', place: 'Personal', cmd: 'pytest -k retry', prompt: 'fix the retry and run the tests', ran: '48 passed in 3.1s', always: 'Always', lasting: 'Always allowed pytest' },
  { kind: 'done', agent: 'claude', title: 'docs', summary: 'Added the changelog entry.', prompt: 'add a changelog entry for the retry fix' },
  { kind: 'ask', agent: 'codex', title: 'web', place: 'Work', cmd: 'npm run build', prompt: 'ship the new pricing page', ran: 'Built in 4.2s', always: 'This session', lasting: 'Allowed npm for this session' },
  { kind: 'done', agent: 'codex', title: 'api', summary: 'All 48 tests pass.', prompt: 'run the full test suite' },
];

export type Rows = Array<[string, string?]>;
type Answer = { rows: Rows; result: 'allow' | 'deny' | 'sent'; message: string };

export const glyph = (agent: Item['agent']) =>
  `<svg class="glyph ${agent}" aria-hidden="true"><use href="#i-${agent === 'claude' ? 'asterisk' : 'code'}" /></svg>`;

/** What the terminal shows once a request has its answer, and the mark the notch closes with. */
export function answered(request: Ask, action: string): Answer {
  const asked: Rows = [[`> ${request.prompt}`], [`⏺ Bash(${request.cmd})`]];
  if (action === 'hand-off') return { rows: [...asked, ['  Do you want to proceed?'], ['  ❯ 1. Yes', 'wait'], ['\u{A0}\u{A0}2. No']], result: 'sent', message: 'Answer in the terminal' };
  if (action === 'deny') return { rows: [...asked, ['  Denied. Trying another way.', 'wait']], result: 'deny', message: 'Denied' };
  return { rows: [...asked, [`  ${request.ran}`, 'ran']], result: 'allow', message: action === 'always' ? request.lasting : 'Allowed' };
}

/** Panes turn inert and the keys turn off as the notch changes; a focus they held moves to the notch itself. */
export function keepFocus(island: HTMLElement, keys: HTMLElement) {
  const held = document.activeElement === keys || island.contains(document.activeElement);
  return () => {
    const now = document.activeElement;
    if (held && (now === document.body || now?.matches(':disabled') || now?.closest('[inert]'))) island.focus({ preventScroll: true });
  };
}

export const printed = (rows: Rows) => rows.map(([text, cls]) => {
  const p = document.createElement('p');
  p.textContent = text;
  if (cls) p.className = cls;
  return p;
});
