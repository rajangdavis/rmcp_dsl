# rmcp_dsl: how the compiler is built

Pipeline: `server.rbst` is parsed with `Prism.parse_file` and never executed. `Reader` walks it
against the signature table (`SIG`), `R2rCore::Body` (parameterized by `RmcpDsl::BodySurface`)
turns each tool, prompt, and resource body into typed Rust text, and `Emit` writes `Cargo.toml`,
`Cargo.lock`, `rust-toolchain.toml`, `rmcp_dsl.map.json`, and `src/main.rs`. Every error is
`FILE:LINE:COL: message`.

    server.rbst --Prism--> Reader (SIG) --> IR hash --> Emit --> crate
                             '--> R2rCore::Body + BodySurface (types, shims, regexes, bindings)

## Modules (`lib/rmcp_dsl/`)
- `schema.rb`: `SIG`, the one table that says what each DSL call accepts (enclosing call,
  argument names and kinds, keywords, block kind). Also the Rust-keyword and identifier rules.
- `reader.rb`: validates every call against `SIG`, splices `use_dsl` fragments, builds the IR,
  collects crates, items, files, and `rust_fn` signatures, then lowers bodies after all declarations
  are known.
- `body_surface.rb` & `body_builtins.rb`: rmcp's surface for the shared body compiler in
  `r2r-core/lib/r2r_core/body.rb` — request-context built-ins (`progress`, `log`, `roots`,
  `sample`, `elicit`, `file_text`, `file_path`, `entry`, `entry_args`, `setting`, `result`)
  and the `BodySurface` passed to `R2rCore::Body.new`. Deny by default: an unknown node is an error.
- `emit.rb`: IR to Rust text and `Cargo.toml` (plus client stubs for composed `r2r` apps). No Prism from here on.
- `build.rb` & `cargo_build.rb`: crate emission, vetted lockfile pinning (`lib/rmcp_dsl/vetted/Cargo.lock`),
  `cargo build --locked` / `cargo auditable build --release --locked`, and rustc diagnostic remapping via `rmcp_dsl.map.json`.
- `openapi.rb`: reads an OpenAPI 3.0/3.1 document (`openapi "spec.json"`) and plans one tool per
  operation; `Reader#openapi_decl` turns each plan into a params struct, an `input_schema`, and an HTTP request.
- `python_sig.rb`: parses Python `def` headers and `TypedDict` classes for `file ..., entries:` checks.
- `features.rb`, `docs.rb`, `version.rb`: opt-in MCP feature flags (`logging`, `roots`, `sampling`),
  inline hover/completion documentation tables, and the gem / pinned `rmcp` versions.
- `lsp/`: the language server (`rmcp_dsl lsp`): analysis, hover, inlay hints, definition, outline,
  completion, and the stdio protocol.
- `skill.rb`: generates the agent skill folder from `SIG`, `BODY_SURFACE.allowed_methods`,
  `Notify::CODES`, and the shim catalog, so its reference pages cannot drift from the compiler.

## Shared modules from `r2r-core`
Dialect-neutral pieces live once in `../r2r-core` and are aliased or installed via `R2rCore.install`:
- Plain modules: `Body`, `BodySurface`, `Suggest`, `CompositeTypes`, `RegexTranslate`, `BindingDsl`/`Opaque`, `RustSnippets`, `Toolchain`, `Lsp::Position`.
- Host-bound installs (`r2r-core/lib/r2r_core/host/`): `bindings`, `cargo_build`, `json_literal`, `lockfile`, `notify`, `rbi`, `reader_common`, `type_names`.

## Decisions that shaped it
- Ruby names are the default; behaviour follows the receiver's type. A native Ruby `strip`
  keeps Ruby's rules (and warns); the Rust-typed `Rust::Str#strip` in the test shims follows
  Rust's `trim()`. Warnings never change generated code (see `docs/notifications.md`).
- The shim catalog (`spec/shims/*.yml`) is the contract: each method form has a Rust
  template and literal examples that run against real Ruby (`make test-ruby`) and real Rust
  (`make test-diff`).
- Structure is enforced twice: Sorbet checks nesting, keywords, and types against the
  generated `rbi/dsl.rbi` and helper RBIs; `rmcp_dsl check` checks values and bodies. Both derive from `SIG`.
- Injected Rust (tier 2): `rust_crate`, `rust_item`, `rust_fn`, called as `rust(:name, ...)`.
  The signature is checked here; the Rust is checked by cargo. Each `rust_item` or `rust_file` raises
  `N-RUST-INJECTED` with its line count and sha256. `rust_file` copies an existing `.rs` file into
  the crate as a module (`rust_fn ..., from: :module`); its path is confined to the DSL file's folder.
- Bindings (`bindings/*.rb`, parsed with Prism, never run by the compiler): a Ruby stand-in per function
  with a `sig`, a required Ruby body, and an optional `rust "..."` template. No template: the body is
  compiled. Template: Rust implements it and the Ruby body is the reference tests compare against.
  Supports opaque types (`RmcpDsl::Opaque`) and typed records (see `docs/specs/typed_record.md`).
- Subprocess escape hatch: `cmd_fn` and `script_fn` register an extern returning `:string` and emit
  a wrapper over one shared `run_subprocess` helper (argv entries or stdin, never shell text;
  10 s timeout, 1 MB cap, env reduced to `PATH`).
- OpenAPI tools (`openapi "spec.json"`): the document is read at compile time and every accepted
  operation becomes a tool whose fields come from its path/query/header parameters and JSON body,
  whose `inputSchema` is the document's (refs bundled under `$defs`), and whose call is an HTTP
  request built from a `base_url:` setting and an optional `auth_setting:`.
- The MCP handshake uses an explicit `#[tool_handler(router = Self::tool_router(), name, version)]`.
  The `server_handler` shortcut leaves the server named `rmcp` (`rmcp-macros` 3.10.0).

## Current verification & known gaps
- Toolchain: Ruby 4.0.7 (`.tool-versions`), Rust 1.100.0 (`rust-toolchain.toml`), pinned `rmcp =3.10.0`.
- Automated suites (`make check`): Ruby unit/shim/refusal/warning tests (`make check-fast`),
  generated-Rust driver & shim-diff suites (`make check-build`), end-to-end stdio/HTTP/OAuth/LSP
  example servers (`make check-e2e`), gem packaging test (`make gem-test`), and RustSec lock audit (`make audit`).
- Streamable HTTP auth is implemented and end-to-end tested (`httpauth.rbst` bearer token,
  `httpoauth.rbst` OAuth resource server).
- Opt-in features deprecated by SEP-2577 (`feature :logging`, `feature :roots`, `feature :sampling`)
  emit `N-DEPRECATED-FEATURE` and scope the generated call with `#[allow(deprecated)]`.
- Remaining gaps (see `docs/coverage.md` for the live matrix): custom `session_store`, OAuth token
  refresh/revocation, collections nested more than two levels (e.g. a map of maps of maps or a map of
  lists of objects), and moving blocking subprocess/network calls in `fetchkit` onto `spawn_blocking`.
