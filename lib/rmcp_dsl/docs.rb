# frozen_string_literal: true

module RmcpDsl
  # Single-sentence documentation for every DSL call and keyword, plus fixed
  # string choices not representable in SIG (e.g. `audience:`). Shared by the
  # generated skill, completion, and hover. Enforced by test/test_dsl_completeness.rb.
  module Docs
    # call name => description
    CALLS = {
      mcp: "Top-level server declaration; sets the server name, version, transport, and handlers.",
      fragment: "Top-level wrapper for files included via `use_dsl` (`fragment dsl: :mcp do`); accepts any `mcp` declaration except `transport`.",
      params: "Typed argument struct for a tool, prompt, or resource template; every declared `params` must be referenced.",
      output: "Typed structured return type for a tool; emits JSON and a JSON output schema.",
      field: "Field of a `params` or `output` struct, with a snake_case name and type (e.g. `:string`, `:i32`, `list(...)`, `map(...)`).",
      tool: "MCP tool callable by the model; its `body` returns text, content blocks, or `result(...)` for structured output.",
      helper: "Typed helper function callable from tool bodies and later helpers; unused helpers are rejected.",
      prompt: "MCP prompt template returning a user message (text or content blocks) or a sequence of `message` blocks.",
      resource: "Readable content exposed at a URI; URIs with {placeholders} define a resource template.",
      body: "Restricted Ruby block that computes the result of a tool, prompt message, or resource.",
      message: "Single `:user` or `:assistant` turn in a multi-message prompt, used instead of `body`.",
      complete: "Completion handler for prompt or resource template arguments; receives the argument name and typed prefix.",
      transport: "Server transport protocol: standard I/O (`:stdio`) or streamable HTTP (`:http`).",
      rust_crate: "Adds a Cargo crate dependency (name and version) to the generated server for injected Rust.",
      rust_item: "Injects raw Rust items into the generated crate without type checking; emits a compiler notice.",
      rust_fn: "Declares the signature of a Rust function callable from bodies via `rust(:name, ...)`.",
      use_bindings: "Loads `bindings/<name>.rb` (sibling to the DSL file) or a built-in `r2r-core` binding (e.g. `:jiff`) as `Module.method`.",
      use_dsl: "Includes declarations from a relative `fragment dsl: :mcp` file in place.",
      setting: "Configuration value read from an environment variable at startup and accessed in bodies via `setting(:name)`.",
      openapi: "Generates one tool per operation from a sibling OpenAPI 3.0/3.1 spec, validated at compile time.",
      rust_file: "Copies a sibling `.rs` file into the generated crate as a module usable by `rust_fn`.",
      file: "Registers a sibling file read at runtime via `file_text(:name)` or `file_path(:name)`; Python entries are validated.",
      cmd_fn: "Subprocess function running a program directly (no shell) with fixed arguments and returning stdout as a string.",
      script_fn: "Inline script function executed by an interpreter (e.g. `python3`, `ruby`) and returning stdout as a string.",
      feature: "Enables an optional backend capability (e.g. `:logging`, `:roots`, `:sampling`) and its gated body built-ins."
    }.freeze

    # [call name, keyword name] => description
    KEYWORDS = {
      %i[tool meta] => "Static `_meta` JSON object literal attached to the tool; keys must use a reverse-DNS prefix (e.g. `com.example/`).",
      %i[prompt meta] => "Static `_meta` JSON object literal attached to the prompt; keys must use a reverse-DNS prefix (e.g. `com.example/`).",
      %i[resource meta] => "Static `_meta` JSON object literal attached to the resource; keys must use a reverse-DNS prefix (e.g. `com.example/`).",
      %i[mcp version] => "Server semver version (e.g. `\"0.1.0\"`) reported to MCP clients.",
      %i[mcp instructions] => "Server-level usage instructions provided to the model.",
      %i[mcp title] => "Human-readable display title shown by clients instead of the server name.",
      %i[mcp description] => "Short summary of what the server does.",
      %i[mcp website_url] => "HTTP or HTTPS URL for the server's documentation or homepage.",
      %i[fragment dsl] => "Target DSL dialect for this fragment; must be `:mcp`.",
      %i[mcp icon] => "Server icon as an `http://`, `https://`, or `data:` URI.",

      %i[field description] => "Field description included in the JSON Schema; specify valid values and constraints for the model.",
      %i[field optional] => "When true, callers may omit the field and bodies receive a nilable value; mutually exclusive with `default:`.",
      %i[field default] => "Fallback value used when the caller omits the field; list fields take a literal array such as `[]`.",
      %i[field min] => "Inclusive minimum value for `:i32`, `:i64`, or `:f64` fields (must be an integer for integer types).",
      %i[field max] => "Inclusive maximum value for `:i32`, `:i64`, or `:f64` fields; must be >= `min:`.",
      %i[field exclusive_min] => "Strict lower bound (`value > exclusive_min`) for `:i32`, `:i64`, or `:f64` fields.",
      %i[field exclusive_max] => "Strict upper bound (`value < exclusive_max`) for `:i32`, `:i64`, or `:f64` fields.",
      %i[field multiple_of] => "Positive integer divisor the value must be a multiple of (`:i32` and `:i64` fields only).",
      %i[field min_length] => "Minimum character length for a `:string` field, enforced at runtime.",
      %i[field max_length] => "Maximum character length for a `:string` field; must be >= `min_length:`.",
      %i[field pattern] => "Rust regular expression that a `:string` field must match, enforced at runtime.",
      %i[field enum] => "Non-empty list of distinct allowed strings for a `:string` field; also used for prompt completions.",
      %i[field complete] => "Helper name providing completion candidates for a `:string` prompt or template argument (alternative to `enum:`).",
      %i[field format] => "JSON Schema format hint for `:string` fields (e.g. `:email`, `:uri`); advisory only, not enforced.",
      %i[field min_items] => "Minimum element count for a list field (`:string_list`, `:i64_list`, `:f64_list`, or `list(:Name)`).",
      %i[field max_items] => "Maximum element count for a list field; must be >= `min_items:`.",

      %i[tool params] => "Previously declared `params` struct defining the tool's input arguments.",
      %i[tool description] => "Description of what the tool does, used by models to decide when to invoke it.",
      %i[tool title] => "Human-readable display title shown by clients instead of the tool name.",
      %i[tool read_only] => "Annotation indicating the tool does not modify state and can run without confirmation.",
      %i[tool destructive] => "Annotation indicating the tool may delete or overwrite data; meaningful only when `read_only:` is false.",
      %i[tool idempotent] => "Annotation indicating repeated calls with identical arguments have no extra effect; meaningful only when `read_only:` is false.",
      %i[tool open_world] => "Annotation indicating the tool interacts with external systems whose results may vary or be untrusted.",
      %i[tool output] => "Previously declared `output` struct for structured responses; the body must end with `result(:Name, ...)`.",
      %i[mcp page_size] => "Maximum items per page when listing tools, prompts, resources, or templates (paginated via `nextCursor`).",
      %i[setting env] => "Environment variable name to read at startup; missing or empty required settings abort startup.",
      %i[setting description] => "Purpose of the setting, included in startup error messages when missing.",
      %i[setting default] => "Typed literal fallback used when the environment variable is unset; makes the setting optional.",
      %i[setting optional] => "When true, the server starts without the environment variable and bodies receive a nilable value.",
      %i[setting type] => "Setting value type: `:i64`, `:f64`, or `:bool` (parsed at startup; defaults to string when omitted).",
      %i[setting secret] => "Marks a credential; bodies may only pass it to bindings or `rust_fn`, never return, print, or compare it.",
      %i[tool input_schema] => "Explicit JSON Schema object literal overriding the generated schema; properties and `required` are verified against fields.",
      %i[openapi base_url] => "Setting holding the API base URL; defaults to the first `servers` entry in the OpenAPI document.",
      %i[openapi auth_setting] => "Setting sent on every request as a Bearer token unless `auth_header:` or `auth_scheme:` overrides it.",
      %i[openapi auth_header] => "HTTP header name carrying `auth_setting` (defaults to `Authorization`).",
      %i[openapi auth_scheme] => "Prefix before the auth value (defaults to `Bearer` for `Authorization`, none for other headers).",
      %i[openapi include_tags] => "Restricts generated tools to OpenAPI operations carrying at least one of these tags.",
      %i[openapi exclude] => "OpenAPI operations to skip, matched by `operationId` or generated tool name.",
      %i[tool icon] => "Tool icon as an `http://`, `https://`, or `data:` URI.",
      %i[resource size] => "Declared content byte size reported to clients; verified at compile time for plain string bodies.",
      %i[tool updates] => "Resource URIs modified by this tool (with {field} interpolation) to notify subscribed clients on success.",
      %i[tool resource_list_changed] => "When true, sends a resource-list-changed notification to clients after the tool succeeds.",
      %i[tool task] => "Enables async task polling for clients supporting the MCP tasks extension; other clients receive direct results.",
      %i[tool task_ttl_ms] => "Retention time in ms for completed tasks (`ttlMs`, default 300000). Requires `task: true`.",
      %i[tool task_poll_ms] => "Suggested client polling interval in ms (`pollIntervalMs`, default 1000). Requires `task: true`.",

      %i[helper args] => "Positional parameter types in order (e.g. `[:string, :i64]`); append `?` (e.g. `:string?`) for nilable parameters.",
      %i[helper kw] => "Keyword parameters as `{ name: [type, required] }`, passed by name after positional arguments.",
      %i[helper returns] => "Return type of the helper; append `?` (e.g. `:string?`) if it may return nil.",
      %i[helper async] => "Unsupported: async is inferred from the body, so `async: true` on `helper` is rejected.",

      %i[prompt params] => "Previously declared `params` struct for prompt arguments; all fields must be `:string`.",
      %i[prompt description] => "Summary of the prompt shown by clients when listing prompts.",
      %i[prompt title] => "Human-readable display title shown by clients instead of the prompt name.",
      %i[prompt icon] => "Prompt icon as an `http://`, `https://`, or `data:` URI.",

      %i[resource uri] => "Resource URI (`scheme://path`); {name} placeholders create a template requiring `params:`.",
      %i[resource description] => "Summary of the resource shown by clients when listing resources.",
      %i[resource mime_type] => "MIME type of the resource content (e.g. `text/markdown`, `text/plain`).",
      %i[resource title] => "Human-readable display title shown by clients instead of the resource name.",
      %i[resource icon] => "Resource icon as an `http://`, `https://`, or `data:` URI.",
      %i[resource audience] => "Target audience as a non-empty list of distinct values from `\"user\"` and `\"assistant\"`.",
      %i[resource priority] => "Importance hint from 0 (lowest) to 1 (highest), as an integer or float.",
      %i[resource params] => "Params struct with one `:string` field per {placeholder} in `uri:` (templates only).",

      %i[transport port] => "TCP port (0-65535) for `:http`: an integer literal or `setting(:name)` (`type: :i64` with `default:`).",
      %i[transport oauth_issuer] => "Setting holding the OAuth issuer URL; `/mcp` requests must carry an RS256/ES256 JWT from it (`:http` only).",
      %i[transport oauth_audience] => "Setting holding the required JWT `aud` claim; required when `oauth_issuer:` is set.",
      %i[transport oauth_resource] => "Setting holding the server's public base URL for protected-resource metadata (defaults to `http://127.0.0.1:<port>`).",
      %i[transport auth_setting] => "Secret setting required on `/mcp` requests as `Authorization: Bearer ...`, returning 401 otherwise (`:http` only).",
      %i[transport bind] => "Bind address for the HTTP server (e.g. `\"0.0.0.0\"`); defaults to loopback `127.0.0.1`.",
      %i[transport allowed_hosts] => "Allowed HTTP `Host` header values; replaces default localhost/127.0.0.1/::1 entries, so include them if needed.",
      %i[transport allowed_origins] => "Allowed HTTP `Origin` values with scheme (e.g. `[\"https://app.example.com\"]`); empty list disables the check.",
      %i[transport json_response] => "When true, prefer `application/json` over SSE for simple request-response calls (`:http` only).",
      %i[transport stateless] => "When true, serve each HTTP request without a session (stateless mode, SEP-2567; `:http` only).",
      %i[transport sse_keep_alive] => "Interval in seconds between SSE keep-alive events on streaming HTTP responses (`:http` only).",
      %i[transport sse_retry] => "SSE reconnect delay in seconds sent to clients (`:http` only).",
      %i[transport max_body_bytes] => "Maximum accepted HTTP POST request body size in bytes (`:http` only).",

      %i[rust_fn args] => "Positional argument types in order (e.g. `[:string, :i32]`).",
      %i[rust_fn returns] => "Return type of the Rust function; `:string?` maps to `Option<String>` and is nilable in bodies.",
      %i[rust_fn from] => "Module name (`as:`) of the `rust_file` defining the function; omit for functions defined in `rust_item`.",
      %i[rust_fn async] => "When true, declares an `async fn` whose call sites are awaited automatically.",

      %i[rust_file as] => "Rust module name assigned to the file and referenced by `rust_fn from:`; cannot be `main` or `tests`.",
      %i[rust_file uses] => "Set to `:subprocess` if the module spawns subprocesses so the crate includes the subprocess helper.",

      %i[file as] => "Handle name used in bodies for `file_text(:name)`, `file_path(:name)`, `entry(:name, :fn)`, and `entry_args`.",
      %i[file env] => "Optional environment variable overriding the runtime path of the file.",
      %i[file entries] => "Python entry functions referenced via `entry(...)`; each requires a top-level type-annotated `def`.",
      %i[file unchecked] => "Checks to disable: `:each_read` (runtime entry re-validation) or `:args` (`entry_args` validation).",

      %i[cmd_fn program] => "Executable name or path (e.g. `tr`); restricted to `[A-Za-z0-9._+-/]` and invoked without a shell.",
      %i[cmd_fn argv] => "Fixed arguments prepended before runtime call arguments, one array element per argument.",
      %i[cmd_fn args] => "Runtime argument types passed by the body (e.g. `[:string]`), forwarded via argv or stdin.",
      %i[cmd_fn returns] => "Return type; always `:string` (captured stdout).",
      %i[cmd_fn pass] => "Argument passing mode: `:argv` appends to command-line args (default); `:stdin` writes one string to stdin.",
      %i[cmd_fn async] => "Unsupported: subprocesses are blocking, so `async: true` on `cmd_fn` is rejected.",

      %i[script_fn interpreter] => "Interpreter executable to run (e.g. `python3`, `ruby`, `node`, `sh`, `bash`).",
      %i[script_fn code] => "Inline script source executed by the interpreter; runtime call arguments are passed as argv.",
      %i[script_fn args] => "Runtime argument types passed by the body (e.g. `[:string]`).",
      %i[script_fn returns] => "Return type; always `:string` (captured stdout).",
      %i[script_fn flag] => "Interpreter flag introducing inline code (e.g. `-c`); required only for unrecognized interpreters.",
      %i[script_fn async] => "Unsupported: subprocesses are blocking, so `async: true` on `script_fn` is rejected."
    }.freeze

    # [call name, keyword name] => allowed string values when SIG cannot express them
    CHOICES = {
      %i[resource audience] => %w[user assistant]
    }.freeze

    module_function

    def call(name) = CALLS[name.to_sym]

    def keyword(call, keyword) = KEYWORDS[[call.to_sym, keyword.to_sym]]

    def choices(call, keyword) = CHOICES[[call.to_sym, keyword.to_sym]]
  end
end
