// Element Call in headless Chromium with fake camera and microphone, joined to
// a call as a given session. As a module: launchBrowser and joinCall. From the
// command line, joins and prints the RTP packets it sent and received as JSON
// lines, once a second, until it is stopped:
//
//   node element-call.mjs <setup> <user id> <device id> <access token> <room id>
//
// where <setup> is one of those in matrix.mjs.
import { chromium } from 'playwright-core';
import { pathToFileURL } from 'node:url';
import { setups } from './matrix.mjs';

export async function launchBrowser() {
  return chromium.launch({
    executablePath: process.env.CHROMIUM || chromium.executablePath(),
    headless: true,
    args: [
      '--use-fake-ui-for-media-stream',
      '--use-fake-device-for-media-stream',
      '--allow-loopback-in-peer-connection',
    ],
    handleSIGTERM: false,
    handleSIGINT: false,
  });
}

// Every peer connection the page opens, for getStats(): what actually flows,
// whatever Element Call shows.
function recordPeerConnections() {
  const Native = window.RTCPeerConnection;
  const peers = [];
  window.__meteorPeers = peers;
  window.RTCPeerConnection = class extends Native {
    constructor(...args) {
      super(...args);
      peers.push(this);
    }
  };
}

async function mediaStats(page) {
  return page.evaluate(async () => {
    const totals = { sent: { audio: 0, video: 0 }, received: { audio: 0, video: 0 }, videoFramesDecoded: 0 };
    for (const peer of window.__meteorPeers ?? []) {
      if (peer.connectionState === 'closed') continue;
      for (const report of (await peer.getStats()).values()) {
        if (report.type === 'outbound-rtp') totals.sent[report.kind] += report.packetsSent ?? 0;
        if (report.type === 'inbound-rtp') {
          totals.received[report.kind] += report.packetsReceived ?? 0;
          if (report.kind === 'video') totals.videoFramesDecoded += report.framesDecoded ?? 0;
        }
      }
    }
    return totals;
  });
}

/** Opens Element Call of `setup` as `session` and joins the call of `roomId`. */
export async function joinCall(browser, { setup, session, roomId }) {
  if (!setups[setup]) throw new Error(`unknown setup ${setup}`);
  const { mode, elementCall: origin } = setups[setup];
  const context = await browser.newContext({ permissions: ['microphone', 'camera'] });
  await context.grantPermissions(['microphone', 'camera'], { origin });
  const page = await context.newPage();
  const log = [];
  page.on('console', (message) => log.push(`${message.type()} ${message.text()}`));
  page.on('pageerror', (error) => log.push(`pageerror ${error.message}`));
  await page.addInitScript(recordPeerConnections);
  await page.addInitScript(
    ([auth, rtcMode]) => {
      localStorage.setItem('matrix-auth-store', JSON.stringify(auth));
      localStorage.setItem('matrix-setting-matrix-rtc-mode', JSON.stringify(rtcMode));
    },
    [{ user_id: session.userId, device_id: session.deviceId, access_token: session.accessToken, passwordlessUser: false }, mode],
  );
  await page.goto(`${origin}/room/#?roomId=${encodeURIComponent(roomId)}&enableE2EE=false&perParticipantE2EE=false`);
  await page.getByTestId('lobby_joinCall').click({ timeout: 60_000 });
  return {
    page,
    log,
    stats: () => mediaStats(page),
    leave: () => context.close(),
  };
}

async function main() {
  const [setup, userId, deviceId, accessToken, roomId] = process.argv.slice(2);
  if (!roomId || !setups[setup]) {
    console.error(`usage: element-call.mjs <${Object.keys(setups).join('|')}> <user id> <device id> <access token> <room id>`);
    process.exit(64);
  }
  let stop;
  const stopped = new Promise((resolve) => (stop = resolve));
  process.on('SIGTERM', stop);
  process.on('SIGINT', stop);
  const browser = await launchBrowser();
  const call = await joinCall(browser, { setup, session: { userId, deviceId, accessToken }, roomId });
  console.log(JSON.stringify({ event: 'joined' }));
  for (;;) {
    console.log(JSON.stringify({ event: 'stats', ...(await call.stats()) }));
    const ended = await Promise.race([stopped.then(() => true), new Promise((r) => setTimeout(r, 1000, false))]);
    if (ended) break;
  }
  await browser.close();
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) await main();
