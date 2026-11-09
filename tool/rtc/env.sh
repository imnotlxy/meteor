# What the scripts here share. Every value can be overridden from the
# environment; RTC_PORT_BASE moves the whole set of ports, so two environments
# can run side by side.
: "${RTC_PORT_BASE:=28700}"
: "${SYNAPSE_IMAGE:=docker.io/matrixdotorg/synapse:v1.165.0rc1}"
: "${LIVEKIT_IMAGE:=docker.io/livekit/livekit-server:v1.13.11}"
: "${LK_JWT_IMAGE:=ghcr.io/element-hq/lk-jwt-service:0.9.0}"
: "${ELEMENT_CALL_IMAGE:=ghcr.io/element-hq/element-call:v0.28.2}"
: "${PULSE_BASE_IMAGE:=docker.io/library/alpine:3.20}"
: "${RTC_WORK:=${TMPDIR:-/tmp}/meteor-rtc-$RTC_PORT_BASE}"
# Comma-separated host-only bridges, such as those of local VMs and
# containers, on whose addresses LiveKit's UDP media listens as well; empty
# keeps everything on 127.0.0.1. See docs/calls.md.
: "${RTC_GUEST_BRIDGES:=}"
# Non-empty adds a TURN server on 127.0.0.1 that takes clients over TCP only,
# for a machine that reaches the environment through an ssh tunnel alone.
: "${RTC_TURN_TCP:=}"
: "${TURN_IMAGE:=docker.io/coturn/coturn:4.7.0-alpine}"

# Two homeservers: "rtc" offers MatrixRTC transports and proxies get_token to
# lk-jwt-service; "legacy" offers neither, so clients fall back to /sfu/get,
# which checks OpenID tokens over federation: HTTPS to the server name, whose
# port points it at the legacy server's TLS listener.
RTC_SYNAPSE_PORT=$RTC_PORT_BASE
LEGACY_SYNAPSE_PORT=$((RTC_PORT_BASE + 1))
LEGACY_FEDERATION_PORT=$((RTC_PORT_BASE + 2))
LIVEKIT_PORT=$((RTC_PORT_BASE + 3))
LIVEKIT_UDP_PORT=$((RTC_PORT_BASE + 5))
LK_JWT_PORT=$((RTC_PORT_BASE + 6))
EC_MATRIX_2_0_PORT=$((RTC_PORT_BASE + 7))
EC_COMPATIBILITY_PORT=$((RTC_PORT_BASE + 8))
EC_LEGACY_PORT=$((RTC_PORT_BASE + 9))
TURN_PORT=$((RTC_PORT_BASE + 10))
TURN_RELAY_PORTS="$((RTC_PORT_BASE + 11))-$((RTC_PORT_BASE + 18))"
# Where flutter-check listens for a peer that runs elsewhere.
: "${RTC_PEER_CONTROL_PORT:=$((RTC_PORT_BASE + 19))}"
# The host has one camera for every environment's Flutter peer, and only one
# of them can capture at a time: whoever runs a peer here holds this lock.
: "${RTC_CAMERA_LOCK:=/tmp/meteor-rtc-camera.lock}"
RTC_TCP_PORTS="$RTC_SYNAPSE_PORT $LEGACY_SYNAPSE_PORT $LEGACY_FEDERATION_PORT $LIVEKIT_PORT $LK_JWT_PORT $EC_MATRIX_2_0_PORT $EC_COMPATIBILITY_PORT $EC_LEGACY_PORT${RTC_TURN_TCP:+ $TURN_PORT}"

RTC_SERVER_NAME="localhost:$RTC_SYNAPSE_PORT"
LEGACY_SERVER_NAME="localhost:$LEGACY_FEDERATION_PORT"
RTC_HOMESERVER="http://127.0.0.1:$RTC_SYNAPSE_PORT"
LEGACY_HOMESERVER="http://127.0.0.1:$LEGACY_SYNAPSE_PORT"
LIVEKIT_URL="ws://127.0.0.1:$LIVEKIT_PORT"
LK_JWT_URL="http://127.0.0.1:$LK_JWT_PORT"
EC_MATRIX_2_0="http://127.0.0.1:$EC_MATRIX_2_0_PORT"
EC_COMPATIBILITY="http://127.0.0.1:$EC_COMPATIBILITY_PORT"
EC_LEGACY="http://127.0.0.1:$EC_LEGACY_PORT"
PULSE_SOCKET="$RTC_WORK/pulse/native"
RTC_LABEL="meteor-rtc=$RTC_PORT_BASE"
RTC_PREFIX="meteor-rtc-$RTC_PORT_BASE"
RTC_SFU_CONTAINER="$RTC_PREFIX-livekit"
export RTC_PORT_BASE RTC_WORK RTC_SFU_CONTAINER RTC_GUEST_BRIDGES RTC_TURN_TCP RTC_PEER_CONTROL_PORT RTC_CAMERA_LOCK RTC_SERVER_NAME LEGACY_SERVER_NAME RTC_HOMESERVER \
    LEGACY_HOMESERVER LIVEKIT_URL LK_JWT_URL EC_MATRIX_2_0 EC_COMPATIBILITY EC_LEGACY PULSE_SOCKET
