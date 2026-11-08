// Element Call joined to a call as a given session, telling who it shows: a
// JSON line with the texts of its tiles each time they change, until stdin
// closes. For tests that wait on Element Call seeing a member come and go:
//
//   node members.mjs <setup> <user id> <device id> <access token> <room id>
import { launchBrowser, joinCall } from './element-call.mjs';
import { setups } from './matrix.mjs';

const [setup, userId, deviceId, accessToken, roomId] = process.argv.slice(2);
if (!roomId || !setups[setup]) {
  console.error(`usage: members.mjs <${Object.keys(setups).join('|')}> <user id> <device id> <access token> <room id>`);
  process.exit(64);
}

const browser = await launchBrowser();
let closing = false;
process.stdin.on('end', async () => {
  closing = true;
  await browser.close();
  process.exit(0);
});
process.stdin.resume();

const call = await joinCall(browser, { setup, session: { userId, deviceId, accessToken }, roomId });
// The tiles once they differ from `before`, read in the page.
const changed = (before) => {
  const now = JSON.stringify([...document.querySelectorAll('[data-testid="videoTile"]')].map((tile) => tile.innerText).sort());
  return now === before ? null : now;
};
let shown = null;
try {
  for (;;) {
    const handle = await call.page.waitForFunction(changed, shown, { timeout: 0, polling: 250 });
    shown = await handle.jsonValue();
    console.log(JSON.stringify({ event: 'tiles', tiles: JSON.parse(shown) }));
  }
} catch (error) {
  // Closing the browser ends the wait; the exit is on its way.
  if (!closing) throw error;
}
