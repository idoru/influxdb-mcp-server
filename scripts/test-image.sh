#!/usr/bin/env bash
# Smoke-test a built container image with the hardening flags from the README.
# Needs Docker, curl and jq, but no InfluxDB. Only containers started here are
# removed.
set -euo pipefail
cd "$(dirname "$0")/.."

image="${1:?usage: scripts/test-image.sh <image>}"
version="$(jq -r .version package.json)"
flags=(--read-only --cap-drop=ALL --security-opt=no-new-privileges)
init='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"image-test","version":"1.0.0"}}}'

INFLUXDB_TOKEN="$(openssl rand -hex 32)"
MCP_AUTH_TOKEN="$(openssl rand -hex 32)"
export INFLUXDB_TOKEN MCP_AUTH_TOKEN

container=""
cleanup() {
  if [[ -n "$container" ]]; then
    docker rm --force "$container" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  if [[ -n "$container" ]]; then
    docker logs "$container" >&2 || true
  fi
  exit 1
}

user="$(docker image inspect --format '{{.Config.User}}' "$image")"
[[ "$user" == "node" ]] || fail "image runs as '${user:-root}', expected 'node'"
echo "ok: runs as node"

stdout="$(printf '%s\n' "$init" | timeout 60 docker run --rm -i "${flags[@]}" -e INFLUXDB_TOKEN "$image")" ||
  fail "stdio server exited with an error"
jq -es --arg version "$version" \
  'length == 1 and .[0].id == 1 and .[0].result.serverInfo.version == $version' \
  <<<"$stdout" >/dev/null || fail "unexpected stdio output: $stdout"
echo "ok: stdio initialize reports version $version"

if output="$(timeout 60 docker run --rm "${flags[@]}" -e INFLUXDB_TOKEN "$image" --http 3000 --host 0.0.0.0 2>&1)"; then
  fail "HTTP server started without MCP_AUTH_TOKEN"
fi
[[ "$output" == *"Refusing to listen on non-loopback host"* ]] || fail "unexpected startup error: $output"
echo "ok: HTTP refuses to start without MCP_AUTH_TOKEN"

container="$(docker run --detach "${flags[@]}" -p 127.0.0.1::3000 \
  -e INFLUXDB_TOKEN -e MCP_AUTH_TOKEN "$image" --http 3000 --host 0.0.0.0)"
address="$(docker port "$container" 3000/tcp)" || fail "HTTP container is not running"

post() {
  curl --silent --show-error --max-time 10 "http://${address}/mcp" \
    -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" \
    --data "$init" "$@"
}

for _ in {1..30}; do
  curl --silent --output /dev/null --max-time 2 "http://${address}/mcp" && break
  sleep 1
done

status="$(post --output /dev/null --write-out '%{http_code}')" || fail "HTTP server is not reachable"
[[ "$status" == "401" ]] || fail "HTTP without a token returned $status, expected 401"
echo "ok: HTTP rejects requests without a token"

body="$(post --fail -H @- <<<"Authorization: Bearer ${MCP_AUTH_TOKEN}")" ||
  fail "authenticated HTTP initialize failed"
sed -n 's/^data: //p' <<<"$body" | jq -es --arg version "$version" \
  'length == 1 and .[0].result.serverInfo.version == $version' >/dev/null ||
  fail "unexpected HTTP response: $body"
echo "ok: HTTP initialize succeeds with a token"
