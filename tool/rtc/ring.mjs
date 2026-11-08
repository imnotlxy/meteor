// Element Call starting a call that rings the others, as Element Web has it
// do: it sends the notification, waits for someone to pick up and leaves
// once they decline. JSON lines: `joined` once in the call, `ended` once it
// left it, until stdin closes:
//
//   node ring.mjs <setup> <ring|notification> <user id> <device id> <access token> <room id>
import { launchBrowser, joinCall } from './element-call.mjs';
import { setups } from './matrix.mjs';

const [setup, notificationType, userId, deviceId, accessToken, roomId] = process.argv.slice(2);
if (!roomId || !setups[setup] || !['ring', 'notification'].includes(notificationType)) {
  console.error(`usage: ring.mjs <${Object.keys(setups).join('|')}> <ring|notification> <user id> <device id> <access token> <room id>`);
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

const call = await joinCall(browser, {
  setup,
  session: { userId, deviceId, accessToken },
  roomId,
  params: { sendNotificationType: notificationType, waitForCallPickup: 'true', autoLeave: 'true' },
});
console.log(JSON.stringify({ event: 'joined' }));
try {
  // Leaving the call takes Element Call off the room's page.
  await call.page.waitForFunction(() => !location.pathname.startsWith('/room'), null, { timeout: 0, polling: 250 });
  console.log(JSON.stringify({ event: 'ended' }));
} catch (error) {
  if (!closing) throw error;
}
