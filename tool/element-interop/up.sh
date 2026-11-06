#!/usr/bin/env bash
# A throwaway Synapse and Element Web on this machine, with what the scenarios
# need of them: registration without a token and no rate limits. `down` removes
# both again.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
source "$here/env.sh"

remove() {
    "$ENGINE" rm -f "$SYNAPSE_NAME" "$ELEMENT_NAME" >/dev/null 2>&1 || true
    "$ENGINE" unshare rm -rf "$WORK/synapse" 2>/dev/null || rm -rf "$WORK/synapse"
}

if [ "${1:-up}" = down ]; then
    remove
    exit 0
fi

remove
mkdir -p "$WORK/synapse"
"$ENGINE" run --rm -v "$WORK/synapse:/data:Z" -e SYNAPSE_SERVER_NAME="$SERVER_NAME" \
    -e SYNAPSE_REPORT_STATS=no "$SYNAPSE_IMAGE" generate >/dev/null 2>&1

cat > "$WORK/extra.yaml" <<YAML
enable_registration: true
enable_registration_without_verification: true
rc_message: {per_second: 1000, burst_count: 1000}
rc_room_creation: {per_second: 1000, burst_count: 1000}
rc_registration: {per_second: 1000, burst_count: 1000}
rc_login: {address: {per_second: 1000, burst_count: 1000}, account: {per_second: 1000, burst_count: 1000}, failed_attempts: {per_second: 1000, burst_count: 1000}}
rc_joins: {local: {per_second: 1000, burst_count: 1000}}
rc_key_requests: {per_second: 1000, burst_count: 1000}
YAML
"$ENGINE" run -d --name "$SYNAPSE_NAME" -p "127.0.0.1:$SYNAPSE_PORT:8008" \
    -v "$WORK/synapse:/data:Z" -v "$WORK/extra.yaml:/extra.yaml:ro,Z" \
    --entrypoint python "$SYNAPSE_IMAGE" -m synapse.app.homeserver \
    --config-path=/data/homeserver.yaml --config-path=/extra.yaml >/dev/null

cat > "$WORK/element.json" <<JSON
{"default_server_config":{"m.homeserver":{"base_url":"http://127.0.0.1:$SYNAPSE_PORT","server_name":"$SERVER_NAME"}},"disable_custom_urls":true,"disable_guests":true,"disable_3pid_login":true,"brand":"Element","default_theme":"light","setting_defaults":{"UIFeature.registration":true,"analyticsOptIn":false},"show_labs_settings":false,"logout_redirect_url":null}
JSON
chmod 644 "$WORK/element.json"
"$ENGINE" run -d --name "$ELEMENT_NAME" -p "127.0.0.1:$ELEMENT_PORT:8080" -e ELEMENT_WEB_PORT=8080 \
    -v "$WORK/element.json:/app/config.json:ro,Z" "$ELEMENT_IMAGE" >/dev/null

until curl -sf "http://127.0.0.1:$SYNAPSE_PORT/health" >/dev/null; do sleep 0.3; done
until curl -sf "http://127.0.0.1:$ELEMENT_PORT/config.json" >/dev/null; do sleep 0.3; done
echo up
