# What the scripts here share. Everything has a default but the build under test.
: "${ENGINE:=podman}"
: "${WORK:=${TMPDIR:-/tmp}/element-interop}"
: "${SYNAPSE_IMAGE:=docker.io/matrixdotorg/synapse:v1.164.2}"
: "${ELEMENT_IMAGE:=docker.io/vectorim/element-web:v1.12.33}"
: "${SYNAPSE_NAME:=element-interop-synapse}"
: "${ELEMENT_NAME:=element-interop-web}"
: "${SYNAPSE_PORT:=8491}"
: "${ELEMENT_PORT:=8492}"
: "${SERVER_NAME:=interop.test}"
export ENGINE WORK SYNAPSE_PORT ELEMENT_PORT SERVER_NAME
mkdir -p "$WORK"
