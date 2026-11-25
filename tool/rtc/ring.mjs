// Element Call starting a call that rings the others, as Element Web has it
// do: it sends the notification, waits for someone to pick up and leaves
// once they decline. JSON lines: `joined` once in the call, `ended` once it
// left it, until stdin closes:
//
//   node ring.mjs <setup> <ring|notification> <user id> <password> <room id> [device id]
//
// Each call is made from a device signed in for it, and signed out once the
// call ended or stdin closed. Element Call opened on a device whose call
// membership just ended still reads that membership as its own: it then
// sends no notification at all, or one that references the ended
// membership. A device id signs in as that device, to call from it again.
import { launchBrowser, joinCall } from './element-call.mjs';
import { call as request, setups } from './matrix.mjs';

const [setup, notificationType, userId, password, roomId, wantedDeviceId] = process.argv.slice(2);
if (!roomId || !setups[setup] || !['ring', 'notification'].includes(notificationType)) {
  console.error(`usage: ring.mjs <${Object.keys(setups).join('|')}> <ring|notification> <user id> <password> <room id> [device id]`);
  process.exit(64);
}
const { homeserver } = setups[setup];
const { device_id: deviceId, access_token: accessToken } = await request(homeserver, 'POST', '/_matrix/client/v3/login', {
  body: { type: 'm.login.password', identifier: { type: 'm.id.user', user: userId }, password, device_id: wantedDeviceId },
});
let signedOut;
const signOut = () => (signedOut ??= request(homeserver, 'POST', '/_matrix/client/v3/logout', { token: accessToken, body: {} }));

const browser = await launchBrowser();
let closing = false;
process.stdin.on('end', async () => {
  closing = true;
  await browser.close();
  await signOut();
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
  await signOut();
  console.log(JSON.stringify({ event: 'ended' }));
} catch (error) {
  if (!closing) throw error;
}
