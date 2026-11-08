// check.mjs [setup...]: for each setup in matrix.mjs, all of them by default,
// puts Element Call and the probe into one call of a new unencrypted room and
// checks that each receives the other's audio and video, and that Element Call
// shows the probe as a member. Prints a line per check and exits 0 only if all
// of them passed.
import { spawn } from 'node:child_process';
import { createInterface } from 'node:readline';
import { setTimeout as sleep } from 'node:timers/promises';
import { setups, register, sharedRoom } from './matrix.mjs';
import { launchBrowser, joinCall } from './element-call.mjs';

const probeBinary = process.env.RTC_PROBE;
// A bound for a failure to show up as one, not a wait for something to happen.
const DEADLINE_MS = 90_000;
// Both sides need a stream, not a burst at connection time.
const PACKETS = 100;
const FRAMES = 30;

let failures = 0;
function record(ok, what, detail = '') {
  if (!ok) failures++;
  console.log(`${ok ? 'PASS' : 'FAIL'} ${what}${detail ? ` (${detail})` : ''}`);
}

function startProbe(setup, session, roomId) {
  const child = spawn(probeBinary, [
    '--homeserver', session.homeserver, '--user', session.userId, '--device', session.deviceId,
    '--token', session.accessToken, '--room', roomId, '--mode', setups[setup].mode,
  ], { stdio: ['pipe', 'pipe', 'inherit'] });
  const events = [];
  const waiters = [];
  createInterface({ input: child.stdout }).on('line', (line) => {
    const event = JSON.parse(line);
    events.push(event);
    for (const waiter of [...waiters]) waiter();
  });
  let exitCode = null;
  const exited = new Promise((resolve) => {
    const ended = (code) => {
      exitCode ??= code;
      resolve(exitCode);
      for (const waiter of [...waiters]) waiter();
    };
    child.on('exit', (code, signal) => ended(code ?? signal));
    child.on('error', (error) => ended(error.code));
  });
  return {
    events,
    exited,
    has: (predicate) => events.some(predicate),
    find(what, predicate) {
      const event = events.find(predicate);
      if (!event && exitCode !== null) throw new Error(`the probe exited with ${exitCode} before ${what}`);
      return event;
    },
    changed: () => new Promise((resolve) => waiters.push(function once() { waiters.splice(waiters.indexOf(once), 1); resolve(); })),
    stop: () => child.stdin.end(),
    kill: () => child.kill('SIGKILL'),
  };
}

async function until(what, deadline, condition, next) {
  for (;;) {
    const value = await condition();
    if (value) return value;
    if (Date.now() > deadline) throw new Error(`gave up waiting for ${what}`);
    await next();
  }
}

async function checkSetup(browser, setup) {
  console.log(`--- ${setup}`);
  const { homeserver } = setups[setup];
  const ec = await register(homeserver, 'ec');
  const probeUser = await register(homeserver, 'probe');
  const roomId = await sharedRoom(ec, [probeUser], `Call ${setup}`);
  const deadline = Date.now() + DEADLINE_MS;

  const call = await joinCall(browser, { setup, session: ec, roomId });
  const probe = startProbe(setup, probeUser, roomId);
  const probeNext = () => Promise.race([probe.changed(), call.page.waitForTimeout(500)]);
  let passed = false;
  try {
    const connected = await until('the probe to connect', deadline, () => probe.find('connecting', (e) => e.event === 'connected'), probeNext);
    record(true, 'probe got a token and connected', JSON.stringify(connected.transport));

    for (const kind of ['audio', 'video']) {
      const got = await until(`the probe to receive ${kind}`, deadline, () => probe.find(`receiving ${kind}`, (e) => e.event === 'receiving' && e.kind === kind), probeNext);
      record(true, `probe receives Element Call's ${kind}`, `from ${got.from}`);
    }
    const stats = await until('Element Call to receive audio and video', deadline, async () => {
      const s = await call.stats();
      return s.received.audio >= PACKETS && s.videoFramesDecoded >= FRAMES ? s : null;
    }, () => call.page.waitForTimeout(500));
    record(true, "Element Call receives the probe's audio and video",
      `${stats.received.audio} audio packets, ${stats.videoFramesDecoded} video frames decoded`);

    const tiles = await until('Element Call to show two members', deadline,
      async () => ((await call.page.getByTestId('videoTile').count()) >= 2 ? true : null), () => call.page.waitForTimeout(500));
    record(tiles, 'Element Call shows the probe as a member of the call');
    passed = true;
  } catch (error) {
    record(false, setup, error.message);
  } finally {
    try {
      if (passed) {
        probe.stop();
        const overdue = new AbortController();
        const left = await Promise.race([
          probe.exited,
          sleep(Math.max(0, deadline - Date.now()), undefined, { signal: overdue.signal }),
        ]);
        overdue.abort();
        if (left === undefined) probe.kill();
        const code = await probe.exited;
        record(left !== undefined && code === 0 && probe.has((e) => e.event === 'left'), 'probe left the call', `exit ${code}`);
      } else {
        // Leaving may wait on the very thing that failed.
        probe.kill();
        await probe.exited;
      }
    } finally {
      await call.leave();
    }
  }
}

const wanted = process.argv.slice(2);
for (const name of wanted) {
  if (!setups[name]) {
    console.error(`unknown setup ${name}; known: ${Object.keys(setups).join(', ')}`);
    process.exit(64);
  }
}
const browser = await launchBrowser();
try {
  for (const setup of wanted.length ? wanted : Object.keys(setups)) await checkSetup(browser, setup);
} finally {
  await browser.close();
}
console.log(failures ? `${failures} failed` : 'all passed');
process.exit(failures ? 1 : 0);
