# Builds deftools.xyz/shield.html: the deftools page design around the same working Shield code as web/index.html.
# Usage: python web/build-deftools.py <path to base-tools/shield.html>
import sys, re, pathlib

src = (pathlib.Path(__file__).parent / "index.html").read_text(encoding="utf-8")
js = src[src.index("<script>") + len("<script>"):src.index("</script>")]

def sub(a, b):
    global js
    assert js.count(a) == 1, a[:80]
    js = js.replace(a, b)

# the pilot vault of the first version is not offered on deftools
sub('const VAULTS = { "0x2ab08a231389fd6c1cb368769ae5ba3f999209e4": "0xea7f8aa81de0e6eb798467fd6136c192080308f5" };', "const VAULTS = {};")
# hero and section buttons: connect, read the loan, then go to My protection
sub('  el("check").addEventListener("click", check);', '''  el("check").addEventListener("click", check);
  // Protect my loan: always shows the connected wallet's own protection, never an address typed earlier
  const goProtect = async (ev) => {
    if (st.goBusy) return;
    st.goBusy = true;
    const btn = ev && ev.currentTarget; if (btn) btn.classList.add("is-busy");
    try {
      if (!st.account) await connect();
      while (st.busy) await new Promise((res) => setTimeout(res, 200)); // let a read already running finish
      const me = st.account.toLowerCase();
      if (el("addr").value.trim().toLowerCase() !== me || !st.v2 || st.v2.user !== me) { el("addr").value = st.account; await check(); }
    } catch (e) { status("st-v2", esc(/rejected|denied/i.test(e.message || "") ? "Cancelled in the wallet." : e.message), true); }
    finally { st.goBusy = false; if (btn) btn.classList.remove("is-busy"); }
    const h = el("protect-title");
    const card = el("v2").hidden ? el("protectHint") : el("v2");
    card.classList.remove("press-flash"); void card.offsetWidth; card.classList.add("press-flash"); // the panel the press took you to flashes once
    h.scrollIntoView({ behavior: matchMedia("(prefers-reduced-motion: reduce)").matches ? "auto" : "smooth", block: "start" });
    h.focus({ preventScroll: true });
  };
  el("heroGo").addEventListener("click", goProtect);
  el("protectGo").addEventListener("click", goProtect);
  // the hint under My protection disappears once the panel shows
  new MutationObserver(() => { el("protectHint").hidden = !el("v2").hidden; }).observe(el("v2"), { attributes: true, attributeFilter: ["hidden"] });''')

page = r'''<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="description" content="Shield watches your Aave stock loan on Base and repays part of the debt from your own USDC reserve when prices fall. Run by a timer on Reactive Network. Your keys and your money stay yours.">
<title>Shield · your Aave stock loan, protected while the market sleeps</title>
<link rel="canonical" href="https://deftools.xyz/shield.html">
<meta property="og:type" content="website">
<meta property="og:site_name" content="deftools">
<meta property="og:url" content="https://deftools.xyz/shield.html">
<meta property="og:title" content="Shield · your Aave stock loan, protected while the market sleeps">
<meta property="og:description" content="Shield watches your Aave stock loan on Base and repays part of the debt from your own USDC reserve when prices fall. Run by a timer on Reactive Network. Your keys and your money stay yours.">
<meta property="og:image" content="https://deftools.xyz/og-shield-v1.png">
<meta property="og:image:width" content="1200">
<meta property="og:image:height" content="630">
<meta name="twitter:card" content="summary_large_image">
<meta name="twitter:site" content="@Def7771">
<meta name="twitter:creator" content="@Def7771">
<meta name="twitter:title" content="Shield · your Aave stock loan, protected while the market sleeps">
<meta name="twitter:image" content="https://deftools.xyz/og-shield-v1.png">
<link rel="icon" type="image/svg+xml" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 32 32'%3E%3Crect width='32' height='32' rx='7' fill='%233b6eff'/%3E%3C/svg%3E">
<meta name="theme-color" content="#0b0d15">
<style>
:root {
  color-scheme: dark;
  --bg: #0b0d15; --card: #151a26; --tile: #101521; --line: #343d53;
  --edge: #7583a1; --text: #f0f3fc; --dim: #b4bed3; --focus: #b3d4ff;
  --blue: #709dff; --violet: #ae96ff; --amber: #f0b03a; --green: #2fbf71;
  --blue-text: #a9c5ff; --violet-text: #d2c4ff; --amber-text: #ffce76;
  --green-text: #7fe6ac; --bad: #ffabab;
  --blue-bg: #17294c; --violet-bg: #30234e; --amber-bg: #352919; --green-bg: #152b23;
  --hero-blue: #203965; --hero-violet: #48286f;
}
@media (prefers-color-scheme: light) {
  :root {
    color-scheme: light;
    --bg: #f3f5fc; --card: #fff; --tile: #f5f7fe; --line: #d2daed;
    --edge: #656f85; --text: #18223a; --dim: #4a566e; --focus: #1242a4;
    --blue-text: #214b9e; --violet-text: #523297; --amber-text: #714300;
    --green-text: #185637; --bad: #982626;
    --blue-bg: #e7efff; --violet-bg: #efe8ff; --amber-bg: #fff1d5; --green-bg: #e0f4e9;
    --hero-blue: #d2e4ff; --hero-violet: #ead8ff;
  }
}
*, *::before, *::after { box-sizing: border-box; }
[hidden] { display: none !important; }
body { margin: 0; background: var(--bg); color: var(--text); font: 1rem/1.5 system-ui, sans-serif; overflow-wrap: anywhere; }
h1, h2, h3, p, ol, ul { margin: 0; }
h1, h2, h3 { line-height: 1.18; }
h1 { max-width: 18ch; font-size: clamp(2.2rem, 6vw, 4rem); letter-spacing: -.05em; }
h2 { margin-bottom: .4rem; font-size: clamp(1.65rem, 4vw, 2.2rem); letter-spacing: -.035em; }
h3 { font-size: 1rem; margin-bottom: .3rem; }
ol, ul { padding: 0; list-style: none; }
a { color: var(--blue-text); text-underline-offset: .2em; }
button, input, select { font: inherit; color: inherit; }
button { cursor: pointer; min-height: 44px; padding: .5rem .85rem; border: 1px solid var(--edge); border-radius: 10px; background: var(--card); color: var(--text); font-weight: 700; line-height: 1.25; }
button:not(.ghost) { background: var(--blue); border-color: transparent; color: #070c16; }
button:disabled { opacity: .55; cursor: default; }
button.ghost:not(:disabled) { border-color: var(--blue); color: var(--blue-text); }
:focus-visible { outline: 3px solid var(--focus); outline-offset: 3px; }
input, select { min-height: 44px; min-width: 0; padding: .45rem .6rem; border: 1px solid var(--edge); border-radius: 9px; background: var(--tile); }
.wrap { width: min(1080px, calc(100% - 32px)); margin-inline: auto; }
.small { font-size: .875rem; }
.dim { color: var(--dim); }
.good { color: var(--green-text); } .bad { color: var(--bad); } .warn { color: var(--amber-text); }
.row { display: flex; flex-wrap: wrap; align-items: center; gap: .5rem .75rem; }
.blue { --tone: var(--blue-text); --tint: var(--blue-bg); --accent: var(--blue); }
.violet { --tone: var(--violet-text); --tint: var(--violet-bg); --accent: var(--violet); }
.amber { --tone: var(--amber-text); --tint: var(--amber-bg); --accent: var(--amber); }
.green { --tone: var(--green-text); --tint: var(--green-bg); --accent: var(--green); }
.top { border-bottom: 1px solid var(--line); }
.top-inner { display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: .5rem .85rem; padding-block: .7rem; }
.brand { display: flex; align-items: center; gap: .5rem; font-weight: 800; }
.brand .icon { color: var(--blue-text); }
.icon { width: 24px; height: 24px; flex: none; fill: none; stroke: currentColor; stroke-width: 1.8; stroke-linecap: round; stroke-linejoin: round; }
.pill { display: inline-flex; align-items: center; gap: .45rem; padding: .3rem .65rem; border: 1px solid var(--line); border-radius: 999px; background: var(--tint); color: var(--tone); font-size: .8125rem; font-weight: 750; }
.dot { display: inline-block; width: .55rem; height: .55rem; border-radius: 50%; background: var(--tone); }
main { padding-block: 1.5rem 3rem; }
main > section + section { margin-top: clamp(2rem, 6vw, 3.5rem); }
.panel { min-width: 0; border: 1px solid var(--line); border-radius: 16px; background: var(--card); }
.hero { padding: clamp(1.25rem, 5vw, 3rem); background: linear-gradient(120deg, var(--hero-blue), var(--hero-violet)); }
.hero-copy { max-width: 60ch; margin-block: 1rem 1.25rem; }
.hero-grid { display: grid; grid-template-columns: minmax(0, 1fr) 300px; align-items: center; gap: 1.5rem; }
.hero-art { width: 100%; height: auto; }
#v2info { margin-top: .75rem; }
.hero .go { min-height: 52px; padding-inline: 1.4rem; font-size: 1.05rem; }
.facts { display: flex; flex-wrap: wrap; gap: .5rem 1.25rem; margin-top: 1.25rem; padding-top: 1rem; border-top: 1px solid var(--edge); }
.facts li { display: flex; align-items: center; gap: .5rem; }
.facts .icon { color: var(--tone); }
.sub { color: var(--dim); margin-bottom: 1rem; }
.steps { display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)); padding: 1.25rem; }
.step { position: relative; min-width: 0; padding-right: 1.25rem; }
.step:last-child { padding-right: 0; }
.step.blue { --next: var(--violet); } .step.violet { --next: var(--green); }
.step:not(:last-child)::after { content: ""; position: absolute; top: 26px; left: 28px; right: -28px; height: 4px; background: linear-gradient(90deg, var(--accent), var(--next)); }
.badge-icon { position: relative; z-index: 1; display: grid; place-items: center; width: 56px; height: 56px; margin-bottom: .65rem; border-radius: 50%; background: var(--accent); color: #070c16; }
.card { padding: clamp(1rem, 3vw, 1.5rem); }
.card + .card { margin-top: 1rem; }
.card h2.in { font-size: 1.25rem; letter-spacing: -.02em; margin-bottom: .75rem; }
#addr { flex: 1 1 320px; font-family: ui-monospace, Consolas, monospace; font-size: .9rem; }
.status { margin-top: .65rem; font-size: .9rem; min-height: 1.2rem; }
.status.bad { color: var(--bad); } .status.good { color: var(--green-text); }
.big { display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)); gap: .55rem; }
.big > div { padding: .75rem; border: 1px solid var(--line); border-top: 3px solid var(--blue); border-radius: 10px; background: var(--tile); }
.big b { display: block; font-size: 1.5rem; font-variant-numeric: tabular-nums; }
.big span { display: block; color: var(--dim); font-size: .8125rem; }
.tbl { overflow-x: auto; margin-top: 1rem; }
table { width: 100%; border-collapse: collapse; font-size: .875rem; font-variant-numeric: tabular-nums; }
th, td { text-align: right; padding: .45rem .35rem; border-bottom: 1px solid var(--line); white-space: nowrap; }
th:first-child, td:first-child { text-align: left; }
th { color: var(--dim); font-size: .75rem; font-weight: 700; }
ol.notes { display: grid; gap: .9rem; margin-top: .5rem; padding-left: 1.4rem; list-style: decimal; }
ol.notes li::marker { color: var(--blue-text); font-weight: 800; }
ul.notes { display: grid; gap: .35rem; margin-top: .5rem; padding-left: 1.1rem; list-style: disc; }
details { margin-top: .75rem; border: 1px solid var(--line); border-radius: 12px; background: var(--tile); }
details summary { cursor: pointer; min-height: 44px; padding: .65rem .85rem; font-weight: 750; }
details[open] summary { border-bottom: 1px solid var(--line); }
details > :not(summary) { margin: .75rem .85rem; }
#v2 .row + .row { margin-top: .6rem; }
.site-footer { border-top: 1px solid var(--line); padding-block: 1rem 1.75rem; }
.site-footer nav { margin-bottom: .75rem; }
@media (max-width: 740px) {
  .steps { grid-template-columns: minmax(0, 1fr); }
  .step { display: grid; grid-template-columns: 56px minmax(0, 1fr); align-items: center; gap: .85rem; padding: 0 0 1rem; }
  .step:last-child { padding-bottom: 0; }
  .step .badge-icon { margin: 0; }
  .step:not(:last-child)::after { inset: 28px auto -28px 26px; width: 4px; height: auto; background: linear-gradient(180deg, var(--accent), var(--next)); }
  .big { grid-template-columns: repeat(2, minmax(0, 1fr)); }
  .hero-grid { grid-template-columns: minmax(0, 1fr); }
  .hero-art { display: none; }
}
</style>
<link rel="stylesheet" href="/press.css">
</head>
<body>
<svg width="0" height="0" aria-hidden="true" style="position:absolute" xmlns="http://www.w3.org/2000/svg">
  <symbol id="shield" viewBox="0 0 24 24"><path d="M12 2.5 21 6v5.7c0 4.2-3.6 7.9-9 10-5.4-2.1-9-5.8-9-10V6z"/><path d="m8.5 12 2.5 2.5 4.5-5"/></symbol>
  <symbol id="clock-icon" viewBox="0 0 24 24"><circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/></symbol>
  <symbol id="rule" viewBox="0 0 24 24"><path d="M4 6h10M4 12h16M4 18h7"/><circle cx="17" cy="6" r="2.5"/><circle cx="14" cy="18" r="2.5"/></symbol>
  <symbol id="paid" viewBox="0 0 24 24"><rect x="3" y="5" width="18" height="14" rx="3"/><path d="m8 12 3 3 5-6"/></symbol>
  <symbol id="key" viewBox="0 0 24 24"><circle cx="8" cy="9" r="4"/><path d="m11 12 8 8m-4-4 3-3m0 6 3-3"/></symbol>
  <symbol id="network" viewBox="0 0 24 24"><circle cx="12" cy="6" r="2.5"/><circle cx="5" cy="17" r="2.5"/><circle cx="19" cy="17" r="2.5"/><path d="m10.5 8-4 6.8m7-6.8 4 6.8M7.5 17h9"/></symbol>
  <symbol id="back" viewBox="0 0 24 24"><path d="M9 14 4 9l5-5"/><path d="M4 9h10a6 6 0 0 1 0 12h-3"/></symbol>
</svg>
<header class="top">
  <div class="wrap top-inner">
    <div class="brand"><a href="/" style="color:var(--dim);text-decoration:none;font-weight:500;margin-right:14px">&larr;&nbsp;deftools</a><svg class="icon" aria-hidden="true"><use href="#shield"/></svg>Shield</div>
    <div class="row">
      <span class="pill green"><span class="dot" aria-hidden="true"></span>Live on Base mainnet</span>
      <button id="connect" class="ghost" type="button">Connect wallet</button>
    </div>
  </div>
</header>
<main class="wrap">
  <section class="hero panel" aria-labelledby="hero-title">
    <div class="hero-grid"><div>
    <h1 id="hero-title">Your Aave stock loan, protected while the market sleeps.</h1>
    <p class="hero-copy">Shield watches your loan's health factor and repays part of the debt from your own USDC reserve when prices fall. A timer on Reactive Network runs the checks, so there is no bot, no server and no page to keep open. Your keys and your money stay yours.</p>
    <button id="heroGo" class="go" type="button">Protect my loan</button>
    </div>
    <svg class="hero-art" viewBox="0 0 300 260" aria-hidden="true">
      <defs><radialGradient id="glow"><stop offset="0" stop-color="#709dff" stop-opacity=".45"/><stop offset="1" stop-color="#709dff" stop-opacity="0"/></radialGradient></defs>
      <circle cx="150" cy="150" r="130" fill="url(#glow)"/>
      <path d="M30 170 A120 120 0 0 1 66 85" fill="none" stroke="#ff6b6b" stroke-width="18" stroke-linecap="round"/>
      <path d="M78 74 A120 120 0 0 1 170 51" fill="none" stroke="#f0b03a" stroke-width="18" stroke-linecap="round"/>
      <path d="M186 54 A120 120 0 0 1 270 170" fill="none" stroke="#2fbf71" stroke-width="18" stroke-linecap="round"/>
      <line x1="150" y1="170" x2="214" y2="88" stroke="currentColor" stroke-width="6" stroke-linecap="round" style="color:var(--text)"/>
      <circle cx="150" cy="170" r="9" fill="currentColor" style="color:var(--text)"/>
      <g transform="translate(108 150)"><path d="M42 4 78 18v24c0 18-15 33-36 42C21 75 6 60 6 42V18z" fill="#3b6eff" stroke="#a9c5ff" stroke-width="4" stroke-linejoin="round"/><path d="m27 44 11 11 20-23" fill="none" stroke="#fff" stroke-width="7" stroke-linecap="round" stroke-linejoin="round"/></g>
    </svg>
    </div>
    <ul class="facts small" role="list">
      <li class="blue"><svg class="icon" aria-hidden="true"><use href="#network"/></svg>No bot or server</li>
      <li class="green"><svg class="icon" aria-hidden="true"><use href="#key"/></svg>Your keys stay with you</li>
      <li class="violet"><svg class="icon" aria-hidden="true"><use href="#back"/></svg>Stop and take everything back any time</li>
    </ul>
  </section>

  <section aria-labelledby="how-title">
    <h2 id="how-title">How it works</h2>
    <ol class="steps panel" role="list">
      <li class="step blue"><span class="badge-icon"><svg class="icon" aria-hidden="true"><use href="#rule"/></svg></span><div><h3>1 Set your rule</h3><p class="dim small">Put in a USDC reserve and say when to repay: for example, when the health factor is under 1.70, bring it back to 2.20.</p></div></li>
      <li class="step violet"><span class="badge-icon"><svg class="icon" aria-hidden="true"><use href="#clock-icon"/></svg></span><div><h3>2 The timer wakes your vault</h3><p class="dim small">About every 15 minutes from Friday evening to Monday night, while Aave's stock prices stand still and the Base market keeps trading. Hourly the rest of the week.</p></div></li>
      <li class="step green"><span class="badge-icon"><svg class="icon" aria-hidden="true"><use href="#paid"/></svg></span><div><h3>3 The vault repays by itself</h3><p class="dim small">When the loan is in danger, it pays USDC to Aave from your reserve. Stop and take everything back at any time.</p></div></li>
    </ol>
  </section>

  <section aria-labelledby="check-title">
    <h2 id="check-title">Check any loan</h2>
    <p class="sub">Health factor now, what a 3–15% drop in stocks would do, and repaying by hand.</p>
    <div class="card panel">
      <div class="row">
        <input id="addr" placeholder="0x… any borrower address" spellcheck="false" autocomplete="off" aria-label="Borrower address">
        <button id="check" type="button">Check</button>
      </div>
      <div id="st-read" class="status" role="status" aria-live="polite"></div>
    </div>
    <div class="card panel" id="view" hidden>
      <div class="big">
        <div><b id="hf">–</b><span>Health factor in Aave now (liquidation below 1)</span></div>
        <div><b id="hfBase">–</b><span>Stress: lower of the Aave price and the 30-min Base pool price</span></div>
        <div><b id="debt">–</b><span>USDC debt</span></div>
      </div>
      <div class="tbl" tabindex="0" role="region" aria-label="Collateral">
        <table>
          <thead><tr><th>Collateral</th><th>Amount</th><th>Aave price</th><th>Aave price age</th><th>Base pool (30 min)</th><th>Gap</th><th>Alone may fall</th></tr></thead>
          <tbody id="rows"></tbody>
        </table>
      </div>
      <p class="small dim" id="cover" style="margin-top:.75rem"></p>
    </div>
    <div class="card panel" id="fix" hidden>
      <h2 class="in">Survive a gap</h2>
      <div class="row">
        <span>If every stock opens</span>
        <select id="gap" aria-label="Gap"><option value="300">3%</option><option value="500" selected>5%</option><option value="1000">10%</option><option value="1500">15%</option></select>
        <span>lower than the stress prices above:</span>
      </div>
      <div class="big" style="margin-top:.85rem">
        <div><b id="hfGap">–</b><span>Health factor after that gap</span></div>
        <div><b id="need">–</b><span>USDC to repay now to stay at 1.05 or above</span></div>
        <div><b id="hfAfter">–</b><span>Health factor after the gap, if you repay</span></div>
      </div>
      <p class="small warn" id="fixWarn" hidden></p>
      <div class="row" style="margin-top:.85rem">
        <button id="repay" disabled>Connect the borrower's wallet to repay</button>
        <span class="small dim" id="sigs">The USDC goes from your wallet straight to Aave.</span>
      </div>
      <div id="st-repay" class="status"></div>
    </div>
  </section>

  <section id="protect" aria-labelledby="protect-title">
    <h2 id="protect-title" tabindex="-1">My protection</h2>
    <div class="card panel" id="protectHint">
      <p class="dim">Connect your wallet: Shield reads your loan and shows how to switch protection on.</p>
      <div class="row" style="margin-top:.75rem"><button id="protectGo" type="button">Connect wallet</button></div>
    </div>
    <div class="card panel" id="v2" hidden>
@@V2@@
    </div>
    <div id="auto" hidden>@@AUTO@@</div>
  </section>
</main>
<footer class="site-footer"><div class="wrap">
  <nav class="row small" aria-label="Project links">
    <a href="https://github.com/araxis33/shield" target="_blank" rel="noopener">Code</a>
    <a href="https://basescan.org/address/0xdd3fe2ac438ec2ba4146cfb95d855c36298af11d" target="_blank" rel="noopener">Shield factory on Base</a>
    <a href="https://reactscan.net/address/0x70481f35b7b889188772439dea06724f596ccd89" target="_blank" rel="noopener">Timer hub on Reactive Network</a>
  </nav>
@@NOTES@@
  <p class="small dim" id="foot"></p>
</div></footer>
<script>@@JS@@</script>
<!-- Cloudflare Web Analytics: page views and performance metrics, no cookies --><script defer src='https://static.cloudflareinsights.com/beacon.min.js' data-cf-beacon='{"token": "d66a3ce27f4e4b47bb1eb31a0e5fa912"}'></script>
</body>
</html>
'''

def between(s, start, end):
    i = s.index(start); j = s.index(end, i)
    return s[i:j]

# the inside of the v2 card, the hidden pilot card's inside and the notes, as they are on the main page
v2 = between(src, '    <div id="v2new" hidden>', '  </section>\n\n  <section class="card" id="auto" hidden>')
v2 = v2.replace('<h2>Automatic protection</h2>', '')
auto = between(src, '    <ol class="notes" id="steps">', '  </section>\n\n  <section class="card small dim">')
auto = auto + '<p id="vaultLink"></p><p id="eventsLink"></p>' if 'id="vaultLink"' not in auto else auto
notes = between(src, '    <ul class="notes">', '  </section>\n  <p class="small dim" id="foot">')
notes = notes.replace('<ul class="notes">', '<ul class="notes small dim">')

out = page.replace("@@V2@@", v2).replace("@@AUTO@@", auto).replace("@@NOTES@@", notes).replace("@@JS@@", js)
# every element the code asks for exists exactly once
body = out[:out.index("<script>@@") if "<script>@@" in out else out.rindex("<script>")]
ids = re.findall(r'id="([^"]+)"', body)
dups = sorted({i for i in ids if ids.count(i) > 1})
used = set(re.findall(r'el\("([A-Za-z0-9-]+)"\)', js)) | {"vb%d" % n for n in range(1, 10)} | {"b%d" % n for n in range(1, 5)}
missing = sorted(i for i in used if i not in ids)
assert not dups and not missing, ("duplicate ids", dups, "missing ids", missing)
pathlib.Path(sys.argv[1]).write_text(out, encoding="utf-8")
print("written", sys.argv[1], len(out))
