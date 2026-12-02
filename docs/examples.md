# Examples

The example servers that ship with the repository.

_See also: [README](../README.md)._

| File | Shows |
|------|-------|
| `add.rbst`, `arith.rbst` | a minimal server; checked integer arithmetic and Ruby rounding |
| `textkit.rbst` | string tools |
| `listkit.rbst` | lists, nil-able values, `case`, character methods, blocks, guard clauses, ranges, slicing |
| `notekit.rbst` | annotations, field constraints, optional fields, `instructions`, a prompt, a resource |
| `formkit.rbst` | list fields with size limits, a nested object, defaults, `format` |
| `httpdiscover.rbst` | a server-to-client request (`roots()`) refused on the 2026-07-28 discover lifecycle over streamable HTTP, as a tool error |
| `httpkit.rbst` | the same kind of server over streamable HTTP (`transport :http, port: N`) |
| `httpauth.rbst` | streamable HTTP behind a bearer token (`transport :http, auth_setting:`) |
| `httpoauth.rbst` | streamable HTTP as an OAuth 2.1 resource server (`transport :http, oauth_issuer:`) |
| `guide.rbst` | a server with no tools: only a prompt and a resource; server info, a two-message prompt, icons |
| `jsonkit.rbst` | a binding's own type (`Json::Value`) as a tool field, a local and a structured result |
| `taskkit.rbst` | tasks: `task: true` returns a task handle to clients that declared the extension |
| `contentkit.rbst` | image, audio, resource-link and embedded-resource blocks in tool results |
| `pathkit.rbst` | resource templates with `{+path}`, `{a,b}`, `{x*}` and `{?q,limit}` |
| `livekit.rbst` | resource subscriptions and update / list_changed notifications from tools |
| `pagekit.rbst` | paged lists (`page_size:`) |
| `configkit.rbst` | settings from the environment: required, defaulted, optional and secret |
| `schemakit.rbst` | a hand-written `input_schema:` checked against the fields |
| `apikit.rbst` | settings, a secret and an HTTP client binding calling a local API |
| `shopkit.rbst` | one tool per operation of an OpenAPI document (`shopkit.openapi.json`), with settings for the address and the key |
| `mapkit.rbst` | typed maps: `map(:i64)`, `map(list(:string))`, `map(:Member)` and `map(map(:i64))` as input and output; `tally`, `fetch`, `merge`, `select` |
| `statkit.rbst` | structured output: `output` structs, nested outputs, `result(...)` |
| `logkit.rbst` | a tool body that sends `log(level, message)` under `feature :logging` (deprecated by SEP-2577) |
| `rootskit.rbst` | roots: `feature :roots` and a body's `roots()` asking the client for its roots (deprecated by SEP-2577) |
| `samplingkit.rbst` | sampling: `feature :sampling` and a body's `sample(prompt, max_tokens:, ...)` asking the client's LLM (deprecated by SEP-2577) |
| `elicitation.rbst` | elicitation: a body asks the client for input with `elicit(message, schema: {...})` and reads the action and content |
| `webkit.rbst` | a request guard written in Ruby with helpers and the `Html`, `Url` and `Net` bindings |
| `webpeek.rbst` | fetch and read pages with curl through `cmd_fn`, no guard |
| `fetchkit.rbst` | the same job with hand-written Rust for the guard (`examples/rust/guard.rs`) |
| `bindings.rbst`, `injected.rbst`, `hooked.rbst`, `exec.rbst` | bindings, inline Rust, a Rust file, subprocesses |

`webpeek.rbst` has no address guard, so use it only where reaching private addresses is fine. `webkit.rbst`
and `fetchkit.rbst` refuse non-public addresses, pin curl to the address they checked, and label results as
untrusted content.
