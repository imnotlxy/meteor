// Element Call joined to a call as a given session, telling who it shows: a
// JSON line with the texts of its tiles each time they change, and in an
// encrypted room one with the media keys it hands LiveKit each time a key
// comes, until stdin closes. For tests that wait on Element Call seeing a
// member come and go, and on media keys reaching it. A line `stats` on stdin
// asks for what its peer connections sent and received, as `element-call.mjs`
// prints it:
//
//   node members.mjs <setup> <user id> <device id> <access token> <room id>
import { createInterface } from 'node:readline';
import { launchBrowser, joinCall } from './element-call.mjs';
import { setups } from './matrix.mjs';

const [setup, userId, deviceId, accessToken, roomId] = process.argv.slice(2);
if (!roomId || !setups[setup]) {
  console.error(`usage: members.mjs <${Object.keys(setups).join('|')}> <user id> <device id> <access token> <room id>`);
  process.exit(64);
}

const browser = await launchBrowser();
let closing = false;
let call = null;
const commands = createInterface({ input: process.stdin });
commands.on('line', async (line) => {
  if (line.trim() === 'stats' && call) console.log(JSON.stringify({ event: 'stats', ...(await call.stats()) }));
});
commands.on('close', async () => {
  closing = true;
  await browser.close();
  process.exit(0);
});

call = await joinCall(browser, { setup, session: { userId, deviceId, accessToken }, roomId });
// The tiles once they differ from `before`, read in the page.
const changed = (before) => {
  const now = JSON.stringify([...document.querySelectorAll('[data-testid="videoTile"]')].map((tile) => tile.innerText).sort());
  return now === before ? null : now;
};
// The number of media keys once there are more than `before`.
const moreKeys = (before) => {
  const now = window.__meteorMediaKeys.length;
  return now > before ? now : null;
};
// Prints what `read` reads in the page each time `differs` finds it changed.
async function tell(differs, read) {
  let seen = null;
  try {
    for (;;) {
      const handle = await call.page.waitForFunction(differs, seen, { timeout: 0, polling: 250 });
      seen = await handle.jsonValue();
      console.log(JSON.stringify(await read(seen)));
    }
  } catch (error) {
    // Closing the browser ends the wait; the exit is on its way.
    if (!closing) throw error;
  }
}
await Promise.all([
  tell(changed, (shown) => ({ event: 'tiles', tiles: JSON.parse(shown) })),
  tell(moreKeys, async () => ({ event: 'keys', keys: await call.mediaKeys() })),
]);
