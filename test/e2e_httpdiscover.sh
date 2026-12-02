#!/bin/sh
# L5 for the 2026-07-28 "discover" lifecycle over streamable HTTP (rmcp 3.10, #1397): a server-to-client request such as
# `roots()` is refused there, and the generated server turns the refusal into an ordinary tool error. A curl client
# cannot answer a server request, so this checks the refusal is prompt (no hang) and carries rmcp's reason; the success
# path of roots, elicitation and sampling is covered over stdio by test_roots.rb, test_elicitation.rb and test_sampling.rb.
# The 2026-07-28 transport also wants the MCP-Protocol-Version, Mcp-Method and (for tools/call) Mcp-Name headers.
# Needs curl.   usage: sh test/e2e_httpdiscover.sh [CRATE_DIR]      (default /tmp/httpdiscover-out)
set -eu
dir=${1:-/tmp/httpdiscover-out}
port=18766
url="http://127.0.0.1:$port/mcp"
accept='Accept: application/json, text/event-stream'
ctype='Content-Type: application/json'
version='2026-07-28'
proto="MCP-Protocol-Version: $version"
meta='"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}'

bin=
for candidate in "${CARGO_TARGET_DIR:-$dir/target}/debug/httpdiscover" "$dir/target/debug/httpdiscover"; do
  if [ -x "$candidate" ]; then bin=$candidate; break; fi
done
[ -n "$bin" ] || { echo "FAIL: no httpdiscover binary under ${CARGO_TARGET_DIR:-$dir/target}/debug or $dir/target/debug"; exit 1; }

"$bin" &
pid=$!
trap 'kill $pid 2>/dev/null || true' EXIT
i=0
until curl -s -o /dev/null "$url" 2>/dev/null; do
  i=$((i + 1)); [ $i -gt 100 ] && { echo "FAIL: server did not start"; exit 1; }
  sleep 0.1
done

post() { curl -s --max-time 5 -X POST "$url" -H "$accept" -H "$ctype" "$@" || true; }

discover=$(post -H "$proto" -H "Mcp-Method: server/discover" -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"server/discover\",\"params\":{$meta}}")
call=$(post -H "$proto" -H "Mcp-Method: tools/call" -H "Mcp-Name: summarize_roots" -d "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"summarize_roots\",\"arguments\":{\"tag\":\"t\"},$meta}}")
nometa=$(post -H "$proto" -H "Mcp-Method: tools/call" -H "Mcp-Name: summarize_roots" -d '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"summarize_roots","arguments":{"tag":"t"}}}')
printf '%s\n%s\n%s\n' "$discover" "$call" "$nometa" | cut -c1-260

fail() { echo "FAIL: $1"; exit 1; }
has() { printf '%s\n' "$1" | grep -qF -- "$2" || fail "should contain: $2"; }
has "$discover" '"name":"httpdiscover"'
has "$call" '"isError":true'
has "$call" 'server-to-client requests are not allowed'
has "$nometa" 'missing or has malformed required fields'
echo "OK: httpdiscover refuses a server-to-client request on the discover lifecycle with a tool error, and a call without _meta with invalid params"
