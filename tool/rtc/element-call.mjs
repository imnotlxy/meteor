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

// The frame encryption keys Element Call hands to LiveKit's E2EE worker, so
// that a peer without Olm can be given them, and a way to hand the worker the
// key of such a peer. Element Call imports every media key as raw HKDF key
// material on the page and posts the CryptoKey to the worker; the raw bytes
// are kept from the import, as the key itself cannot be exported.
function recordMediaKeys() {
  const subtle = crypto.subtle;
  const importKey = subtle.importKey.bind(subtle);
  const rawKeys = new WeakMap();
  subtle.importKey = async (format, keyData, algorithm, ...rest) => {
    const key = await importKey(format, keyData, algorithm, ...rest);
    if (format === 'raw' && (algorithm === 'HKDF' || algorithm?.name === 'HKDF')) {
      rawKeys.set(key, new Uint8Array(ArrayBuffer.isView(keyData) ? keyData.buffer.slice(keyData.byteOffset, keyData.byteOffset + keyData.byteLength) : keyData));
    }
    return key;
  };
  const base64 = (bytes) => btoa(String.fromCharCode(...bytes));
  const NativeWorker = window.Worker;
  const e2eeWorkers = new Set();
  const keys = [];
  const errors = [];
  window.__meteorMediaKeys = keys;
  window.__meteorE2eeErrors = errors;
  window.Worker = class extends NativeWorker {
    constructor(...args) {
      super(...args);
      this.addEventListener('message', (event) => {
        if (event.data?.kind === 'error') {
          errors.push({ participant: event.data.data?.participantIdentity ?? null, error: String(event.data.data?.error) });
        }
      });
    }
    postMessage(message, ...rest) {
      if (['init', 'enable', 'setKey'].includes(message?.kind)) e2eeWorkers.add(this);
      if (message?.kind === 'setKey') {
        const raw = rawKeys.get(message.data.key);
        if (raw) {
          keys.push({ participant: message.data.participantIdentity, publisher: message.data.isPublisher, index: message.data.keyIndex, key: base64(raw) });
        }
      }
      return super.postMessage(message, ...rest);
    }
  };
  window.__meteorSetKey = async (participant, index, key) => {
    const bytes = Uint8Array.from(atob(key), (c) => c.charCodeAt(0));
    const cryptoKey = await importKey('raw', bytes, 'HKDF', false, ['deriveBits', 'deriveKey']);
    if (e2eeWorkers.size === 0) throw new Error('Element Call has no E2EE worker');
    for (const worker of e2eeWorkers) {
      NativeWorker.prototype.postMessage.call(worker, {
        kind: 'setKey',
        data: { participantIdentity: participant, isPublisher: false, key: cryptoKey, keyIndex: index },
      });
    }
  };
}

async function mediaStats(page) {
  return page.evaluate(async () => {
    const totals = { sent: { audio: 0, video: 0 }, received: { audio: 0, video: 0 }, videoFramesDecoded: 0, audioEnergy: 0 };
    for (const peer of window.__meteorPeers ?? []) {
      if (peer.connectionState === 'closed') continue;
      for (const report of (await peer.getStats()).values()) {
        if (report.type === 'outbound-rtp') totals.sent[report.kind] += report.packetsSent ?? 0;
        if (report.type === 'inbound-rtp') {
          totals.received[report.kind] += report.packetsReceived ?? 0;
          if (report.kind === 'video') totals.videoFramesDecoded += report.framesDecoded ?? 0;
          if (report.kind === 'audio') totals.audioEnergy += report.totalAudioEnergy ?? 0;
        }
      }
    }
    return totals;
  });
}

/**
 * Opens Element Call of `setup` as `session` and joins the call of `roomId`.
 * In an encrypted room, Element Call encrypts per participant; `mediaKeys`
 * then gives the keys it uses and `setMediaKey` hands it another one.
 * `params` are URL parameters to add, the way Element Web embeds it.
 */
export async function joinCall(browser, { setup, session, roomId, params = {} }) {
  if (!setups[setup]) throw new Error(`unknown setup ${setup}`);
  const { mode, elementCall: origin } = setups[setup];
  const context = await browser.newContext({ permissions: ['microphone', 'camera'] });
  await context.grantPermissions(['microphone', 'camera'], { origin });
  const page = await context.newPage();
  const log = [];
  page.on('console', (message) => log.push(`${message.type()} ${message.text()}`));
  page.on('pageerror', (error) => log.push(`pageerror ${error.message}`));
  await page.addInitScript(recordPeerConnections);
  await page.addInitScript(recordMediaKeys);
  await page.addInitScript(
    ([auth, rtcMode]) => {
      localStorage.setItem('matrix-auth-store', JSON.stringify(auth));
      localStorage.setItem('matrix-setting-matrix-rtc-mode', JSON.stringify(rtcMode));
    },
    [{ user_id: session.userId, device_id: session.deviceId, access_token: session.accessToken, passwordlessUser: false }, mode],
  );
  // Element Call decides on encryption by the room's encryption state.
  const query = new URLSearchParams({ roomId, ...params });
  await page.goto(`${origin}/room/#?${query}`);
  await page.getByTestId('lobby_joinCall').click({ timeout: 60_000 });
  return {
    page,
    log,
    stats: () => mediaStats(page),
    mediaKeys: () => page.evaluate(() => [...window.__meteorMediaKeys]),
    e2eeErrors: () => page.evaluate(() => [...window.__meteorE2eeErrors]),
    setMediaKey: (participant, index, key) => page.evaluate(([p, i, k]) => window.__meteorSetKey(p, i, k), [participant, index, key]),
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
