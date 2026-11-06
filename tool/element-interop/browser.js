// A browser kept open. What arrives on the socket is the body of an async
// function, called with what is open, and its result goes back as JSON.
const { chromium } = require('playwright-core');
const net = require('net'), fs = require('fs');
const sock = process.argv[2];
(async () => {
  const browser = await chromium.launch({ headless: true, executablePath: process.env.CHROMIUM, args: ['--no-sandbox'], handleSIGTERM: false });
  process.on('SIGTERM', () => browser.close().finally(() => process.exit(0)));
  const state = { browser, pages: {}, log: {} };
  state.open = async (name) => {
    const ctx = await browser.newContext({ viewport: { width: 1280, height: 800 } });
    const page = await ctx.newPage(); state.pages[name] = page; state.log[name] = [];
    page.on('pageerror', e => state.log[name].push('pageerror ' + e.message));
    await page.goto(`http://127.0.0.1:${process.env.ELEMENT_PORT}/`);
    return page;
  };
  try { fs.unlinkSync(sock); } catch {}
  net.createServer({allowHalfOpen:true}, c => { let buf = ''; c.on('data', d => buf += d); c.on('end', async () => {
    try {
      const f = new (Object.getPrototypeOf(async function(){}).constructor)('s', buf);
      const r = await f(state);
      c.end(JSON.stringify({ ok: r === undefined ? null : r }));
    } catch (e) { c.end(JSON.stringify({ error: String(e && e.stack || e) })); }
  }); }).listen(sock);
  console.log('ready');
})();
