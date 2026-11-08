// flutter-check.mjs [setup...]: checks the media layer Meteor uses for calls,
// as tool/rtc/flutter_peer.dart puts it together, against Element Call.
//
// First, without an audio service: WebRTC must refuse to start and say why,
// and the process must live on. Then the environment's sound server goes
// away in the middle of a call: the call must go on without it, the next
// call must be refused, and once the server is back a call must work again.
// Then, for each setup in matrix.mjs, all of
// them by default, Element Call and the Flutter peer join one call of a new
// encrypted room, each with its own media key: the peer's at index 255, so
// that the last slot of the 256 key ring is used. Each side is handed the
// other's key directly, since giving them out over to-device messages is not
// the media layer's job, and each must decrypt the other's audio and video.
//
// Last, the peer hangs up, is hot restarted, and calls again.
//
// RTC_FLUTTER_PEER is the built peer, which runs on the session bus
// RTC_PEER_BUS, RTC_PROBE the probe, which sends the peer's membership and
// gets its token. Prints a line per check and exits 0 only if all of them
// passed.
//
// With RTC_PEER_LAUNCH, the peer runs elsewhere, such as on a VM or a phone:
// that shell command starts a peer built with
// --dart-define=RTC_PEER_CONTROL=127.0.0.1:$RTC_PEER_CONTROL_PORT, which
// connects to that port here, and lasts as long as the peer, with its exit
// status. The port is on 127.0.0.1, for a tunnel such as `adb reverse`, or on
// RTC_PEER_CONTROL_HOST, one of the guest bridge addresses LiveKit listens on
// as well, which the guest can forward its own 127.0.0.1 to. The checks that
// stop this host's sound server are left out then. RTC_PEER_VIDEO=none has
// the peer publish only audio, for a machine without a camera.
import { spawn, spawnSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { createServer, isIPv4 } from 'node:net';
import { createInterface } from 'node:readline';
import { setups, register, sharedRoom } from './matrix.mjs';
import { launchBrowser, joinCall } from './element-call.mjs';

const peerBinary = process.env.RTC_FLUTTER_PEER;
const probeBinary = process.env.RTC_PROBE;
// A bound for a failure to show up as one, not a wait for something to happen.
const DEADLINE_MS = 90_000;
// Both sides need a stream, not a burst at connection time.
const FRAMES = 30;
const PEER_KEY_INDEX = 255;

let failures = 0;
function record(ok, what, detail = '') {
  if (!ok) failures++;
  console.log(`${ok ? 'PASS' : 'FAIL'} ${what}${detail ? ` (${detail})` : ''}`);
}

const peerLaunch = process.env.RTC_PEER_LAUNCH;
const peerControlPort = Number(process.env.RTC_PEER_CONTROL_PORT);
// The peer is handed tokens and media keys over the control port, so it may
// only listen where the host's own guests are, never on every address.
const peerControlHost = process.env.RTC_PEER_CONTROL_HOST || '127.0.0.1';
const peerControlHosts = ['127.0.0.1', ...(process.env.RTC_GUEST_ADDRESSES ?? '').split(' ').filter(isIPv4)];
if (peerLaunch && !peerControlHosts.includes(peerControlHost)) {
  console.error(`RTC_PEER_CONTROL_HOST ${peerControlHost} is neither 127.0.0.1 nor an address of RTC_GUEST_BRIDGES`);
  process.exit(64);
}
if (peerLaunch && !(Number.isInteger(peerControlPort) && peerControlPort > 0 && peerControlPort < 65536)) {
  console.error(`RTC_PEER_CONTROL_PORT ${process.env.RTC_PEER_CONTROL_PORT} is no port`);
  process.exit(64);
}
const peerVideo = process.env.RTC_PEER_VIDEO !== 'none';

/** A child that speaks JSON lines on stdout; other lines are its own logging. */
function jsonChild(name, command, args, env) {
  const child = spawn(command, args, { stdio: ['pipe', 'pipe', 'ignore'], env: { ...process.env, ...env } });
  return jsonLines(name, child, child.stdout, child.stdin);
}

// Launchers run in process groups of their own, so that one whose peer never
// connects can be stopped with everything it started, but then a signal to
// this process no longer reaches them.
const launchers = new Set();
function stopLauncher(launcher) {
  if (!launchers.delete(launcher)) return;
  try {
    process.kill(-launcher.pid, 'SIGTERM');
  } catch {
    // The group is already gone.
  }
}
process.on('exit', () => [...launchers].forEach(stopLauncher));
for (const [signal, code] of [['SIGINT', 130], ['SIGTERM', 143], ['SIGHUP', 129]]) {
  process.on(signal, () => process.exit(code));
}

/**
 * The peer RTC_PEER_LAUNCH starts elsewhere, speaking JSON lines over the
 * connection it makes to the control port. Commands sent before it connects
 * wait for it. Leaving before it connected stops the launcher instead.
 */
function remotePeer() {
  let output = null;
  const pending = [];
  const input = { write: (line) => (output ? output.write(line) : pending.push(line)), end: () => output?.end() };
  const server = createServer();
  const launcher = spawn('sh', ['-c', peerLaunch], { stdio: ['ignore', 'inherit', 'inherit'], detached: true });
  launchers.add(launcher);
  const abandon = (why) => {
    if (why) console.error(`the control port: ${why}`);
    server.close();
    stopLauncher(launcher);
  };
  launcher.on('exit', () => {
    launchers.delete(launcher);
    server.close();
  });
  server.on('error', (error) => abandon(error.message));
  server.on('listening', () => {
    const { address } = server.address();
    if (address !== peerControlHost) abandon(`listens on ${address} instead of ${peerControlHost}`);
  });
  const connected = new Promise((resolve) => server.once('connection', (socket) => {
    server.close();
    output = socket;
    for (const line of pending.splice(0)) socket.write(line);
    resolve(socket);
  }));
  server.listen(peerControlPort, peerControlHost);
  const peer = jsonLines('the Flutter peer', launcher, connected, input);
  return {
    ...peer,
    get alive() {
      return peer.alive;
    },
    leave: () => (output ? peer.send({ op: 'leave' }) : abandon()),
  };
}

/** `child` lasts as long as the peer; `stdout` may be a promise of a stream. */
function jsonLines(name, child, stdout, stdin) {
  const events = [];
  const waiters = new Set();
  const wake = () => {
    for (const waiter of [...waiters]) waiter();
  };
  Promise.resolve(stdout).then((input) => createInterface({ input }).on('line', (line) => {
    if (!line.startsWith('{')) return;
    try {
      events.push(JSON.parse(line));
    } catch {
      return;
    }
    wake();
  }));
  let exitCode = null;
  let exitSignal = null;
  const exited = new Promise((resolve) => child.on('exit', (code, signal) => {
    exitCode = code;
    exitSignal = signal;
    resolve({ code, signal });
    wake();
  }));
  return {
    events,
    exited,
    pid: child.pid,
    get alive() {
      return exitCode === null && exitSignal === null;
    },
    send: (command) => stdin.write(`${JSON.stringify(command)}\n`),
    leave: () => stdin.write(`${JSON.stringify({ op: 'leave' })}\n`),
    close: () => stdin.end(),
    /** The first event matching `predicate`, waiting for it until `deadline`. */
    async next(what, deadline, predicate, from = 0) {
      for (;;) {
        const event = events.slice(from).find(predicate);
        if (event) return event;
        if (exitCode !== null || exitSignal !== null) {
          throw new Error(`${name} exited (${exitSignal ?? exitCode}) before ${what}`);
        }
        if (Date.now() > deadline) throw new Error(`gave up waiting for ${what}`);
        await new Promise((resolve) => {
          const timer = setTimeout(done, deadline - Date.now());
          function done() {
            clearTimeout(timer);
            waiters.delete(done);
            resolve();
          }
          waiters.add(done);
        });
      }
    },
  };
}

function startPeer(env) {
  if (peerLaunch) return remotePeer();
  // The host's one camera can only be captured by one peer at a time, so the
  // peer holds RTC_CAMERA_LOCK while it lives. flock execs it, keeping its
  // process ID the peer's.
  return jsonChild('the Flutter peer', 'flock', ['--no-fork', process.env.RTC_CAMERA_LOCK, peerBinary], {
    DBUS_SESSION_BUS_ADDRESS: process.env.RTC_PEER_BUS,
    ...env,
  });
}

async function until(what, deadline, condition, next, describe = async () => '') {
  for (;;) {
    const value = await condition();
    if (value) return value;
    if (Date.now() > deadline) {
      const state = await describe();
      throw new Error(`gave up waiting for ${what}${state ? `; last: ${state}` : ''}`);
    }
    await next();
  }
}

async function checkWithoutAudioService() {
  console.log('--- without an audio service');
  const deadline = Date.now() + DEADLINE_MS;
  // A socket nobody listens on, whatever sound server this machine runs.
  const peer = startPeer({ PULSE_SERVER: `unix:${process.env.RTC_WORK}/no-sound-server` });
  try {
    peer.send({ op: 'start' });
    const started = await peer.next('the peer to start', deadline, (e) => e.event === 'started');
    record(started.problem === 'noAudioService', 'WebRTC does not start and says there is no audio service', JSON.stringify(started));
    const from = peer.events.length;
    peer.send({ op: 'connect', url: process.env.LIVEKIT_URL, jwt: 'unused' });
    const refused = await peer.next('the peer to refuse to connect', deadline, (e) => e.event === 'error' && e.op === 'connect', from);
    record(peer.alive, 'joining a call fails and the process lives on', refused.error);
  } catch (error) {
    record(false, 'without an audio service', error.message);
  } finally {
    peer.leave();
    const { code, signal } = await peer.exited;
    record(code === 0, 'the peer exits normally', `${signal ?? `exit ${code}`}`);
  }
}

function soundServer(action) {
  const engine = process.env.ENGINE ?? 'podman';
  const container = `meteor-rtc-${process.env.RTC_PORT_BASE}-pulse`;
  const result = spawnSync(engine, [action, ...(action === 'stop' ? ['-t', '0'] : []), container], { stdio: 'ignore' });
  if (result.status !== 0) throw new Error(`${engine} ${action} ${container} failed`);
}

function soundServerAnswers() {
  return spawnSync('pactl', ['info'], { stdio: 'ignore', env: { ...process.env, PULSE_SERVER: `unix:${process.env.PULSE_SOCKET}` } }).status === 0;
}

async function checkSoundServerGoesAway() {
  const setup = 'matrix_2_0';
  console.log('--- the sound server goes away during a call');
  const { homeserver, mode } = setups[setup];
  const other = await register(homeserver, 'probe');
  const peerUser = await register(homeserver, 'flutter');
  const roomId = await sharedRoom(other, [peerUser], 'Sound server goes away');
  const deadline = Date.now() + 3 * DEADLINE_MS;
  const probeArgs = (user, media) => [
    '--homeserver', user.homeserver, '--user', user.userId, '--device', user.deviceId,
    '--token', user.accessToken, '--room', roomId, '--mode', mode, '--media', media,
  ];
  const probe = jsonChild('the probe', probeBinary, probeArgs(other, 'on'));
  const membership = jsonChild('the probe', probeBinary, probeArgs(peerUser, 'off'));
  const peer = startPeer({ PULSE_SERVER: `unix:${process.env.PULSE_SOCKET}` });
  const tick = () => new Promise((resolve) => setTimeout(resolve, 500));
  let statsId = 0;
  const videoFrames = async () => {
    const id = ++statsId;
    peer.send({ op: 'stats', id });
    const { tracks } = await peer.next('the peer to report stats', Date.now() + DEADLINE_MS, (e) => e.event === 'stats' && e.id === id);
    return tracks.filter((t) => t.kind === 'video').reduce((sum, t) => sum + (t.framesDecoded ?? 0), 0);
  };
  const call = async (token, what) => {
    const from = peer.events.length;
    peer.send({ op: 'connect', url: token.url, jwt: token.jwt, audio: true, video: true });
    const connected = await peer.next(`the peer to connect ${what}`, deadline, (e) => e.event === 'connected' || e.event === 'error', from);
    if (connected.event === 'error') throw new Error(`the peer did not connect ${what}: ${connected.error}`);
    return until(`video to arrive ${what}`, deadline, async () => ((await videoFrames()) >= FRAMES ? true : null), tick);
  };
  const start = async () => {
    const from = peer.events.length;
    peer.send({ op: 'start' });
    return peer.next('the peer to start', deadline, (e) => e.event === 'started', from);
  };
  const hangUp = async () => {
    const from = peer.events.length;
    peer.send({ op: 'hangUp' });
    await peer.next('the peer to hang up', deadline, (e) => e.event === 'hungUp' || e.event === 'error', from);
  };
  let serverStopped = false;
  try {
    const token = await membership.next('the probe to send the membership and get a token', deadline, (e) => e.event === 'token');
    await call(token, 'with the sound server');

    soundServer('stop');
    serverStopped = true;
    const before = await videoFrames();
    await until('video to keep arriving without the sound server', deadline,
      async () => ((await videoFrames()) >= before + FRAMES ? true : null), tick);
    record(peer.alive, 'the call goes on when the sound server goes away');

    await hangUp();
    const refused = await start();
    record(refused.problem === 'noAudioService' && peer.alive, 'the next call is refused and the process lives on', JSON.stringify(refused));

    soundServer('start');
    await until('the sound server to come back', deadline, () => soundServerAnswers(), tick);
    serverStopped = false;
    const restarted = await start();
    if (restarted.problem) throw new Error(`WebRTC did not start again: ${restarted.problem}`);
    await call(token, 'once the sound server is back');
    record(true, 'a call works again once the sound server is back');
  } catch (error) {
    record(false, 'the sound server goes away during a call', error.message);
  } finally {
    if (serverStopped) {
      soundServer('start');
      await until('the sound server to come back', Date.now() + DEADLINE_MS, () => soundServerAnswers(), tick);
    }
    peer.leave();
    const { code, signal } = await peer.exited;
    record(code === 0, 'the peer exits normally', `${signal ?? `exit ${code}`}`);
    probe.close();
    membership.close();
    await Promise.all([probe.exited, membership.exited]);
  }
}

/** How many connections the peer process has to the environment's sound server. */
function soundServerClients(pid) {
  const listed = spawnSync('pactl', ['list', 'clients'], { encoding: 'utf8', env: { ...process.env, PULSE_SERVER: `unix:${process.env.PULSE_SOCKET}` } });
  if (listed.status !== 0) throw new Error('pactl list clients failed');
  return listed.stdout.split('\n').filter((line) => line.trim() === `application.process.id = "${pid}"`).length;
}

// WebRTC keeps a connection to the sound server exactly while its audio
// device is open, so the count shows whether a guard is left behind.
async function checkHotRestart() {
  console.log('--- a hot restart during a call');
  const deadline = Date.now() + DEADLINE_MS;
  const peer = startPeer({ PULSE_SERVER: `unix:${process.env.PULSE_SOCKET}` });
  const tick = () => new Promise((resolve) => setTimeout(resolve, 200));
  const step = async (op, event) => {
    const from = peer.events.length;
    peer.send({ op });
    const answer = await peer.next(`the peer to answer ${op}`, deadline, (e) => e.event === event, from);
    if (answer.problem) throw new Error(`${op}: ${answer.problem}`);
  };
  const clients = () => soundServerClients(peer.pid);
  try {
    await step('start', 'started');
    record(clients() > 0, 'a lease opens the audio device', `${clients()} sound server connections`);
    await step('restart', 'restarted');
    await step('start', 'started');
    await step('hangUp', 'hungUp');
    await until('the audio device to close', deadline, () => clients() === 0, tick,
      async () => `${clients()} sound server connections`);
    record(true, 'the engine after a hot restart closes the guard its predecessor left open');
  } catch (error) {
    record(false, 'a hot restart during a call', error.message);
  } finally {
    peer.leave();
    const { code, signal } = await peer.exited;
    record(code === 0, 'the peer exits normally', `${signal ?? `exit ${code}`}`);
  }
}

// What a hot restart leaves must not keep the next calls from working. The
// peer's resident memory after each call is printed, for a leak to show.
async function checkCallsAcrossHotRestart() {
  const setup = 'matrix_2_0';
  console.log('--- calls before and after a hot restart');
  const { homeserver, mode } = setups[setup];
  const other = await register(homeserver, 'probe');
  const peerUser = await register(homeserver, 'flutter');
  const roomId = await sharedRoom(other, [peerUser], 'Calls across a hot restart');
  const deadline = Date.now() + 3 * DEADLINE_MS;
  const probeArgs = (user, media) => [
    '--homeserver', user.homeserver, '--user', user.userId, '--device', user.deviceId,
    '--token', user.accessToken, '--room', roomId, '--mode', mode, '--media', media,
  ];
  const probe = jsonChild('the probe', probeBinary, probeArgs(other, 'on'));
  const membership = jsonChild('the probe', probeBinary, probeArgs(peerUser, 'off'));
  const peer = startPeer({ PULSE_SERVER: `unix:${process.env.PULSE_SOCKET}` });
  const tick = () => new Promise((resolve) => setTimeout(resolve, 500));
  let statsId = 0;
  const stats = async () => {
    const id = ++statsId;
    peer.send({ op: 'stats', id });
    return peer.next('the peer to report stats', Date.now() + DEADLINE_MS, (e) => e.event === 'stats' && e.id === id);
  };
  const step = async (op, event, command = {}) => {
    const from = peer.events.length;
    peer.send({ op, ...command });
    const answer = await peer.next(`the peer to answer ${op}`, deadline, (e) => e.event === event || (e.event === 'error' && e.op === op), from);
    if (answer.event === 'error') throw new Error(`${op}: ${answer.error}`);
    if (answer.problem) throw new Error(`${op}: ${answer.problem}`);
    return answer;
  };
  const call = async (token, what) => {
    await step('start', 'started');
    await step('connect', 'connected', { url: token.url, jwt: token.jwt, audio: true, video: peerVideo });
    const received = await until(`audio and video to arrive ${what}`, deadline, async () => {
      const { tracks } = await stats();
      const video = tracks.find((t) => t.kind === 'video' && t.framesDecoded >= FRAMES);
      const audio = tracks.find((t) => t.kind === 'audio' && t.totalAudioEnergy > 0);
      return video && audio ? { video, audio } : null;
    }, tick, async () => JSON.stringify((await stats()).tracks));
    await step('hangUp', 'hungUp');
    const { rss } = await stats();
    record(peer.alive, `a call ${what}`,
      `${received.video.framesDecoded} video frames decoded, audio energy ${received.audio.totalAudioEnergy.toPrecision(3)}, ${(rss / 2 ** 20).toFixed(0)} MiB resident after hanging up`);
  };
  try {
    const token = await membership.next('the probe to send the membership and get a token', deadline, (e) => e.event === 'token');
    await call(token, 'before a hot restart');
    await call(token, 'after hanging up');
    await step('start', 'started');
    await step('restart', 'restarted');
    await call(token, 'after a hot restart during a lease');
    await call(token, 'after that');
  } catch (error) {
    record(false, 'calls before and after a hot restart', error.message);
  } finally {
    peer.leave();
    const { code, signal } = await peer.exited;
    record(code === 0, 'the peer exits normally', `${signal ?? `exit ${code}`}`);
    probe.close();
    membership.close();
    await Promise.all([probe.exited, membership.exited]);
  }
}

async function checkSetup(browser, setup) {
  console.log(`--- ${setup}, encrypted`);
  const { homeserver, mode } = setups[setup];
  const ec = await register(homeserver, 'ec');
  const peerUser = await register(homeserver, 'flutter');
  const roomId = await sharedRoom(ec, [peerUser], `Encrypted call ${setup}`, { encrypted: true });
  const deadline = Date.now() + DEADLINE_MS;

  const call = await joinCall(browser, { setup, session: ec, roomId });
  const membership = jsonChild('the probe', probeBinary, [
    '--homeserver', peerUser.homeserver, '--user', peerUser.userId, '--device', peerUser.deviceId,
    '--token', peerUser.accessToken, '--room', roomId, '--mode', mode, '--media', 'off',
  ]);
  const peer = startPeer({ PULSE_SERVER: `unix:${process.env.PULSE_SOCKET}` });
  const pageNext = () => call.page.waitForTimeout(500);
  try {
    const token = await membership.next('the probe to send the membership and get a token', deadline, (e) => e.event === 'token');
    peer.send({ op: 'start' });
    const started = await peer.next('the peer to start', deadline, (e) => e.event === 'started');
    record(!started.problem, 'WebRTC starts with the sound server of the environment', JSON.stringify(started));

    const peerKey = randomBytes(32).toString('base64');
    peer.send({ op: 'connect', url: token.url, jwt: token.jwt, key: peerKey, keyIndex: PEER_KEY_INDEX, audio: true, video: peerVideo });
    const { identity } = await peer.next('the peer to connect and publish', deadline, (e) => e.event === 'connected' || e.event === 'error');
    if (!identity) throw new Error(`the peer did not connect: ${JSON.stringify(peer.events.at(-1))}`);
    record(true, `the peer joins the SFU with HKDF frame encryption and publishes microphone${peerVideo ? ' and camera' : ''}`, identity);
    await call.setMediaKey(identity, PEER_KEY_INDEX, peerKey);

    // Element Call makes its key once it is in the call and may make new
    // ones later, so every one it makes is passed on.
    const forwarded = new Set();
    const forwardKeys = async () => {
      for (const key of await call.mediaKeys()) {
        if (!key.publisher || forwarded.has(`${key.index}:${key.key}`)) continue;
        forwarded.add(`${key.index}:${key.key}`);
        peer.send({ op: 'setKey', participant: key.participant, index: key.index, key: key.key });
        console.log(`     Element Call's key at index ${key.index} handed to the peer`);
      }
    };

    let statsId = 0;
    const peerStats = async () => {
      await forwardKeys();
      const id = ++statsId;
      peer.send({ op: 'stats', id });
      const { tracks } = await peer.next('the peer to report stats', Date.now() + DEADLINE_MS, (e) => e.event === 'stats' && e.id === id);
      return tracks;
    };
    const received = await until("the peer to decrypt Element Call's audio and video", deadline, async () => {
      const tracks = await peerStats();
      const video = tracks.find((t) => t.kind === 'video' && t.framesDecoded >= FRAMES);
      const audio = tracks.find((t) => t.kind === 'audio' && t.totalAudioEnergy > 0);
      return video && audio ? { video, audio } : null;
    }, pageNext, async () => JSON.stringify(await peerStats()));
    record(true, "the peer decrypts Element Call's audio and video",
      `${received.video.framesDecoded} video frames decoded, audio energy ${received.audio.totalAudioEnergy.toPrecision(3)}`);

    const stats = await until('Element Call to decrypt the peer\'s audio and video', deadline, async () => {
      await forwardKeys();
      const s = await call.stats();
      return (!peerVideo || s.videoFramesDecoded >= FRAMES) && s.audioEnergy > 0 ? s : null;
    }, pageNext, async () => JSON.stringify(await call.stats()));
    record(true, "Element Call decrypts the peer's audio and video, sent under key index 255",
      `${stats.videoFramesDecoded} video frames decoded, audio energy ${stats.audioEnergy.toPrecision(3)}`);

    // Frames that arrive before the key is handed over are missing it; what
    // counts is that every track ends up decrypting.
    const lastStates = new Map();
    for (const e of peer.events) if (e.event === 'e2ee' && !e.local) lastStates.set(e.track, e.state);
    const states = [...lastStates.values()];
    record(states.length > 0 && states.every((s) => s === 'kOk'), "the peer's decryptors of Element Call's tracks end up working",
      peer.events.filter((e) => e.event === 'e2ee' && !e.local).map((e) => e.state).join(' '));
    const errors = (await call.e2eeErrors()).filter((e) => e.participant === identity);
    record(errors.length === 0, 'Element Call reports no frame of the peer it could not decrypt', errors.map((e) => e.error).join(', '));

    const tiles = await until('Element Call to show two members', deadline,
      async () => ((await call.page.getByTestId('videoTile').count()) >= 2 ? true : null), pageNext);
    record(tiles, 'Element Call shows the peer as a member of the call');
  } catch (error) {
    record(false, setup, error.message);
  } finally {
    peer.leave();
    const { code, signal } = await peer.exited;
    record(code === 0, 'the peer leaves and exits normally', `${signal ?? `exit ${code}`}`);
    membership.close();
    await membership.exited;
    await call.leave();
  }
}

const wanted = process.argv.slice(2);
for (const name of wanted) {
  if (!setups[name]) {
    console.error(`unknown setup ${name}; known: ${Object.keys(setups).join(', ')}`);
    process.exit(64);
  }
}
if (!peerLaunch) {
  await checkWithoutAudioService();
  await checkSoundServerGoesAway();
  await checkHotRestart();
}
const browser = await launchBrowser();
try {
  for (const setup of wanted.length ? wanted : Object.keys(setups)) await checkSetup(browser, setup);
} finally {
  await browser.close();
}
await checkCallsAcrossHotRestart();
console.log(failures ? `${failures} failed` : 'all passed');
process.exit(failures ? 1 : 0);
