export function formatMemory(mb) {
  return mb >= 1024 ? `${(mb / 1024).toFixed(1)} GB` : `${Math.round(mb)} MB`;
}

const SHORTCUTS = {
  ask: { KeyY: 'allow', KeyN: 'deny', KeyA: 'always', KeyT: 'terminal' },
  done: { KeyR: 'reply', KeyG: 'go' },
  compact: { KeyI: 'expand', KeyY: 'allow', KeyN: 'deny' },
};

export function islandShortcut(state, event) {
  if (event.key === 'Escape') return state === 'ask' || state === 'reply' ? 'collapse' : state === 'done' ? 'dismiss' : null;
  if (!event.ctrlKey || !event.altKey || event.metaKey) return null;
  return SHORTCUTS[state]?.[event.code] ?? null;
}

export function macSleeps({ keepAwake, lidOption, lidClosed, working, idleMs }, grace) {
  if (lidClosed && !(keepAwake && lidOption)) return true;
  if (!keepAwake) return false;
  return !working && idleMs >= grace;
}
