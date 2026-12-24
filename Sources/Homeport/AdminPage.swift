import Foundation

/// The settings page, served by `Admin` at `/admin`. One self-contained HTML
/// document in the XTech Studio idiom: one dark ground, hairlines instead of
/// boxes, the accent as a point of light. It loads `/admin/api/state`, lets the
/// owner hide Notes folders, set the Messages read mode and its exceptions,
/// and record the (not yet used) local model, then POSTs one save.
enum AdminPage {
    static let html = #"""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="color-scheme" content="dark">
<title>Homeport Settings</title>
<link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=Geist:wght@300;400;500&family=Geist+Mono:wght@400&display=swap">
<style>
  :root {
    --bg-0: #050506; --bg-1: #08090b; --bg-2: #0b0c10;
    --text: #f4f4f5; --muted: #91959e; --dim: #7a7d85;
    --line: rgba(244,244,245,0.07); --line-2: rgba(244,244,245,0.12);
    --accent: #6e8fff; --accent-dim: rgba(110,143,255,0.38); --accent-wash: rgba(110,143,255,0.06);
    --accent-tint: rgba(110,143,255,0.08);
    --ok: #5ccb8a; --warn: #e2b53f; --bad: #ef6f6f;
    --font-sans: "Geist", -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif;
    --font-mono: "Geist Mono", ui-monospace, SFMono-Regular, Menlo, monospace;
    --ease: cubic-bezier(0.16, 1, 0.3, 1);
    color-scheme: dark;
  }
  html { background: var(--bg-0); }
  body {
    margin: 0; background: var(--bg-0); color: var(--text);
    font-family: var(--font-sans); font-size: 1.0625rem; line-height: 1.6; font-weight: 400;
    -webkit-font-smoothing: antialiased;
    padding-left: max(16px, env(safe-area-inset-left, 0px));
    padding-right: max(16px, env(safe-area-inset-right, 0px));
    padding-block: env(safe-area-inset-top, 0px) calc(140px + env(safe-area-inset-bottom, 0px));
  }
  ::selection { background: var(--accent-dim); color: #fff; }
  :focus-visible { outline: 1px solid var(--accent); outline-offset: 4px; border-radius: 1px; }
  button { font: inherit; color: inherit; }
  [hidden] { display: none !important; }

  .wrap { max-width: 760px; margin: 0 auto; }
  .mono { font-family: var(--font-mono); font-size: 0.6875rem; letter-spacing: 0.18em; text-transform: uppercase; color: var(--dim); font-weight: 400; }

  .nav { display: flex; align-items: center; justify-content: space-between; gap: 16px; padding: 22px 0; border-bottom: 1px solid var(--line); }
  .brand { display: inline-flex; align-items: center; gap: 11px; font-size: 0.8125rem; letter-spacing: 0.1em; font-weight: 500; }
  .brand b { font-weight: 300; color: var(--muted); }
  .status { display: inline-flex; align-items: center; gap: 8px; white-space: nowrap; }
  .dot { width: 5px; height: 5px; border-radius: 50%; background: var(--accent); position: relative; flex: none; }
  .dot::after { content: ""; position: absolute; inset: -3px; border-radius: 50%; border: 1px solid var(--accent); opacity: 0; animation: breathe 4.5s var(--ease) infinite; }
  .status.down .dot { background: var(--bad); } .status.down .dot::after { display: none; }
  @keyframes breathe { 0%,100% { opacity: 0; transform: scale(.6);} 45% { opacity: .5; transform: scale(1);} }

  .title { padding: clamp(40px, 7vw, 84px) 0 clamp(28px, 4vw, 48px); }
  .title h1 { margin: 0 0 14px; font-size: clamp(2.4rem, 6vw, 4.2rem); line-height: .95; font-weight: 500; letter-spacing: -0.04em; text-wrap: balance; }
  .title h1 span { color: var(--muted); }
  .meta { display: flex; flex-wrap: wrap; gap: 6px 14px; }
  .meta span + span::before { content: "/"; margin-right: 14px; color: var(--dim); }

  .sec { margin-top: clamp(40px, 6vw, 72px); }
  .sec-head { display: flex; align-items: baseline; gap: 18px; margin-bottom: 20px; }
  .sec-head .idx { flex: none; }
  .sec-head h2 { margin: 0; font-size: clamp(1.35rem, 2.2vw, 1.75rem); font-weight: 500; letter-spacing: -0.02em; line-height: 1.3; }
  .sec-head::after { content: ""; flex: 1; height: 1px; background: var(--line); transform: translateY(-5px); }
  .sec-lede { margin: -8px 0 20px; color: var(--muted); max-width: 52ch; font-size: 0.9375rem; }

  details.card { border: 1px solid var(--line); background: var(--bg-0); transition: border-color 480ms var(--ease); }
  details.card[open] { border-color: var(--line-2); }
  details.card summary {
    list-style: none; cursor: pointer; display: grid; grid-template-columns: 1fr auto auto; align-items: center; gap: 16px;
    padding: clamp(18px, 2.4vw, 26px) clamp(18px, 2.6vw, 30px);
  }
  details.card summary::-webkit-details-marker { display: none; }
  details.card summary h3 { margin: 0 0 4px; font-size: clamp(1.1rem, 1.5vw, 1.3rem); font-weight: 500; letter-spacing: -0.02em; line-height: 1.3; }
  details.card summary p { margin: 0; color: var(--muted); font-size: 0.9375rem; max-width: 46ch; }
  .count { color: var(--dim); white-space: nowrap; }
  .chev { color: var(--accent); transition: transform 420ms var(--ease); font-size: 0.875rem; }
  details.card[open] .chev { transform: rotate(90deg); }
  .card-body { border-top: 1px solid var(--line); padding: 6px clamp(18px, 2.6vw, 30px) clamp(20px, 2.6vw, 30px); }

  .rows { margin: 0; padding: 0; list-style: none; }
  .row { display: grid; grid-template-columns: 1fr auto; align-items: center; gap: 16px; padding: 14px 0; border-bottom: 1px solid var(--line); min-width: 0; }
  .row:last-child { border-bottom: 0; }
  .row .name { margin: 0; font-size: 0.9375rem; min-width: 0; overflow-wrap: anywhere; }
  .row .sub { display: block; margin-top: 2px; }
  .row .sub.path { text-transform: none; letter-spacing: 0.04em; font-size: 0.75rem; }
  .empty { color: var(--muted); font-size: 0.9375rem; padding: 14px 0; margin: 0; }
  .trash {
    display: inline-flex; align-items: center; justify-content: center; width: 44px; height: 44px; margin-right: -12px;
    background: transparent; border: 0; color: var(--dim); cursor: pointer; transition: color 320ms var(--ease);
  }
  .trash:hover { color: var(--accent); }
  .trash svg { width: 16px; height: 16px; display: block; }

  .btn {
    display: inline-flex; align-items: center; gap: 12px; padding: 14px 24px; border: 1px solid var(--line-2); border-radius: 0;
    background: transparent; color: var(--text); font-size: 0.9375rem; cursor: pointer;
    transition: border-color 480ms var(--ease), background 480ms var(--ease);
  }
  .btn:hover:not(:disabled) { border-color: var(--accent); background: var(--accent-wash); }
  .btn:disabled { opacity: .5; cursor: not-allowed; }
  .btn .arw { color: var(--accent); }
  .btn.full { width: 100%; justify-content: center; }
  .btn.save { padding-block: 18px; font-size: 1.05rem; font-weight: 500; letter-spacing: -0.01em; }
  .chips { display: flex; flex-wrap: wrap; gap: 8px; }
  .chip {
    padding: 9px 14px; border: 1px solid var(--line-2); border-radius: 0; background: transparent; color: var(--muted); cursor: pointer;
    transition: border-color 420ms var(--ease), color 420ms var(--ease), background 420ms var(--ease);
  }
  .chip:hover { border-color: var(--accent-dim); color: var(--text); }
  .chip[aria-pressed="true"] { border-color: var(--accent); color: var(--text); background: var(--accent-tint); }
  .mode-note { color: var(--muted); font-size: 0.9375rem; margin: 12px 0 0; max-width: 52ch; }

  .setting { display: grid; grid-template-columns: 1fr auto; align-items: center; gap: 16px; padding: 16px 0; border-bottom: 1px solid var(--line); }
  .setting:last-of-type { border-bottom: 0; }
  .setting .lbl { font-size: 0.9375rem; }
  .setting .lbl small { display: block; color: var(--muted); font-size: 0.875rem; }
  .sub-head { display: flex; align-items: baseline; gap: 18px; margin: 28px 0 4px; }
  .sub-head::after { content: ""; flex: 1; height: 1px; background: var(--line); transform: translateY(-3px); }

  .drop { margin-top: 18px; display: grid; }
  .drop > * { grid-area: 1 / 1; }
  .drop .opener { transition: opacity 320ms var(--ease), transform 420ms var(--ease); }
  .drop.open .opener { opacity: 0; transform: translateY(-4px); pointer-events: none; }
  .panel {
    display: grid; grid-template-rows: 0fr; opacity: 0; pointer-events: none;
    border: 1px solid var(--line-2); background: var(--bg-1);
    transition: grid-template-rows 620ms var(--ease), opacity 420ms var(--ease);
  }
  .drop.open .panel { grid-template-rows: 1fr; opacity: 1; pointer-events: auto; }
  .panel > div { min-height: 0; overflow: hidden; }
  .panel-head { display: flex; align-items: center; justify-content: space-between; gap: 12px; padding: 0 0 0 18px; border-bottom: 1px solid var(--line); min-height: 52px; }
  .panel-head .x { width: 52px; height: 52px; background: none; border: 0; border-left: 1px solid var(--line); color: var(--dim); font-size: 1.15rem; cursor: pointer; transition: color 320ms var(--ease); }
  .panel-head .x:hover { color: var(--text); }
  .panel-main { padding: 6px 18px 18px; }
  .panel .rows { max-height: 46vh; overflow-y: auto; }
  .panel .rows .row { padding: 10px 0; }
  .panel label.opt { display: flex; align-items: center; gap: 14px; cursor: pointer; min-width: 0; }
  .panel input[type=checkbox] { width: 16px; height: 16px; margin: 0; accent-color: var(--accent); flex: none; }
  .panel .search { margin: 12px 0 6px; }
  .panel .group { display: flex; align-items: baseline; gap: 14px; padding: 16px 0 4px; }
  .panel .group::after { content: ""; flex: 1; height: 1px; background: var(--line); transform: translateY(-3px); }
  .panel .group .n { color: var(--dim); }
  .panel .btn.full { margin-top: 14px; }

  .field { display: flex; flex-direction: column; gap: 9px; margin: 18px 0 0; }
  .field input {
    box-sizing: border-box; width: 100%; background: var(--bg-1); border: 1px solid var(--line); color: var(--text);
    padding: 13px 15px; font: inherit; font-size: 0.9375rem; border-radius: 0; transition: border-color 420ms var(--ease), background 420ms var(--ease);
  }
  .field input:focus { border-color: var(--accent); background: var(--bg-2); outline: none; }
  .field .lab { display: flex; align-items: center; gap: 10px; }
  .field .hint { color: var(--dim); font-size: 0.8125rem; }
  .help { width: 18px; height: 18px; border-radius: 50%; border: 1px solid var(--line-2); background: none; color: var(--dim); font: 0.6875rem/1 var(--font-mono); cursor: pointer; display: inline-grid; place-items: center; padding: 0; transition: color 320ms var(--ease), border-color 320ms var(--ease); }
  .help:hover, .help[aria-expanded="true"] { color: var(--accent); border-color: var(--accent); }
  .tip { display: grid; grid-template-rows: 0fr; transition: grid-template-rows 420ms var(--ease); }
  .tip.open { grid-template-rows: 1fr; }
  .tip > p { min-height: 0; overflow: hidden; margin: 0; color: var(--muted); font-size: 0.875rem; max-width: 56ch; }
  .tip.open > p { padding-bottom: 4px; }
  .two { display: grid; grid-template-columns: 1fr 1fr; gap: 0 18px; }
  @media (max-width: 560px) { .two { grid-template-columns: 1fr; } details.card summary { grid-template-columns: 1fr auto; } .count { display: none; } }

  .badge { display: inline-flex; align-items: center; gap: 7px; color: var(--dim); }
  .badge i { width: 5px; height: 5px; flex: none; border-radius: 50%; border: 1px solid currentColor; box-sizing: border-box; font-style: normal; }

  .savebar { margin-top: clamp(40px, 6vw, 72px); }
  .savebar .foot { display: flex; justify-content: space-between; gap: 12px; flex-wrap: wrap; margin-top: 14px; }
  .linkish { background: none; border: 0; padding: 0; color: var(--dim); cursor: pointer; }
  .linkish:hover { color: var(--text); }

  .toast {
    position: fixed; left: 50%; bottom: calc(24px + env(safe-area-inset-bottom, 0px)); transform: translate(-50%, 16px);
    width: min(640px, calc(100% - 2 * max(16px, env(safe-area-inset-left, 0px))));
    background: rgba(8,9,11,0.94); border: 1px solid var(--line-2); color: var(--text);
    -webkit-backdrop-filter: blur(14px); backdrop-filter: blur(14px);
    opacity: 0; pointer-events: none; transition: opacity 420ms var(--ease), transform 620ms var(--ease);
  }
  .toast.show { opacity: 1; transform: translate(-50%, 0); pointer-events: auto; }
  .toast .inner { display: grid; grid-template-columns: auto 1fr auto; gap: 14px; align-items: center; padding: 14px 16px 16px 18px; }
  .toast .inner .badge { white-space: nowrap; }
  .toast .msg { margin: 0; font-size: 0.9375rem; min-width: 0; }
  .toast .msg small { display: block; color: var(--muted); font-size: 0.8125rem; }
  .toast .close { background: none; border: 0; color: var(--dim); font-size: 1.05rem; cursor: pointer; padding: 4px 6px; }
  .toast .close:hover { color: var(--text); }
  .toast .bar { height: 1px; background: var(--line); position: relative; }
  .toast .bar i { position: absolute; left: 0; top: 0; bottom: 0; width: 100%; background: var(--accent); transform-origin: left; }
  .toast.show.timed .bar i { animation: drain 5s linear forwards; }
  .toast.ok .badge { color: var(--ok); } .toast.ok .badge i { background: currentColor; } .toast.ok .bar i { background: var(--ok); }
  .toast.err .badge { color: var(--bad); } .toast.err .bar i { background: var(--bad); }
  .toast.err .badge i { transform: rotate(45deg); border-radius: 0; border: 0; background: currentColor; }
  .toast.warn .badge { color: var(--warn); } .toast.warn .bar i { background: var(--warn); transform: scaleX(1); }
  .toast.warn .badge i { border-radius: 0; border: 0; background: currentColor; clip-path: polygon(50% 0, 100% 100%, 0 100%); width: 7px; height: 6px; }
  @keyframes drain { from { transform: scaleX(1);} to { transform: scaleX(0);} }

  @media (prefers-reduced-motion: reduce) {
    .dot::after { animation: none; opacity: .4; transform: scale(1); }
    .toast, .chev, .btn, .chip, .trash, .panel, .drop .opener, .tip { transition: none; }
  }
</style>
</head>
<body>
<div class="wrap">
  <nav class="nav" aria-label="Homeport">
    <span class="brand">HOMEPORT<b>&nbsp;·&nbsp;POLICY</b></span>
    <span class="status mono" id="bridge-status"><span class="dot" aria-hidden="true"></span><span id="bridge-text">Loading</span></span>
  </nav>

  <header class="title">
    <h1>Settings<br><span>What a model may see.</span></h1>
    <div class="meta mono">
      <span id="host"></span><span>policy.json</span><span>applied within 2 s</span><span>no restart</span>
    </div>
  </header>

  <section class="sec" aria-labelledby="h-notes">
    <div class="sec-head"><span class="idx mono">01</span><h2 id="h-notes">Notes</h2></div>
    <p class="sec-lede">Folders a model never sees. Everything else in Notes stays readable and writable.</p>
    <details class="card" open>
      <summary>
        <div>
          <h3>Hidden folders</h3>
          <p>Left out of every listing and search. Reads and writes answer "not found".</p>
        </div>
        <span class="count mono" id="notes-count"></span>
        <span class="chev" aria-hidden="true">→</span>
      </summary>
      <div class="card-body">
        <ul class="rows" id="folder-rows"></ul>
        <div class="drop" id="folder-drop">
          <button class="btn full opener" type="button" id="add-folder" aria-expanded="false" aria-controls="folder-panel">Add folder <span class="arw" aria-hidden="true">→</span></button>
          <div class="panel" id="folder-panel" role="region" aria-label="Choose folders to hide">
            <div>
              <div class="panel-head">
                <span class="mono">Folders on this Mac</span>
                <button class="x" type="button" data-close="folder" aria-label="Close">×</button>
              </div>
              <div class="panel-main">
                <div class="field search"><input id="folder-search" type="search" autocomplete="off" aria-label="Filter folders"></div>
                <ul class="rows" id="folder-options"></ul>
                <button class="btn full" type="button" id="folder-confirm">Hide selected <span class="arw" aria-hidden="true">→</span></button>
              </div>
            </div>
          </div>
        </div>
      </div>
    </details>
  </section>

  <section class="sec" aria-labelledby="h-messages">
    <div class="sec-head"><span class="idx mono">02</span><h2 id="h-messages">Messages</h2></div>
    <p class="sec-lede">How much of a conversation comes back when a model asks, and who is the exception.</p>
    <details class="card" open>
      <summary>
        <div>
          <h3>Read mode</h3>
          <p>Heartbeat is the default: who wrote and when, never what.</p>
        </div>
        <span class="count mono" id="mode-count"></span>
        <span class="chev" aria-hidden="true">→</span>
      </summary>
      <div class="card-body">
        <div class="setting">
          <div class="lbl">Mode</div>
          <div class="chips mono" role="group" aria-label="Read mode" id="mode-chips">
            <button class="chip" type="button" data-mode="heartbeat" aria-pressed="true">Heartbeat</button>
            <button class="chip" type="button" data-mode="full" aria-pressed="false">Full</button>
            <button class="chip" type="button" data-mode="off" aria-pressed="false">Off</button>
          </div>
        </div>
        <p class="mode-note" id="mode-note"></p>
        <div class="sub-head"><span class="mono">Read in full</span></div>
        <ul class="rows" id="handle-rows"></ul>
        <div class="drop" id="contact-drop">
          <button class="btn full opener" type="button" id="add-contact" aria-expanded="false" aria-controls="contact-panel">Add contact <span class="arw" aria-hidden="true">→</span></button>
          <div class="panel" id="contact-panel" role="region" aria-label="Choose contacts to read in full">
            <div>
              <div class="panel-head">
                <span class="mono">Contacts and recent conversations</span>
                <button class="x" type="button" data-close="contact" aria-label="Close">×</button>
              </div>
              <div class="panel-main">
                <div class="field search"><input id="contact-search" type="search" autocomplete="off" aria-label="Filter by name or number"></div>
                <ul class="rows" id="contact-options"></ul>
                <button class="btn full" type="button" id="contact-confirm">Allow selected <span class="arw" aria-hidden="true">→</span></button>
              </div>
            </div>
          </div>
        </div>
      </div>
    </details>
  </section>

  <section class="sec" aria-labelledby="h-local">
    <div class="sec-head"><span class="idx mono">03</span><h2 id="h-local">Local model</h2></div>
    <p class="sec-lede">A model on your own hardware can be trusted with what remote callers never see.</p>
    <details class="card">
      <summary>
        <div>
          <h3>Route private reads locally</h3>
          <p>Settings are saved now; routing arrives in a later release.</p>
        </div>
        <span class="badge mono"><i aria-hidden="true"></i>Not wired yet</span>
        <span class="chev" aria-hidden="true">→</span>
      </summary>
      <div class="card-body">
        <div class="setting">
          <div class="lbl">Hidden Notes folders<small>Readable by the local model</small></div>
          <div class="chips mono" role="group" aria-label="Local reads of hidden Notes folders" data-local="notes">
            <button class="chip" type="button" data-on="true" aria-pressed="false">On</button>
            <button class="chip" type="button" data-on="false" aria-pressed="true">Off</button>
          </div>
        </div>
        <div class="setting">
          <div class="lbl">Messages<small>Full text to the local model, heartbeat to everyone else</small></div>
          <div class="chips mono" role="group" aria-label="Local reads of Messages" data-local="messages">
            <button class="chip" type="button" data-on="true" aria-pressed="false">On</button>
            <button class="chip" type="button" data-on="false" aria-pressed="true">Off</button>
          </div>
        </div>
        <div class="field">
          <div class="lab">
            <label class="mono" for="local-url">Endpoint</label>
            <button class="help" type="button" aria-expanded="false" aria-controls="tip-url" aria-label="What is the endpoint">?</button>
          </div>
          <div class="tip" id="tip-url"><p>The base URL of an OpenAI-compatible server you run yourself, such as Ollama, LM Studio or vLLM, on this Mac or another machine on your tailnet. Homeport will send private reads there and nowhere else.</p></div>
          <input id="local-url" type="url" inputmode="url" autocomplete="off" spellcheck="false">
        </div>
        <div class="two">
          <div class="field">
            <div class="lab">
              <label class="mono" for="local-header">Header</label>
              <button class="help" type="button" aria-expanded="false" aria-controls="tip-header" aria-label="What is the header for">?</button>
            </div>
            <div class="tip" id="tip-header"><p>Optional. Some proxies in front of a local model want a named header on every request, such as an organisation or project id. Leave both empty if yours does not.</p></div>
            <input id="local-header" type="text" autocomplete="off" spellcheck="false">
          </div>
          <div class="field">
            <div class="lab"><label class="mono" for="local-header-value">Value</label></div>
            <div class="tip" aria-hidden="true"><p></p></div>
            <input id="local-header-value" type="text" autocomplete="off" spellcheck="false">
          </div>
        </div>
        <div class="field">
          <div class="lab">
            <label class="mono" for="local-token">Bearer token</label>
            <button class="help" type="button" aria-expanded="false" aria-controls="tip-token" aria-label="Where the token is kept">?</button>
          </div>
          <div class="tip" id="tip-token"><p>The API key your local server expects, if it has one. It is stored in the macOS keychain under the Homeport identity and never written to policy.json, so it does not travel with the file.</p></div>
          <input id="local-token" type="password" autocomplete="off">
          <span class="hint" id="token-hint"></span>
        </div>
      </div>
    </details>
  </section>

  <div class="savebar">
    <button class="btn full save" type="button" id="save" disabled>Save changes <span class="arw" aria-hidden="true">→</span></button>
    <div class="foot mono">
      <span id="dirty-note">Nothing to save</span>
      <button class="linkish mono" type="button" id="reload">Reload from the Mac</button>
    </div>
  </div>
</div>

<div class="toast" id="toast" role="status" aria-live="polite">
  <div class="inner">
    <span class="badge mono"><i aria-hidden="true"></i><span id="toast-kind"></span></span>
    <p class="msg" id="toast-msg"></p>
    <button class="close" type="button" id="toast-close" aria-label="Dismiss">×</button>
  </div>
  <div class="bar"><i></i></div>
</div>

<script>
(function () {
  var $ = function (id) { return document.getElementById(id); };
  var trash = '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.25" aria-hidden="true"><path d="M2.5 4h11M6 4V2.5h4V4M3.75 4l.75 9.5h7l.75-9.5M6.5 7v4M9.5 7v4"/></svg>';
  var notes = {heartbeat: 'Who wrote, when, and from which number or contact. Never the text or the pictures.',
               full: 'Every message in full, pictures too. Choose this deliberately.',
               off: 'Every read refuses.'};
  var folders = [], contacts = [], groups = [], recent = [];
  var state = {hidden: [], hiddenLocal: false, mode: 'heartbeat', handles: [], messagesLocal: false,
               local: {endpoint: '', headerName: '', headerValue: ''}};
  var saved = JSON.stringify(state), tokenSet = false, removeToken = false;
  $('host').textContent = location.host;

  function esc(s) { return String(s).replace(/[&<>"]/g, function (c) { return {'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]; }); }
  function digits(s) { return String(s).replace(/\D/g, ''); }
  function nameFor(handle) {
    var c = contacts.filter(function (x) { return x.handle === handle; })[0];
    return c ? c.name : handle;
  }
  function folderFor(path) {
    return folders.filter(function (f) { return f.path === path || f.id === path; })[0]
        || folders.filter(function (f) { return f.name === path; })[0]
        || {name: path.split('/').pop(), path: path};
  }

  function renderFolders() {
    var ul = $('folder-rows');
    if (!state.hidden.length) ul.innerHTML = '<li><p class="empty">No folders are hidden. Every folder is visible to a model.</p></li>';
    else ul.innerHTML = state.hidden.map(function (p) {
      var f = folderFor(p);
      var sub = (f.path && f.path !== f.name) ? '<span class="sub path mono">' + esc(f.path) + '</span>' : '';
      return '<li class="row"><p class="name">' + esc(f.name) + sub + '</p>' +
        '<button class="trash" type="button" data-remove-folder="' + esc(p) + '" aria-label="Remove ' + esc(f.name) + '">' + trash + '</button></li>';
    }).join('');
    $('notes-count').textContent = state.hidden.length + (state.hidden.length === 1 ? ' folder' : ' folders');
  }
  function renderHandles() {
    var ul = $('handle-rows');
    if (!state.handles.length) ul.innerHTML = '<li><p class="empty">Nobody yet. Everyone is read as a heartbeat.</p></li>';
    else ul.innerHTML = state.handles.map(function (h) {
      var name = nameFor(h);
      return '<li class="row"><p class="name">' + esc(name) + (name !== h ? '<span class="sub path mono">' + esc(h) + '</span>' : '') + '</p>' +
        '<button class="trash" type="button" data-remove-handle="' + esc(h) + '" aria-label="Remove ' + esc(name) + '">' + trash + '</button></li>';
    }).join('');
  }
  function renderMode() {
    Array.prototype.forEach.call($('mode-chips').children, function (b) { b.setAttribute('aria-pressed', String(b.dataset.mode === state.mode)); });
    $('mode-note').textContent = notes[state.mode];
    $('mode-count').textContent = state.mode.charAt(0).toUpperCase() + state.mode.slice(1);
  }
  function renderLocal() {
    document.querySelectorAll('[data-local]').forEach(function (g) {
      var on = g.dataset.local === 'notes' ? state.hiddenLocal : state.messagesLocal;
      Array.prototype.forEach.call(g.children, function (b) { b.setAttribute('aria-pressed', String((b.dataset.on === 'true') === on)); });
    });
    $('token-hint').textContent = removeToken ? 'The token will be removed when you save.'
      : tokenSet ? 'A token is in the keychain. Enter a new one to replace it, or remove it.' : 'No token stored.';
    var hint = $('token-hint');
    if (tokenSet && !removeToken) {
      hint.innerHTML = esc(hint.textContent) + ' <button class="linkish" type="button" id="remove-token" style="font:inherit;color:var(--accent)">Remove it</button>';
      $('remove-token').onclick = function () { removeToken = true; $('local-token').value = ''; renderAll(); };
    }
  }
  function readFields() {
    state.local = {endpoint: $('local-url').value.trim(), headerName: $('local-header').value.trim(), headerValue: $('local-header-value').value};
  }
  function dirtyNow() { return JSON.stringify(state) !== saved || !!$('local-token').value || removeToken; }
  var wasDirty = false, warnDismissed = false;
  function dirty() {
    readFields();
    var d = dirtyNow();
    $('save').disabled = !d;
    $('dirty-note').textContent = d ? 'Unsaved changes' : 'Nothing to save';
    if (d && !wasDirty) warnDismissed = false;
    wasDirty = d;
    var t = $('toast');
    if (!d && t.classList.contains('warn')) t.classList.remove('show');
    if (d && !t.classList.contains('show')) unsavedToast();
  }
  function renderAll() { renderFolders(); renderHandles(); renderMode(); renderLocal(); dirty(); }

  function matches(o, q) {
    if (!q) return true;
    var d = digits(q);
    if (d.length >= 3 && digits(o.handle || o.path || '').indexOf(d) > -1) return true;
    return ((o.name || '') + ' ' + (o.path || o.handle || '')).toLowerCase().indexOf(q.toLowerCase()) > -1;
  }
  function optionRow(o, taken) {
    var key = o.path || o.handle;
    var sub = o.path ? ((o.noteCount == null ? '' : o.noteCount + ' notes') + (o.path !== o.name ? (o.noteCount == null ? '' : ' · ') + o.path : ''))
                     : (o.name === o.handle ? '' : o.handle);
    return '<li class="row"><label class="opt"><input type="checkbox" value="' + esc(key) + '"' + (taken(key) ? ' checked disabled' : '') + '>' +
      '<span class="name">' + esc(o.name) + (sub ? '<span class="sub path mono">' + esc(sub) + '</span>' : '') + '</span></label></li>';
  }
  function folderOptions(q) {
    var rows = folders.filter(function (f) { return matches(f, q); });
    $('folder-options').innerHTML = rows.length ? rows.map(function (f) { return optionRow(f, function (k) { return f.hidden || state.hidden.indexOf(k) > -1; }); }).join('')
      : '<li><p class="empty">' + (folders.length ? 'Nothing matches.' : 'Notes is not answering right now. Type a folder name or path below the list instead.') + '</p></li>';
  }
  function contactOptions(q) {
    var taken = function (k) { return state.handles.indexOf(k) > -1; };
    var rows = contacts.filter(function (c) { return matches(c, q); });
    var loose = recent.map(function (h) { return {name: h, handle: h}; }).filter(function (c) { return matches(c, q); });
    if (!rows.length && !loose.length) { $('contact-options').innerHTML = '<li><p class="empty">Nothing matches.</p></li>'; return; }
    var names = groups.slice();
    rows.forEach(function (o) { (o.groups || []).forEach(function (g) { if (names.indexOf(g) < 0) names.push(g); }); });
    var html = '';
    names.forEach(function (g) {
      var members = rows.filter(function (o) { return (o.groups || []).indexOf(g) > -1; });
      if (!members.length) return;
      html += '<li class="group mono"><span>' + esc(g) + '</span><span class="n">' + members.length + '</span></li>' + members.map(function (o) { return optionRow(o, taken); }).join('');
    });
    var ungrouped = rows.filter(function (o) { return !(o.groups || []).length; });
    if (ungrouped.length) html += '<li class="group mono"><span>Not in a group</span><span class="n">' + ungrouped.length + '</span></li>' + ungrouped.map(function (o) { return optionRow(o, taken); }).join('');
    if (loose.length) html += '<li class="group mono"><span>Recent conversations</span><span class="n">' + loose.length + '</span></li>' + loose.map(function (o) { return optionRow(o, taken); }).join('');
    $('contact-options').innerHTML = html;
  }
  var drops = {
    folder: {drop: 'folder-drop', opener: 'add-folder', search: 'folder-search', draw: folderOptions},
    contact: {drop: 'contact-drop', opener: 'add-contact', search: 'contact-search', draw: contactOptions}
  };
  function open(which) {
    Object.keys(drops).forEach(function (k) { if (k !== which) close(k); });
    var d = drops[which];
    $(d.search).value = ''; d.draw('');
    $(d.search).oninput = function () { d.draw(this.value); };
    $(d.drop).classList.add('open'); $(d.opener).setAttribute('aria-expanded', 'true');
    setTimeout(function () { $(d.search).focus({preventScroll: true}); }, 250);
  }
  function close(which) {
    var d = drops[which];
    $(d.drop).classList.remove('open'); $(d.opener).setAttribute('aria-expanded', 'false');
  }

  var toastTimer;
  function showToast(kind, title, msg, sub, timed) {
    var t = $('toast');
    t.classList.remove('show', 'ok', 'err', 'warn', 'timed');
    t.classList.add(kind); if (timed) t.classList.add('timed');
    $('toast-kind').textContent = title;
    $('toast-msg').innerHTML = esc(msg) + (sub ? '<small>' + esc(sub) + '</small>' : '');
    void t.offsetWidth; t.classList.add('show');
    clearTimeout(toastTimer);
    if (timed) toastTimer = setTimeout(function () { t.classList.remove('show'); unsavedToast(); }, 5000);
  }
  function unsavedToast() {
    if (!dirtyNow() || warnDismissed) return;
    showToast('warn', 'Unsaved', 'You have changes that are not saved yet.', 'Save at the bottom of the page, or reload to discard them.', false);
  }
  $('toast-close').onclick = function () {
    clearTimeout(toastTimer);
    if ($('toast').classList.contains('warn')) warnDismissed = true;
    $('toast').classList.remove('show');
  };

  function request(path, body) {
    return fetch(path, body ? {method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify(body)} : {})
      .then(function (r) { return r.json().then(function (j) { if (!r.ok) throw new Error(j.error || ('HTTP ' + r.status)); return j; }); });
  }
  function load() {
    return request('/admin/api/state').then(function (s) {
      folders = s.folders || []; contacts = s.contacts || []; groups = s.groups || []; recent = s.recent || [];
      tokenSet = !!s.tokenSet; removeToken = false;
      var p = s.policy || {};
      state = {hidden: p.hiddenNoteFolders || [], hiddenLocal: !!p.hiddenLocal, mode: p.messagesMode || 'heartbeat',
               handles: p.fullReadHandles || [], messagesLocal: !!p.messagesLocal,
               local: {endpoint: (p.localModel || {}).endpoint || '', headerName: (p.localModel || {}).headerName || '', headerValue: (p.localModel || {}).headerValue || ''}};
      $('local-url').value = state.local.endpoint; $('local-header').value = state.local.headerName; $('local-header-value').value = state.local.headerValue; $('local-token').value = '';
      saved = JSON.stringify(state);
      $('bridge-status').classList.remove('down'); $('bridge-text').textContent = 'Bridge online';
      if (s.foldersUnavailable) showToast('err', 'Notes', 'Notes is not answering right now.', 'Hidden folders are shown from the policy file; the picker will fill in once Notes responds.', true);
      renderAll();
    }).catch(function (e) {
      $('bridge-status').classList.add('down'); $('bridge-text').textContent = 'Not loaded';
      showToast('err', 'Not loaded', 'Could not read the policy from the Mac.', e.message, true);
    });
  }

  document.addEventListener('click', function (e) {
    var b = e.target.closest('button'); if (!b) return;
    if (b.dataset.removeFolder) { state.hidden = state.hidden.filter(function (p) { return p !== b.dataset.removeFolder; }); renderAll(); }
    if (b.dataset.removeHandle) { state.handles = state.handles.filter(function (h) { return h !== b.dataset.removeHandle; }); renderAll(); }
    if (b.dataset.mode) { state.mode = b.dataset.mode; renderAll(); }
    if (b.parentElement && b.parentElement.dataset.local) {
      if (b.parentElement.dataset.local === 'notes') state.hiddenLocal = b.dataset.on === 'true'; else state.messagesLocal = b.dataset.on === 'true';
      renderAll();
    }
    if (b.dataset.close) { close(b.dataset.close); $(drops[b.dataset.close].opener).focus({preventScroll: true}); }
    if (b.classList.contains('help')) {
      var on = b.getAttribute('aria-expanded') !== 'true';
      b.setAttribute('aria-expanded', String(on));
      $(b.getAttribute('aria-controls')).classList.toggle('open', on);
    }
  });
  ['local-url', 'local-header', 'local-header-value', 'local-token'].forEach(function (id) { $(id).addEventListener('input', dirty); });
  $('add-folder').onclick = function () { open('folder'); };
  $('add-contact').onclick = function () { open('contact'); };
  $('folder-confirm').onclick = function () {
    document.querySelectorAll('#folder-options input:checked:not(:disabled)').forEach(function (i) { if (state.hidden.indexOf(i.value) < 0) state.hidden.push(i.value); });
    var typed = $('folder-search').value.trim();
    if (!folders.length && typed && state.hidden.indexOf(typed) < 0) state.hidden.push(typed);
    close('folder'); renderAll();
  };
  $('contact-confirm').onclick = function () {
    document.querySelectorAll('#contact-options input:checked:not(:disabled)').forEach(function (i) { if (state.handles.indexOf(i.value) < 0) state.handles.push(i.value); });
    close('contact'); renderAll();
  };
  $('reload').onclick = function () { load(); };
  $('save').onclick = function () {
    readFields();
    $('save').disabled = true;
    var token = $('local-token').value;
    var policy = {hiddenNoteFolders: state.hidden, hiddenLocal: state.hiddenLocal, messagesMode: state.mode,
                  fullReadHandles: state.handles, messagesLocal: state.messagesLocal, localModel: state.local};
    var tokenStep = (token || removeToken) ? request('/admin/api/token', {token: removeToken ? '' : token}) : Promise.resolve(null);
    request('/admin/api/policy', policy).then(function () { return tokenStep; }).then(function (t) {
      if (t) tokenSet = !!t.tokenSet;
      removeToken = false; $('local-token').value = '';
      saved = JSON.stringify(state); dirty();
      var parts = [state.hidden.length + ' hidden folder' + (state.hidden.length === 1 ? '' : 's'), state.mode + ' mode'];
      showToast('ok', 'Saved', 'Policy written.', parts.join(', ') + '. The bridge picks it up within two seconds.', true);
    }).catch(function (e) {
      dirty();
      showToast('err', 'Not saved', e.message, 'Nothing changed on the Mac.', true);
    });
  };
  load();
})();
</script>
</body>
</html>
"""#
}
