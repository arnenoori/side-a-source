// Small HTML/CSS scenes for milestone releases: decorative (`aria-hidden="true"`), no external assets, Side A's palette.

const LIGHTS = '<i></i><i></i><i></i>';

const VISUALS = new Map([
  ['v0.5.75', `<div class="cl-visual cl-v-bento" aria-hidden="true">
  <div class="cl-win cl-composer">
    <div class="cl-tip">
      <span class="cl-tip-icon">↳</span>
      <span class="cl-tip-text">Make Queue your default</span>
      <span class="cl-tip-cta">Use Queue</span>
    </div>
    <div class="cl-composer-box">
      <span class="cl-composer-ph">Send after this turn…</span>
      <span class="cl-key">⌥↩</span>
      <span class="cl-composer-send">↑</span>
    </div>
  </div>
  <div class="cl-win cl-win-dark cl-updater">
    <div class="cl-upd-head">
      <span class="cl-upd-disc"></span>
      <div><b>Side A 0.5.75</b><small>Small update · verified</small></div>
    </div>
    <div class="cl-upd-bar"><span></span></div>
    <div class="cl-upd-actions">
      <span class="cl-upd-btn">Quit &amp; Refresh</span>
      <span class="cl-upd-safe"><i class="cl-dot cl-dot-ok"></i>Automatic rollback ready</span>
    </div>
  </div>
</div>`],

  ['sidead-v0.2.1', `<div class="cl-visual cl-v-term" aria-hidden="true">
  <div class="cl-win cl-win-dark">
    <div class="cl-win-bar">${LIGHTS}<span>alex@devbox</span><em class="cl-bar-pill">Linux &amp; WSL · 0.2.1</em></div>
    <div class="cl-term-body">
      <p class="cl-term-cmd"><span class="cl-dim">$</span> curl -fsSL https://getsidea.com/install.sh | sh</p>
      <p class="cl-term-row"><i class="cl-dot cl-dot-ok"></i><span>Session handoffs &amp; live sync</span><em>Matches Mac</em></p>
      <p class="cl-term-row"><i class="cl-dot cl-dot-ok"></i><span>Relay tunnel</span><em>Connected</em></p>
      <p class="cl-term-row"><i class="cl-dot cl-dot-ok"></i><span>Sleep alerts</span><em>Quiet</em></p>
    </div>
  </div>
</div>`],

  ['sidead-v0.2.0', `<div class="cl-visual cl-v-ask" aria-hidden="true">
  <div class="cl-win cl-ask">
    <div class="cl-ask-head"><span class="cl-mark cl-mark-claude">✻</span><b>Claude Code</b><em>devbox · now</em></div>
    <p class="cl-ask-title">Run <code>npm test</code>?</p>
    <div class="cl-ask-actions">
      <span class="cl-ask-btn">Deny</span>
      <span class="cl-ask-btn">Always</span>
      <span class="cl-ask-btn is-primary">Allow</span>
    </div>
    <p class="cl-ask-foot"><i class="cl-faceid"></i>Face ID for the risky ones</p>
  </div>
</div>`],

  ['v0.5.74', `<div class="cl-visual cl-v-perf" aria-hidden="true">
  <div class="cl-win">
    <div class="cl-perf-row"><div><b>Pool mode</b><small>Streams replies in chunks</small></div><span class="cl-spark">${'<i></i>'.repeat(9)}</span></div>
    <div class="cl-perf-row"><div><b>Live sessions</b><small>Reads only what’s new</small></div><span class="cl-spark">${'<i></i>'.repeat(9)}</span></div>
    <div class="cl-perf-row"><div><b>Background work</b><small>Keeps the interface free</small></div><span class="cl-spark">${'<i></i>'.repeat(9)}</span></div>
  </div>
</div>`],

  ['v0.5.73', `<div class="cl-visual cl-v-providers" aria-hidden="true">
  <div class="cl-win">
    <div class="cl-win-bar">${LIGHTS}<span>Providers</span></div>
    <div class="cl-prov-list">
      <div class="cl-prov"><span class="cl-mark cl-mark-claude">✻</span><b>Claude Code</b><em><i class="cl-dot cl-dot-ok"></i>Connected</em></div>
      <div class="cl-prov"><span class="cl-mark cl-mark-codex">◎</span><b>Codex</b><em><i class="cl-dot cl-dot-ok"></i>Connected</em></div>
      <div class="cl-prov"><span class="cl-mark cl-mark-new">◆</span><b>Antigravity</b><em class="cl-new">New</em></div>
      <div class="cl-prov cl-prov-add"><span class="cl-mark cl-mark-add">+</span><b>Add an ACP agent</b><em class="cl-test">Test connection</em></div>
    </div>
  </div>
</div>`],

  ['v0.5.72', `<div class="cl-visual cl-v-search" aria-hidden="true">
  <div class="cl-win">
    <div class="cl-find"><span class="cl-find-glass"></span><span class="cl-find-q">wi-fi</span><span class="cl-key">⌘K</span></div>
    <div class="cl-hits">
      <small>Settings</small>
      <div class="cl-hit is-on"><b>iPhone</b><span>Wi-Fi</span><em>↩</em></div>
      <small>Conversations</small>
      <div class="cl-hit"><b>Pairing drops on hotel Wi-Fi</b><em>2h</em></div>
      <div class="cl-hit"><b>Relay fallback when Wi-Fi sleeps</b><em>Yesterday</em></div>
    </div>
  </div>
</div>`],

  ['v0.5.71', `<div class="cl-visual cl-v-settings" aria-hidden="true">
  <div class="cl-win">
    <div class="cl-win-bar">${LIGHTS}<span>Settings</span></div>
    <div class="cl-set-grid">
      <div class="cl-set-side">
        <span class="cl-set-item is-on">Accounts</span>
        <span class="cl-set-item">Autopilot</span>
        <span class="cl-set-item">Pool</span>
        <span class="cl-set-item">Usage</span>
        <span class="cl-set-rule"></span>
        <span class="cl-set-item">Sessions</span>
        <span class="cl-set-item">Notch</span>
        <span class="cl-set-item">iPhone</span>
      </div>
      <div class="cl-set-pane">
        <div class="cl-acct"><span class="cl-mark cl-mark-claude">✻</span><div><b>Claude</b><small>alex · Work</small></div><span class="cl-use cl-use-a"><i></i></span><em>42%</em></div>
        <div class="cl-acct"><span class="cl-mark cl-mark-claude">✻</span><div><b>Claude</b><small>alex · Personal</small></div><span class="cl-use cl-use-b"><i></i></span><em>19%</em></div>
        <div class="cl-acct"><span class="cl-mark cl-mark-codex">◎</span><div><b>Codex</b><small>alex</small></div><span class="cl-use cl-use-c"><i></i></span><em>14%</em></div>
      </div>
    </div>
  </div>
</div>`],
]);

/** @param {string} id */
export function releaseVisualHTML(id) {
  return VISUALS.get(id) ?? '';
}
