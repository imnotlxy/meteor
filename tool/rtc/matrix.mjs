// The setups the environment offers, and the few client-server calls the
// scripts here make against its homeservers.
import { randomBytes } from 'node:crypto';

const env = (name, fallback) => process.env[name] ?? fallback;

/**
 * Each setup is one way Element Call can be in a call: the MatrixRTC mode it
 * runs in, the homeserver its users are on, and where it is served.
 */
export const setups = {
  // Sticky m.rtc.member events, token from get_token.
  matrix_2_0: { mode: 'matrix_2_0', homeserver: env('RTC_HOMESERVER', 'http://127.0.0.1:28700'), elementCall: env('EC_MATRIX_2_0', 'http://127.0.0.1:28707') },
  // m.call.member state events, token from get_token, as on a server with MatrixRTC transports.
  compatibility: { mode: 'compatibility', homeserver: env('RTC_HOMESERVER', 'http://127.0.0.1:28700'), elementCall: env('EC_COMPATIBILITY', 'http://127.0.0.1:28708') },
  // m.call.member state events, token from /sfu/get with an OpenID token, as on a server without them.
  legacy: { mode: 'compatibility', homeserver: env('LEGACY_HOMESERVER', 'http://127.0.0.1:28701'), elementCall: env('EC_LEGACY', 'http://127.0.0.1:28709') },
};

export async function call(homeserver, method, path, { token, body } = {}) {
  const response = await fetch(homeserver + path, {
    method,
    headers: { 'Content-Type': 'application/json', ...(token ? { Authorization: `Bearer ${token}` } : {}) },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const json = await response.json();
  if (!response.ok) throw new Error(`${method} ${path}: ${response.status} ${JSON.stringify(json)}`);
  return json;
}

/** Registers a new user and returns its first session. */
export async function register(homeserver, prefix) {
  const username = `${prefix}${randomBytes(3).toString('hex')}`;
  const password = `${username}-password`;
  const session = await call(homeserver, 'POST', '/_matrix/client/v3/register', {
    body: { username, password, auth: { type: 'm.login.dummy' } },
  });
  return { homeserver, userId: session.user_id, deviceId: session.device_id, accessToken: session.access_token, username, password };
}

/**
 * A room that `creator` made and every one of `members` joined, unencrypted
 * unless `encrypted` is set. Like the rooms Element Call creates, it lets
 * every member send call membership state events, which compatibility mode
 * needs.
 */
export async function sharedRoom(creator, members, name = 'Call', { encrypted = false } = {}) {
  const { room_id: roomId } = await call(creator.homeserver, 'POST', '/_matrix/client/v3/createRoom', {
    token: creator.accessToken,
    body: {
      name,
      preset: 'private_chat',
      invite: members.map((m) => m.userId),
      power_level_content_override: { events: { 'org.matrix.msc3401.call.member': 0 } },
      initial_state: encrypted
        ? [{ type: 'm.room.encryption', state_key: '', content: { algorithm: 'm.megolm.v1.aes-sha2' } }]
        : [],
    },
  });
  for (const member of members) {
    await call(member.homeserver, 'POST', `/_matrix/client/v3/join/${encodeURIComponent(roomId)}`, { token: member.accessToken, body: {} });
  }
  return roomId;
}
