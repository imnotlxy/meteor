#!/usr/bin/env bash
# rtc.sh up|down|status|env|check|flutter-check|live-tests: a throwaway MatrixRTC
# environment on 127.0.0.1, see docs/calls.md.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
source "$here/env.sh"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

SERVICES="pulse rtc-synapse legacy-synapse livekit lk-jwt element-call${RTC_TURN_TCP:+ turn}"
PULSE_IMAGE="localhost/meteor-rtc-pulse:${PULSE_BASE_IMAGE##*:}"

ours() {
    podman ps -a --filter "label=$RTC_LABEL" --format '{{.Names}}'
}

running() {
    podman ps --filter "label=$RTC_LABEL" --filter status=running --format '{{.Names}}' | sort
}

all_up() {
    [ "$(running)" = "$(for s in $SERVICES; do echo "$RTC_PREFIX-$s"; done | sort)" ]
}

need_up() {
    all_up || { echo "the environment is not up; start it with: just rtc up" >&2; exit 1; }
}

down() {
    local names
    names=$(ours)
    if [ -n "$names" ]; then
        # shellcheck disable=SC2086
        podman rm -f -t 0 $names >/dev/null
    fi
    if [ -e "$RTC_WORK" ]; then
        # Containers wrote some of it under user namespace ids.
        podman unshare rm -rf "$RTC_WORK"
    fi
}

run() {
    local name=$1
    shift
    podman run -d --name "$RTC_PREFIX-$name" --label "$RTC_LABEL" --network host "$@" >/dev/null
}

# Runs a readiness check until it passes, failing at once when the container
# stops or the check fails with any other status than the one that means
# nothing answers yet: an answer that is an error means a broken service. The
# container is watched while each check runs, so a check that hangs ends with
# the container too.
wait_for() {
    local what=$1 container=$RTC_PREFIX-$2 not_yet=$3 watcher attempt finished status
    shift 3
    podman wait "$container" >/dev/null 2>&1 &
    watcher=$!
    for (( ; ; )); do
        "$@" >/dev/null 2>&1 &
        attempt=$!
        status=0
        wait -n -p finished "$watcher" "$attempt" || status=$?
        if [ "$finished" = "$watcher" ]; then
            stop "$attempt"
            echo "$what stopped; its log:" >&2
            podman logs --tail 40 "$container" >&2 || true
            return 1
        fi
        case $status in
            0)
                stop "$watcher"
                return 0
                ;;
            "$not_yet") ;;
            *)
                stop "$watcher"
                echo "$what is unhealthy: $* failed with $status; its log:" >&2
                podman logs --tail 40 "$container" >&2 || true
                return 1
                ;;
        esac
        sleep 0.2
    done
}

# SIGKILL, as a check killed before it has run its command is still a copy of
# this shell, which would run up's traps on any other signal.
stop() {
    kill -KILL "$1" 2>/dev/null || true
    wait "$1" 2>/dev/null || true
}

# The status of curl when the connection is refused, and of pactl when it
# cannot connect, for a service that has not opened its port or socket yet.
REFUSED=7
NO_SOUND_SERVER=1
# And of tcp_port_taken, for one that does not listen yet.
NOT_LISTENING=1

# With "not yet" statuses the checks wait for the services to come up; without
# them, for an environment found running, no answer means it is not up.
ready() {
    local refused=$REFUSED no_sound_server=$NO_SOUND_SERVER not_listening=$NOT_LISTENING
    if [ "${1:-}" = already ]; then
        refused=none no_sound_server=none not_listening=none
    fi
    wait_for "the sound server" pulse "$no_sound_server" env PULSE_SERVER="unix:$PULSE_SOCKET" pactl info &&
        wait_for Synapse rtc-synapse "$refused" curl -sf -o /dev/null "$RTC_HOMESERVER/health" &&
        wait_for Synapse legacy-synapse "$refused" curl -sf -o /dev/null "$LEGACY_HOMESERVER/health" &&
        wait_for LiveKit livekit "$refused" curl -sf -o /dev/null "http://127.0.0.1:$LIVEKIT_PORT/" &&
        wait_for lk-jwt-service lk-jwt "$refused" curl -sf -o /dev/null "$LK_JWT_URL/healthz" &&
        wait_for "Element Call" element-call "$refused" curl -sf -o /dev/null "$EC_MATRIX_2_0/config.json" &&
        wait_for "Element Call" element-call "$refused" curl -sf -o /dev/null "$EC_COMPATIBILITY/config.json" &&
        wait_for "Element Call" element-call "$refused" curl -sf -o /dev/null "$EC_LEGACY/config.json" &&
        { [ -z "$RTC_TURN_TCP" ] || wait_for "the TURN server" turn "$not_listening" tcp_port_taken "$TURN_PORT"; }
}

rfc1918() {
    local a b rest
    IFS=. read -r a b rest <<<"$1"
    [ "$a" = 10 ] || { [ "$a" = 172 ] && [ "$b" -ge 16 ] && [ "$b" -le 31 ]; } || { [ "$a" = 192 ] && [ "$b" = 168 ]; }
}

refuse_bridge() {
    echo "RTC_GUEST_BRIDGES: $*" >&2
    return 1
}

# Allows only the ports that lead to nothing but a guest of this host: a VM's
# tap, or a veth whose other end is in another network namespace. Anything
# stacked on another device, a bond, a VLAN or a NIC among them, is refused,
# whatever it leads to, rather than followed.
guest_port() {
    local bridge=$1 port=$2 lower kind netnsid
    if [[ $(readlink -f "/sys/class/net/$port") != /sys/devices/virtual/* ]]; then
        refuse_bridge "$bridge has the physical port $port, so it reaches beyond this host"
        return
    fi
    for lower in "/sys/class/net/$port"/lower_*; do
        [ -e "$lower" ] || continue
        refuse_bridge "the port $port of $bridge is stacked on ${lower##*/lower_}, so it may reach beyond this host"
        return
    done
    if ! read -r kind netnsid < <(ip -d -j link show dev "$port" |
        jq -r '.[0] | "\(.linkinfo.info_kind // "none") \(.link_netnsid // "none")"'); then
        refuse_bridge "cannot tell what the port $port of $bridge is"
        return
    fi
    case $kind in
        tun) ;;
        veth)
            if [ "$netnsid" = none ]; then
                refuse_bridge "the other end of the port $port of $bridge is in this host's namespace, where it may be bridged anywhere"
            fi
            ;;
        *) refuse_bridge "the port $port of $bridge is a ${kind/none/device of no known kind}, not a VM's tap or a container's veth" ;;
    esac
}

# Whether a route sends anything that leaves this host by the interface, in
# any routing table. A default route whose device cannot be told counts as
# one, and so does a failed query.
default_route_by() {
    local family routes leaves
    for family in -4 -6; do
        routes=$(ip "$family" -j route show table all) || return 0
        leaves=$(jq -r --arg dev "$1" '
            any(.[]; (.dst == "default" or .dst == "0.0.0.0/0" or .dst == "::/0")
                and (.type // "unicast") == "unicast"
                and (.dev == $dev or any(.nexthops[]?; .dev == $dev) or (.dev == null and (.nexthops // []) == [])))' <<<"$routes") ||
            return 0
        [ "$leaves" = false ] || return 0
    done
    return 1
}

# Sets GUEST_INTERFACES and GUEST_ADDRESSES from RTC_GUEST_BRIDGES, refusing
# any interface that could reach beyond this host and its own guests: one that
# is no bridge or is itself a port, one with any port but a guest's, one a
# default route leaves by, one with an IPv4 address outside the private ranges
# or an IPv6 address beyond its link.
GUEST_INTERFACES=()
GUEST_ADDRESSES=()
guest_bridges() {
    local name info port family address scope
    local -a names ports addresses
    IFS=, read -ra names <<<"$RTC_GUEST_BRIDGES"
    for name in "${names[@]}"; do
        [ -n "$name" ] || continue
        if ! [[ $name =~ ^[A-Za-z0-9_.-]+$ ]] || [ ! -d "/sys/class/net/$name" ]; then
            refuse_bridge "there is no interface $name"
            return
        fi
        info=$(ip -d -j link show dev "$name" | jq -r '.[0] | "\(.linkinfo.info_kind // "none") \(.master // "none")"') ||
            info="unknown none"
        if [ "${info% *}" != bridge ]; then
            refuse_bridge "$name is not a bridge"
            return
        fi
        if [ "${info#* }" != none ]; then
            refuse_bridge "$name is a port of ${info#* }"
            return
        fi
        ports=()
        for port in "/sys/class/net/$name"/brif/* "/sys/class/net/$name"/lower_*; do
            [ -e "$port" ] || continue
            port=${port##*/}
            ports+=("${port#lower_}")
        done
        for port in "${ports[@]}"; do
            guest_port "$name" "$port" || return
        done
        if default_route_by "$name"; then
            refuse_bridge "a default route leaves by $name, or the routes could not be read"
            return
        fi
        if ! mapfile -t addresses < <(ip -j addr show dev "$name" | jq -r '.[0].addr_info[] | "\(.family) \(.local) \(.scope)"'); then
            refuse_bridge "cannot read the addresses of $name"
            return
        fi
        local found=
        for address in "${addresses[@]}"; do
            read -r family address scope <<<"$address"
            if [ "$family" = inet6 ]; then
                if [ "$scope" != link ]; then
                    refuse_bridge "$name has the IPv6 address $address, which reaches beyond its link"
                    return
                fi
                continue
            fi
            if [ "$family" != inet ] || ! rfc1918 "$address"; then
                refuse_bridge "$address of $name is not a private (RFC 1918) address"
                return
            fi
            GUEST_ADDRESSES+=("$address")
            found=1
        done
        if [ -z "$found" ]; then
            refuse_bridge "$name has no IPv4 address"
            return
        fi
        GUEST_INTERFACES+=("$name")
    done
}

# What LiveKit's UDP media binds and offers as ICE candidates.
media_interfaces() {
    local IFS=,
    echo "lo${GUEST_INTERFACES[*]:+,${GUEST_INTERFACES[*]}}"
}

# Where LiveKit's signalling listens: guests reach it there without tunnels
# through their own ssh servers, which do not all survive one.
guest_reachable() {
    local IFS=,
    echo "127.0.0.1${GUEST_ADDRESSES[*]:+,${GUEST_ADDRESSES[*]}}"
}

media_networks() {
    local address networks=127.0.0.1/32
    for address in "${GUEST_ADDRESSES[@]}"; do
        networks+=",$address/32"
    done
    echo "$networks"
}

# A node IP given in the configuration replaces the address of every
# candidate, so with guest bridges LiveKit has to find it itself, which would
# also have it ask public STUN servers for its own address, were it not for
# ICE lite.
candidate_addresses() {
    if [ ${#GUEST_ADDRESSES[@]} -eq 0 ]; then
        echo "  node_ip: 127.0.0.1"
    else
        echo "  use_ice_lite: true"
    fi
}

# LiveKit hands its clients the TURN server, which relays from 127.0.0.1 to
# LiveKit's loopback candidate.
turn_servers() {
    if [ -n "$RTC_TURN_TCP" ]; then
        echo "  turn_servers: [{host: 127.0.0.1, port: $TURN_PORT, protocol: tcp, username: meteor, credential: $TURN_SECRET}]"
    fi
}

tcp_port_taken() {
    ss -Hltn "sport = :$1" | grep -q .
}

udp_port_taken() {
    ss -Hlun "sport = :$1" | grep -q .
}

# The settings both homeservers share: open registration and no rate limits,
# for scripts that make users and rooms as they go.
synapse_common() {
    cat <<YAML
enable_registration: true
enable_registration_without_verification: true
report_stats: false
trusted_key_servers: []
suppress_key_server_warning: true
rc_message: {per_second: 1000, burst_count: 1000}
rc_room_creation: {per_second: 1000, burst_count: 1000}
rc_registration: {per_second: 1000, burst_count: 1000}
rc_login: {address: {per_second: 1000, burst_count: 1000}, account: {per_second: 1000, burst_count: 1000}, failed_attempts: {per_second: 1000, burst_count: 1000}}
rc_joins: {local: {per_second: 1000, burst_count: 1000}}
rc_delayed_event_mgmt: {per_second: 1000, burst_count: 1000}
YAML
}

write_configs() {
    mkdir -p "$RTC_WORK"/{rtc-synapse,legacy-synapse,livekit,element-call,pulse}
    local lk_key=meteor lk_secret as_token hs_token
    lk_secret=$(openssl rand -hex 24)
    TURN_SECRET=$(openssl rand -hex 16)
    as_token=$(openssl rand -hex 16)
    hs_token=$(openssl rand -hex 16)

    cat > "$RTC_WORK/rtc-synapse/lk-jwt.yaml" <<YAML
id: lk-jwt
as_token: "$as_token"
hs_token: "$hs_token"
sender_localpart: _lk_jwt_service
namespaces: {users: [{exclusive: false, regex: ".*"}]}
url: null
io.element.msc4502.scopes: ["urn:matrix:client:io.element.msc4502:rooms:is_joined"]
io.element.msc4512.proxy_prefix: rtc/livekit
io.element.msc4512.proxy_url: "$LK_JWT_URL"
YAML
    {
        synapse_common
        cat <<YAML
listeners:
  - {port: $RTC_SYNAPSE_PORT, bind_addresses: [127.0.0.1], type: http, tls: false, resources: [{names: [client, federation]}]}
federation_domain_whitelist: []
max_event_delay_duration: 24h
app_service_config_files: [/data/lk-jwt.yaml]
experimental_features:
  msc3266_enabled: true
  msc4075_enabled: true
  msc4143_enabled: true
  msc4186_enabled: true
  msc4222_enabled: true
  msc4354_enabled: true
  msc4502_enabled: true
  msc4512_enabled: true
matrix_rtc:
  transports:
    - {type: m.livekit, url: "$LIVEKIT_URL"}
    - {type: livekit, url: "$LIVEKIT_URL"}
YAML
    } > "$RTC_WORK/rtc-synapse/meteor-rtc.yaml"

    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=localhost \
        -keyout "$RTC_WORK/legacy-synapse/tls.key" -out "$RTC_WORK/legacy-synapse/tls.crt" 2>/dev/null
    {
        synapse_common
        cat <<YAML
listeners:
  - {port: $LEGACY_SYNAPSE_PORT, bind_addresses: [127.0.0.1], type: http, tls: false, resources: [{names: [client]}]}
  - {port: $LEGACY_FEDERATION_PORT, bind_addresses: [127.0.0.1], type: http, tls: true, resources: [{names: [federation]}]}
tls_certificate_path: /data/tls.crt
tls_private_key_path: /data/tls.key
federation_domain_whitelist: []
public_baseurl: "$LEGACY_HOMESERVER/"
extra_well_known_client_content:
  org.matrix.msc4143.rtc_foci: [{type: livekit, livekit_service_url: "$LK_JWT_URL"}]
YAML
    } > "$RTC_WORK/legacy-synapse/meteor-rtc.yaml"

    cat > "$RTC_WORK/livekit/livekit.yaml" <<YAML
port: $LIVEKIT_PORT
bind_addresses: [$(guest_reachable)]
rtc:
  # No ICE over TCP: LiveKit gives that listener no address, so it would take
  # every one. The UDP mux binds each address that passes these filters, so
  # only the loopback one and those of RTC_GUEST_BRIDGES.
  tcp_port: 0
  udp_port: $LIVEKIT_UDP_PORT
  interfaces: {includes: [$(media_interfaces)]}
  ips: {includes: [$(media_networks)]}
  use_external_ip: false
$(candidate_addresses)
  enable_loopback_candidate: true
$(turn_servers)
room: {auto_create: false}
keys: {$lk_key: $lk_secret}
webhook: {api_key: $lk_key, urls: ["$LK_JWT_URL/sfu_webhook"]}
logging: {level: info}
YAML

    cat > "$RTC_WORK/lk-jwt.env" <<ENV
LIVEKIT_URL=$LIVEKIT_URL
LIVEKIT_KEY=$lk_key
LIVEKIT_SECRET=$lk_secret
LIVEKIT_JWT_BIND=127.0.0.1:$LK_JWT_PORT
LIVEKIT_FULL_ACCESS_HOMESERVERS=$RTC_SERVER_NAME,$LEGACY_SERVER_NAME
LIVEKIT_HS_SERVER_NAME=$RTC_SERVER_NAME
LIVEKIT_AS_TOKEN=$as_token
LIVEKIT_HS_TOKEN=$hs_token
LIVEKIT_CS_API_URL_OVERRIDES=$RTC_SERVER_NAME=$RTC_HOMESERVER
LIVEKIT_INSECURE_SKIP_VERIFY_TLS=YES_I_KNOW_WHAT_I_AM_DOING
ENV

    local name mode homeserver server_name extra port blocks=""
    for name in matrix_2_0 compatibility legacy; do
        mode=$name homeserver=$RTC_HOMESERVER server_name=$RTC_SERVER_NAME extra=""
        case $name in
            matrix_2_0) port=$EC_MATRIX_2_0_PORT ;;
            compatibility) port=$EC_COMPATIBILITY_PORT ;;
            legacy)
                port=$EC_LEGACY_PORT mode=compatibility homeserver=$LEGACY_HOMESERVER server_name=$LEGACY_SERVER_NAME
                extra=",\"livekit\":{\"livekit_service_url\":\"$LK_JWT_URL\"}"
                ;;
        esac
        echo "{\"default_server_config\":{\"m.homeserver\":{\"base_url\":\"$homeserver\",\"server_name\":\"$server_name\"}},\"matrix_rtc_mode\":\"$mode\"$extra}" \
            > "$RTC_WORK/element-call/$name.json"
        blocks+="server {
    listen 127.0.0.1:$port;
    root /app;
    location / { try_files \$uri \$uri/ /index.html; }
    location = /config.json { alias /config/$name.json; default_type application/json; }
}
"
    done
    echo "$blocks" > "$RTC_WORK/element-call/default.conf"
    # Element Call's nginx runs as an unprivileged user of the container.
    chmod 755 "$RTC_WORK" "$RTC_WORK/element-call"
    chmod 644 "$RTC_WORK"/element-call/*
}

synapse() {
    local name=$1
    podman run --rm -v "$RTC_WORK/$name:/data:Z" -e SYNAPSE_SERVER_NAME="$2" \
        -e SYNAPSE_REPORT_STATS=no "$SYNAPSE_IMAGE" generate >/dev/null
    run "$name" -v "$RTC_WORK/$name:/data:Z" --entrypoint python "$SYNAPSE_IMAGE" \
        -m synapse.app.homeserver --config-path=/data/homeserver.yaml --config-path=/data/meteor-rtc.yaml
}

preflight() {
    local tool port
    for tool in openssl ss curl pactl; do
        command -v "$tool" >/dev/null || { echo "up needs $tool" >&2; return 1; }
    done
    for port in $RTC_TCP_PORTS; do
        if tcp_port_taken "$port"; then
            echo "TCP port $port is taken; choose other ports with RTC_PORT_BASE" >&2
            return 1
        fi
    done
    if udp_port_taken "$LIVEKIT_UDP_PORT"; then
        echo "UDP port $LIVEKIT_UDP_PORT is taken; choose other ports with RTC_PORT_BASE" >&2
        return 1
    fi
}

# Takes down whatever a failed or interrupted start left, keeping its status.
roll_back() {
    local status=$?
    trap - EXIT INT TERM
    echo "up did not finish; removing what it started" >&2
    down || true
    exit "$status"
}

start() {
    if ! podman image exists "$PULSE_IMAGE"; then
        podman build -q --build-arg "BASE=$PULSE_BASE_IMAGE" -t "$PULSE_IMAGE" "$here/pulse" >/dev/null
    fi
    write_configs
    media_networks >"$RTC_WORK/media-networks"

    run pulse --userns=keep-id --user "$(id -u):$(id -g)" -e HOME=/tmp \
        -v "$RTC_WORK/pulse:/run/pulse:Z" -v "$here/pulse/rtc.pa:/etc/pulse/rtc.pa:ro,Z" \
        "$PULSE_IMAGE" pulseaudio --daemonize=no --use-pid-file=no --exit-idle-time=-1 --disallow-exit \
        --log-target=stderr -n -F /etc/pulse/rtc.pa

    synapse rtc-synapse "$RTC_SERVER_NAME"
    synapse legacy-synapse "$LEGACY_SERVER_NAME"

    run livekit -v "$RTC_WORK/livekit:/config:ro,Z" "$LIVEKIT_IMAGE" --config /config/livekit.yaml
    run lk-jwt --env-file "$RTC_WORK/lk-jwt.env" "$LK_JWT_IMAGE"
    run element-call -v "$RTC_WORK/element-call:/config:ro,Z" \
        -v "$RTC_WORK/element-call/default.conf:/etc/nginx/conf.d/default.conf:ro,Z" "$ELEMENT_CALL_IMAGE"
    # The relay only sends UDP to 127.0.0.1, where LiveKit's candidate is:
    # coturn knows no per-port rule, but no more than a process of this host
    # could reach anyway, and nothing over TCP, such as ssh.
    if [ -n "$RTC_TURN_TCP" ]; then
        run turn "$TURN_IMAGE" -n --no-cli --log-file=stdout --listening-ip=127.0.0.1 --relay-ip=127.0.0.1 \
            --listening-port="$TURN_PORT" --min-port="${TURN_RELAY_PORTS%-*}" --max-port="${TURN_RELAY_PORTS#*-}" \
            --no-udp --no-tls --no-dtls --no-stun --no-tcp-relay --no-multicast-peers --allow-loopback-peers \
            --denied-peer-ip=0.0.0.0-255.255.255.255 --denied-peer-ip=::-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff \
            --allowed-peer-ip=127.0.0.1 \
            --lt-cred-mech --realm=meteor --user="meteor:$TURN_SECRET"
    fi

    ready
}

up() {
    guest_bridges
    # Running containers are only up once they answer, and an earlier start
    # may have been cut short before they did.
    if all_up && [ -d "$RTC_WORK" ] && [ "$(cat "$RTC_WORK/media-networks" 2>/dev/null)" = "$(media_networks)" ]; then
        if ready already; then
            echo "already up"
            return
        fi
        echo "starting anew" >&2
    fi
    down
    preflight
    trap roll_back EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    start
    trap - EXIT INT TERM
    echo up
}

# Outside the Cargo workspace on purpose, see probe/Cargo.toml.
RTC_PROBE="$here/../../build/rtc-probe/release/meteor-rtc-probe"
export RTC_PROBE
build_probe() {
    cargo build --quiet --release --manifest-path "$here/probe/Cargo.toml" --target-dir "$here/../../build/rtc-probe"
}

# The Flutter peer replaces the debug bundle of the app, as `flutter test -d
# linux` does.
build_flutter_peer() {
    (cd "$here/../.." && flutter build linux --debug -t tool/rtc/flutter_peer.dart >"$RTC_WORK/flutter-peer-build.log" 2>&1) || {
        echo "the Flutter peer did not build, see $RTC_WORK/flutter-peer-build.log" >&2
        return 1
    }
    RTC_FLUTTER_PEER=$(ls "$here"/../../build/linux/*/debug/bundle/meteor)
    export RTC_FLUTTER_PEER
}

# A headless sway of its own for the Flutter peer's window. Its socket is
# handed over as an absolute WAYLAND_DISPLAY, so that the peer keeps the
# user's XDG_RUNTIME_DIR, which podman needs.
start_display() {
    local runtime="$RTC_WORK/display"
    rm -rf "$runtime"
    mkdir -m 700 "$runtime"
    cat >"$runtime/sway.conf" <<CONF
output HEADLESS-1 resolution 1280x720 scale 1
exec sh -c 'echo "\$WAYLAND_DISPLAY" >"$runtime/display.new" && mv "$runtime/display.new" "$runtime/display"'
CONF
    XDG_RUNTIME_DIR=$runtime WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 WLR_RENDERER=pixman \
        sway -c "$runtime/sway.conf" >"$runtime/sway.log" 2>&1 &
    DISPLAY_PID=$!
    until [ -s "$runtime/display" ]; do
        kill -0 "$DISPLAY_PID" 2>/dev/null || { echo "sway did not start, see $runtime/sway.log" >&2; return 1; }
        sleep 0.1
    done
    WAYLAND_DISPLAY="$runtime/$(cat "$runtime/display")"
    export WAYLAND_DISPLAY GDK_BACKEND=wayland
    unset DISPLAY
}

# A session bus of the Flutter peer's own: on the user's, it would hand itself
# over to any other Meteor running there, such as another environment's peer,
# and quit. Only the peer gets it, as podman needs the user's. The bus is a
# child of this script, so that stop_peer_surroundings can reap it.
start_peer_bus() {
    local address_pipe="$RTC_WORK/peer-bus-address"
    rm -f "$address_pipe"
    mkfifo "$address_pipe"
    dbus-daemon --session --nofork --nopidfile --address="unix:tmpdir=$RTC_WORK" --print-address=1 >"$address_pipe" &
    PEER_BUS_PID=$!
    if ! read -r RTC_PEER_BUS <"$address_pipe"; then
        rm -f "$address_pipe"
        echo "the Flutter peer's session bus did not start" >&2
        return 1
    fi
    rm -f "$address_pipe"
    export RTC_PEER_BUS
}

# Stops the display and the session bus the Flutter peer had, and waits for
# them to be gone.
stop_peer_surroundings() {
    local pid
    for pid in ${DISPLAY_PID:-} ${PEER_BUS_PID:-}; do
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    done
}

print_env() {
    cat <<ENV
export RTC_HOMESERVER=$RTC_HOMESERVER
export RTC_SERVER_NAME=$RTC_SERVER_NAME
export LEGACY_HOMESERVER=$LEGACY_HOMESERVER
export LEGACY_SERVER_NAME=$LEGACY_SERVER_NAME
export LIVEKIT_URL=$LIVEKIT_URL
export LK_JWT_URL=$LK_JWT_URL
export EC_MATRIX_2_0=$EC_MATRIX_2_0
export EC_COMPATIBILITY=$EC_COMPATIBILITY
export EC_LEGACY=$EC_LEGACY
export PULSE_SERVER=unix:$PULSE_SOCKET
export RTC_GUEST_ADDRESSES="${GUEST_ADDRESSES[*]}"
ENV
}

case "${1:-}" in
    up) up ;;
    down) down ;;
    status)
        names=$(running)
        echo "${names:-down}"
        ;;
    env)
        guest_bridges
        print_env
        ;;
    probe)
        shift
        build_probe
        exec "$RTC_PROBE" "$@"
        ;;
    check)
        shift
        need_up
        build_probe
        [ -d "$here/node_modules" ] || (cd "$here" && npm ci --silent --no-audit --no-fund)
        exec node "$here/check.mjs" "$@"
        ;;
    flutter-check)
        shift
        need_up
        guest_bridges
        export RTC_GUEST_ADDRESSES="${GUEST_ADDRESSES[*]}"
        build_probe
        build_flutter_peer
        [ -d "$here/node_modules" ] || (cd "$here" && npm ci --silent --no-audit --no-fund)
        trap stop_peer_surroundings EXIT
        start_display
        start_peer_bus
        node "$here/flutter-check.mjs" "$@"
        ;;
    live-tests)
        shift
        need_up
        build_probe
        build_flutter_peer
        [ -d "$here/node_modules" ] || (cd "$here" && npm ci --silent --no-audit --no-fund)
        trap stop_peer_surroundings EXIT
        start_display
        start_peer_bus
        eval "$(print_env)"
        (cd "$here/../.." && cargo nextest run -p meteor-matrix --run-ignored only \
            -E "test(/ops::calls_(media_)?live_tests::.*${1:-}/)")
        ;;
    "" | -h | --help | help)
        sed -n '2,3p' "$0" | sed 's/^# \{0,1\}//'
        ;;
    *)
        echo "usage: $0 up|down|status|env|probe <args>|check|flutter-check [matrix_2_0|compatibility|legacy...]|live-tests [filter]" >&2
        exit 64
        ;;
esac
