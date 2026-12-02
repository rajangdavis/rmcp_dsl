# frozen_string_literal: true

module RmcpDsl
  # IR -> Rust text. No Prism from here on.
  module Emit
    # Rust helper for cmd_fn / script_fn. Arguments are separate argv entries (never shell
    # text); the environment is reduced to PATH; 10 s timeout; 1 MB output cap.
    RUN_SUBPROCESS = <<~'RS'
      fn run_subprocess(program: &str, argv: &[String], stdin: Option<&str>) -> String {
          use std::io::{Read, Write};
          use std::process::{Command, Stdio};
          use std::time::{Duration, Instant};

          const TIMEOUT: Duration = Duration::from_secs(10);
          const MAX_OUT: u64 = 1_000_000;

          let mut child = match Command::new(program)
              .args(argv)
              .env_clear()
              .env("PATH", std::env::var_os("PATH").unwrap_or_default())
              .stdin(if stdin.is_some() { Stdio::piped() } else { Stdio::null() })
              .stdout(Stdio::piped())
              .stderr(Stdio::piped())
              .spawn()
          {
              Ok(child) => child,
              Err(e) => return format!("error: cannot start {program}: {e}"),
          };
          let out = child.stdout.take();
          let err = child.stderr.take();
          let read_out = std::thread::spawn(move || {
              let mut buf = Vec::new();
              if let Some(r) = out {
                  let _ = r.take(MAX_OUT + 1).read_to_end(&mut buf);
              }
              buf
          });
          let read_err = std::thread::spawn(move || {
              let mut buf = Vec::new();
              if let Some(r) = err {
                  let _ = r.take(MAX_OUT).read_to_end(&mut buf);
              }
              buf
          });
          if let (Some(text), Some(mut pipe)) = (stdin, child.stdin.take()) {
              let _ = pipe.write_all(text.as_bytes());
          }
          let start = Instant::now();
          let status = loop {
              match child.try_wait() {
                  Ok(Some(status)) => break status,
                  Ok(None) if start.elapsed() > TIMEOUT => {
                      let _ = child.kill();
                      let _ = child.wait();
                      return format!("error: {program} timed out after {} s", TIMEOUT.as_secs());
                  }
                  Ok(None) => std::thread::sleep(Duration::from_millis(10)),
                  Err(e) => return format!("error: waiting for {program}: {e}"),
              }
          };
          let out_bytes = read_out.join().unwrap_or_default();
          if out_bytes.len() as u64 > MAX_OUT {
              return format!("error: {program} produced more than {MAX_OUT} bytes of output");
          }
          let stdout = String::from_utf8_lossy(&out_bytes).into_owned();
          let stderr = String::from_utf8_lossy(&read_err.join().unwrap_or_default()).into_owned();
          if status.success() {
              stdout.strip_suffix('\n').unwrap_or(&stdout).to_string()
          } else {
              format!("error: {program} exited with {status}: {}", stderr.trim())
          }
      }
    RS

    include R2rCore::RustSnippets

    # Every dependency the emitter can declare, with its Cargo.toml requirement: Cargo.toml (cargo below) and
    # bin/vet_lock both read this one table, so they cannot drift. bin/vet_lock resolves all of it, every
    # feature on, into VETTED_LOCK, which each generated crate is pinned to (Lockfile.pin). rmcp is separate
    # because its features follow the server (rmcp_dep).
    RMCP_FEATURES = %w[server transport-io transport-streamable-http-server elicitation].freeze
    # The crates the DSL itself adds to a server's crate list (oauth, openapi); the reader reads these tables.
    OAUTH_CRATES = { "jsonwebtoken" => "9", "ureq" => "2", "serde_json" => "1" }.freeze
    OPENAPI_CRATES = { "ureq" => "2", "serde_json" => "1" }.freeze
    DSL_CRATES = OAUTH_CRATES.merge(OPENAPI_CRATES).freeze
    DEPS = {
      "serde" => %({ version = "1", features = ["derive"] }), "schemars" => %("1"),
      "tokio" => %({ version = "1", features = ["full"] }), "anyhow" => %("1"),
      "axum" => %({ version = "0.8", default-features = false, features = ["http1", "tokio"] }), "regex" => %("1"),
      **DSL_CRATES.transform_values { |req| %("#{req}") }
    }.freeze
    VETTED_LOCK = File.expand_path("vetted/Cargo.lock", __dir__)

    module_function

    def rmcp_dep(features) = %({ version = "=#{RMCP_VERSION}", features = [#{features}] })

    # The [dependencies] of the vetted resolve: everything above plus shared vetted binding crates, rmcp with every feature on.
    def vetted_deps
      extra = R2rCore::VETTED_BINDING_CRATES.reject { |k, _| DEPS.key?(k) }.map { |k, v| %(#{k} = "#{v}") }
      ["rmcp = #{rmcp_dep(RMCP_FEATURES.map { |f| %("#{f}") }.join(', '))}", *DEPS.map { |name, req| "#{name} = #{req}" }, *extra]
    end

    def vetted_lock_has?(name)
      return false unless File.file?(VETTED_LOCK)

      mtime = File.mtime(VETTED_LOCK)
      if @vetted_lock_mtime != mtime
        @vetted_lock_names = Lockfile.parse(File.read(VETTED_LOCK)).map { |p| p["name"] }.uniq
        @vetted_lock_mtime = mtime
      end
      @vetted_lock_names.include?(name)
    end

    # Whether the vetted lock covers every crate the server declares. Only a rust_crate (or a binding's crate)
    # outside the DSL's own crates (and resolved vetted binding crates) leaves it; such a server is not pinned
    # and cargo runs without --locked.
    def pinned?(ir) = ir["crates"].to_a.all? { |c| vetted?(c) }

    # A crate the vetted lock covers: one of the DSL's own at its own version, or a shared vetted binding crate
    # already resolved into VETTED_LOCK; never a local path crate.
    def vetted?(crate)
      return false if crate["path"]
      return true if DSL_CRATES[crate["name"]] == crate["version"]

      R2rCore.vetted_binding_crate?(crate["name"], crate["version"]) && vetted_lock_has?(crate["name"])
    end

    def files(ir, src)
      CompositeTypes::Opaque.reset(ir["opaque_types"].to_a) # Emit holds no state: the types a binding owns come from the IR
      main, map = main_rs(ir, src)
      files = { "Cargo.toml" => cargo(ir), R2rCore::Toolchain::FILE => R2rCore::Toolchain::TEXT, "src/main.rs" => main, CargoBuild::MAP => "#{JSON.pretty_generate(map)}\n" }
      ir["modules"].to_a.each { |m| files["src/#{m['name']}.rs"] = m["source"] }
      files
    end

    # What the kernel needs to place this server as a module of a larger crate (R2rCore::Dialects::Part): the module
    # source without `main`, the hand-written Rust modules it injects (`mod x;` then resolves under the part's own
    # directory), and the Cargo dependencies this crate declares. `map` is the source map of that module source; the kernel writes it for the crate.
    def part(ir, src)
      CompositeTypes::Opaque.reset(ir["opaque_types"].to_a)
      source, map = main_rs(ir, src, main: false)
      modules = ir["modules"].to_a.to_h { |m| ["#{m['name']}.rs", m["source"]] }
      R2rCore::Dialects::Part.from_cargo(cargo(ir), source: source, files: modules, auditable: true, serve_flag: port_flag(ir), map: map)
    end

    # The flag a composed binary's `serve` takes for a port declared as a setting (see http_port_fn); nil for a literal port.
    def port_flag(ir)
      return unless ir["port_setting"]

      s = ir["settings"].find { |e| e["name"] == ir["port_setting"] }
      { name: s["name"].tr("_", "-"), env: s["env"], default: s["default"].to_s, placeholder: s["name"].upcase }
    end

    # The client a CLI part gets for a connected server (R2rCore::Dialects `client:`): one async fn per operation that
    # calls the tool over MCP and returns its joined text. MCP itself (handshake, sessions) is rmcp's client; ours is
    # only the HTTP transport (hyper over a TcpStream to the server's port, as rmcp's own Unix-socket transport does).
    # Returns plain data { source:, deps:, default_addr: }; `ops` are the server's R2rCore::Exposed operations.
    # The address is a setting (`addr()` via the kernel's `settings::resolve`): the `--<part>-addr` flag the consumer's
    # commands hand to `set_addr`, else `<PART>_ADDR`, else the port this binary serves it on.
    # `ir` nil is a contract part (no server file): the client then has no default address (`default_addr` nil) and,
    # with neither flag nor variable set, prints one line and exits 1.
    def client(ir, ops, bin:, part:)
      if ir
        raise R2rCore::Dialects::Error, "the server `#{ir['name']}` must declare `transport :http, port:` to be connected to" unless http?(ir) && ir["port"]

        default_addr = "127.0.0.1:#{ir["port"]}"
        default = CLIENT_DEFAULT_ADDR.gsub("__ADDR__", default_addr)
        fallback = "Some(DEFAULT_ADDR)"
      else
        default_addr = nil
        default = ""
        fallback = "None"
      end
      auth_entry = ir && http_auth?(ir) ? ir["settings"].to_a.find { |s| s["name"] == ir["auth_setting"] } : nil
      auth_const = auth_entry ? "const AUTH_VAR: &str = #{auth_entry['env'].inspect};\n" : ""
      auth_config = if auth_entry
                      <<~'RS'.chomp.gsub(/^/, "    ")
                        let token = match std::env::var(AUTH_VAR) {
                            Ok(value) if !value.is_empty() => value,
                            _ => return Err(format!("the {SERVER} server requires {AUTH_VAR} to be set (bearer token)")),
                        };
                        let config = StreamableHttpClientTransportConfig::with_uri(format!("http://{addr}/mcp")).auth_header(token);
                      RS
                    else
                      '    let config = StreamableHttpClientTransportConfig::with_uri(format!("http://{addr}/mcp"));'
                    end
      addr = CLIENT_ADDR_FN.gsub("__FLAG__", RmcpDsl.rstr(part.tr("_", "-") + "-addr")).gsub("__DEFAULT__", fallback)
                           .gsub("__PART__", part)
      fns = ops.map { |op| client_fn(op) }
      source = CLIENT_RS.gsub("__DEFAULT_ADDR__\n", default).gsub("__AUTH_VAR__\n", auth_const)
                        .gsub("__ADDR_FN__\n", addr).gsub("    __CLIENT_CONFIG__", auth_config)
                        .gsub("__NAME__", (ir ? ir["name"] : part).inspect).gsub("__BIN__", bin.inspect).gsub("__ADDR_VAR__", "#{part.upcase}_ADDR".inspect)
      { source: "#{source}\n#{fns.join("\n")}", default_addr: default_addr,
        deps: CLIENT_DEPS.merge("rmcp" => rmcp_dep('"client", "transport-streamable-http-client"')) }
    end

    CLIENT_DEPS = {
      "hyper" => '{ version = "1", features = ["client", "http1"] }', "hyper-util" => '{ version = "0.1", features = ["tokio"] }',
      "http-body-util" => '"0.1"', "bytes" => '"1"', "http" => '"1"', "futures" => '"0.3"', "sse-stream" => '"0.2.4"', "serde_json" => '"1"'
    }.freeze

    CLIENT_DEFAULT_ADDR = "const DEFAULT_ADDR: &str = \"__ADDR__\";\n"

    # Where the server is, a setting resolved once: the `--<part>-addr` flag (handed over by the consumer's commands through
    # `set_addr`), else the variable, else the port it is served on by this binary (a contract part has no default: with
    # nothing set it prints one line and exits 1). The resolver is the kernel's `settings` module, pasted into main.rs.
    CLIENT_ADDR_FN = <<~'RS'
      static FLAG: std::sync::OnceLock<Option<String>> = std::sync::OnceLock::new();

      pub fn set_addr(flag: Option<String>) {
          let _ = FLAG.set(flag);
      }

      fn addr() -> &'static str {
          static ADDR: std::sync::OnceLock<String> = std::sync::OnceLock::new();
          ADDR.get_or_init(|| {
              let flag = FLAG.get().and_then(|f| f.as_deref());
              let env = match std::env::var(ADDR_VAR) {
                  Ok(value) if !value.is_empty() => Some(value),
                  _ => None,
              };
              match crate::settings::resolve(__FLAG__, flag, ADDR_VAR, env.as_deref(), __DEFAULT__) {
                  Ok(resolved) => {
                      if let Some(warning) = &resolved.warning {
                          eprintln!("{BIN}: {warning}");
                      }
                      resolved.value
                  }
                  Err(message) => {
                      eprintln!("{BIN}: {message} to reach part __PART__");
                      eprintln!("  = fix: --{} HOST:PORT or {ADDR_VAR}=HOST:PORT", __FLAG__);
                      std::process::exit(1)
                  }
              }
          })
      }
    RS

    CLIENT_RS = <<~'RS'
      // Generated by r2r. Do not edit.
      #![allow(dead_code)]

      use std::collections::HashMap;
      use std::sync::Arc;

      use bytes::Bytes;
      use futures::stream::BoxStream;
      use futures::StreamExt;
      use http::{HeaderName, HeaderValue, Method, Request, StatusCode};
      use http_body_util::{BodyExt, Full, Limited};
      use hyper::body::Incoming;
      use hyper_util::rt::TokioIo;
      use rmcp::model::{CallToolRequestParams, ClientJsonRpcMessage, ServerJsonRpcMessage};
      use rmcp::transport::streamable_http_client::{
          StreamableHttpClient, StreamableHttpClientTransportConfig, StreamableHttpError, StreamableHttpPostResponse,
      };
      use rmcp::transport::StreamableHttpClientTransport;
      use rmcp::ServiceExt;
      use sse_stream::{Error as SseError, Sse, SseStream};
      use tokio::net::TcpStream;

      const SERVER: &str = __NAME__;
      const BIN: &str = __BIN__;
      const ADDR_VAR: &str = __ADDR_VAR__;
      __DEFAULT_ADDR__
      __AUTH_VAR__
      const SESSION_HEADER: &str = "Mcp-Session-Id";
      const EVENT_STREAM: &str = "text/event-stream";
      const JSON: &str = "application/json";
      const MAX_JSON: usize = 16 * 1024 * 1024;
      const MAX_ERROR: usize = 64 * 1024;

      type HttpError = StreamableHttpError<std::io::Error>;

      __ADDR_FN__

      // The HTTP transport rmcp's client runs over: one TCP connection per request, like rmcp's Unix-socket transport.
      #[derive(Clone)]
      struct TcpHttpClient;

      fn io_error(e: impl std::fmt::Display) -> HttpError {
          StreamableHttpError::Client(std::io::Error::other(e.to_string()))
      }

      async fn http_send(request: Request<Full<Bytes>>) -> Result<http::Response<Incoming>, HttpError> {
          let stream = TcpStream::connect(addr()).await.map_err(StreamableHttpError::Client)?;
          let (mut sender, conn) = hyper::client::conn::http1::handshake(TokioIo::new(stream)).await.map_err(io_error)?;
          tokio::spawn(async move {
              let _ = conn.await;
          });
          sender.send_request(request).await.map_err(io_error)
      }

      async fn body_of(response: http::Response<Incoming>, max: usize) -> Result<Vec<u8>, HttpError> {
          match Limited::new(response.into_body(), max).collect().await {
              Ok(body) => Ok(body.to_bytes().to_vec()),
              Err(_) => Err(StreamableHttpError::ResponseBodyTooLarge { max_size: max }),
          }
      }

      // Named apart from the tools: each tool is a function of this module under its own name (raj2 has `request`).
      fn http_request(
          method: Method,
          uri: &str,
          auth: Option<String>,
          custom: HashMap<HeaderName, HeaderValue>,
          session: Option<&str>,
      ) -> http::request::Builder {
          let mut builder = Request::builder().method(method).uri(uri).header(http::header::HOST, addr());
          if let Some(token) = auth {
              builder = builder.header(http::header::AUTHORIZATION, format!("Bearer {token}"));
          }
          for (name, value) in custom {
              builder = builder.header(name, value);
          }
          if let Some(id) = session {
              builder = builder.header(SESSION_HEADER, id);
          }
          builder
      }

      impl StreamableHttpClient for TcpHttpClient {
          type Error = std::io::Error;

          async fn post_message(
              &self,
              uri: Arc<str>,
              message: ClientJsonRpcMessage,
              session_id: Option<Arc<str>>,
              auth_header: Option<String>,
              custom_headers: HashMap<HeaderName, HeaderValue>,
          ) -> Result<StreamableHttpPostResponse, HttpError> {
              let json = serde_json::to_string(&message).map_err(io_error)?;
              let attached = session_id.is_some();
              let req = http_request(Method::POST, &uri, auth_header, custom_headers, session_id.as_deref())
                  .header(http::header::CONTENT_TYPE, JSON)
                  .header(http::header::ACCEPT, format!("{EVENT_STREAM}, {JSON}"))
                  .body(Full::new(Bytes::from(json)))
                  .map_err(io_error)?;
              let response = http_send(req).await?;
              let status = response.status();
              if matches!(status, StatusCode::ACCEPTED | StatusCode::NO_CONTENT) {
                  return Ok(StreamableHttpPostResponse::Accepted);
              }
              if status == StatusCode::NOT_FOUND && attached {
                  return Err(StreamableHttpError::SessionExpired);
              }
              if !status.is_success() {
                  let body = body_of(response, MAX_ERROR).await.map(|b| String::from_utf8_lossy(&b).into_owned());
                  let body = body.unwrap_or_else(|_| "<failed to read response body>".to_owned());
                  return Err(StreamableHttpError::UnexpectedServerResponse(format!("HTTP {status}: {body}").into()));
              }
              let content_type = response.headers().get(http::header::CONTENT_TYPE).cloned();
              let session = response.headers().get(SESSION_HEADER).and_then(|v| v.to_str().ok()).map(str::to_string);
              let no_reply = matches!(
                  message,
                  ClientJsonRpcMessage::Notification(_) | ClientJsonRpcMessage::Response(_) | ClientJsonRpcMessage::Error(_)
              );
              let empty = response
                  .headers()
                  .get(http::header::CONTENT_LENGTH)
                  .and_then(|v| v.to_str().ok())
                  .and_then(|v| v.parse::<u64>().ok())
                  == Some(0);
              if empty && no_reply {
                  return Ok(StreamableHttpPostResponse::Accepted);
              }
              match content_type {
                  Some(ref ct) if ct.as_bytes().starts_with(EVENT_STREAM.as_bytes()) => {
                      let stream = SseStream::from_bytes_stream(response.into_body().into_data_stream()).boxed();
                      Ok(StreamableHttpPostResponse::Sse(stream, session))
                  }
                  Some(ref ct) if ct.as_bytes().starts_with(JSON.as_bytes()) => {
                      let body = body_of(response, MAX_JSON).await?;
                      match serde_json::from_slice::<ServerJsonRpcMessage>(&body) {
                          Ok(parsed) => Ok(StreamableHttpPostResponse::Json(parsed, session)),
                          Err(_) if no_reply => Ok(StreamableHttpPostResponse::Accepted),
                          Err(e) => Err(StreamableHttpError::UnexpectedServerResponse(format!("bad JSON-RPC reply: {e}").into())),
                      }
                  }
                  other => Err(StreamableHttpError::UnexpectedContentType(
                      other.map(|ct| String::from_utf8_lossy(ct.as_bytes()).into_owned()),
                  )),
              }
          }

          async fn delete_session(
              &self,
              uri: Arc<str>,
              session_id: Arc<str>,
              auth_header: Option<String>,
              custom_headers: HashMap<HeaderName, HeaderValue>,
          ) -> Result<(), HttpError> {
              let req = http_request(Method::DELETE, &uri, auth_header, custom_headers, Some(&session_id))
                  .body(Full::new(Bytes::new()))
                  .map_err(io_error)?;
              let response = http_send(req).await?;
              if response.status() == StatusCode::METHOD_NOT_ALLOWED || response.status().is_success() {
                  return Ok(());
              }
              Err(StreamableHttpError::UnexpectedServerResponse(format!("delete_session returned {}", response.status()).into()))
          }

          async fn get_stream(
              &self,
              uri: Arc<str>,
              session_id: Option<Arc<str>>,
              last_event_id: Option<String>,
              auth_header: Option<String>,
              custom_headers: HashMap<HeaderName, HeaderValue>,
          ) -> Result<BoxStream<'static, Result<Sse, SseError>>, HttpError> {
              let mut builder = http_request(Method::GET, &uri, auth_header, custom_headers, session_id.as_deref())
                  .header(http::header::ACCEPT, format!("{EVENT_STREAM}, {JSON}"));
              if let Some(id) = last_event_id {
                  builder = builder.header("Last-Event-ID", id);
              }
              let req = builder.body(Full::new(Bytes::new())).map_err(io_error)?;
              let response = http_send(req).await?;
              if response.status() == StatusCode::METHOD_NOT_ALLOWED {
                  return Err(StreamableHttpError::ServerDoesNotSupportSse);
              }
              if !response.status().is_success() {
                  return Err(StreamableHttpError::UnexpectedServerResponse(format!("get_stream returned {}", response.status()).into()));
              }
              match response.headers().get(http::header::CONTENT_TYPE) {
                  Some(ct) if ct.as_bytes().starts_with(EVENT_STREAM.as_bytes()) => {}
                  other => {
                      return Err(StreamableHttpError::UnexpectedContentType(
                          other.map(|ct| String::from_utf8_lossy(ct.as_bytes()).into_owned()),
                      ))
                  }
              }
              Ok(SseStream::from_bytes_stream(response.into_body().into_data_stream()).boxed())
          }
      }

      // One tool call: connect, let rmcp's client do the handshake and the call, return the joined text of the result.
      async fn call(tool: &'static str, args: serde_json::Map<String, serde_json::Value>) -> Result<String, String> {
          let addr = addr();
          if TcpStream::connect(addr).await.is_err() {
              return Err(format!("the {SERVER} server at {addr} is not reachable; start it with `{BIN} serve` or set {ADDR_VAR} to its host:port"));
          }
          __CLIENT_CONFIG__
          let transport = StreamableHttpClientTransport::with_client(TcpHttpClient, config);
          let client = ().serve(transport).await.map_err(|e| e.to_string())?;
          let result = client.call_tool(CallToolRequestParams::new(tool).with_arguments(args)).await;
          let _ = client.cancel().await;
          let result = result.map_err(|e| e.to_string())?;
          let text = result.content.iter().filter_map(|c| c.as_text()).map(|t| t.text.as_str()).collect::<Vec<_>>().join("\n");
          if result.is_error == Some(true) {
              Err(text)
          } else {
              Ok(text)
          }
      }
    RS

    def client_fn(op)
      params = op[:input].map do |f|
        rust = R2rCore::Exposed::FIELD_TYPES[f[:type].to_s]
        unless rust
          raise R2rCore::Dialects::Error, "operation `#{op[:name]}` (#{op[:source]}): the client cannot take field `#{f[:name]}` of type `#{f[:type]}`"
        end
        [f, f[:optional] ? "Option<#{rust}>" : rust]
      end
      lines = params.map do |f, _|
        put = "args.insert(#{f[:name].inspect}.to_string(), serde_json::json!(#{f[:optional] ? 'v' : f[:name]}));"
        f[:optional] ? "    if let Some(v) = #{f[:name]} {\n        #{put}\n    }" : "    #{put}"
      end
      <<~RS
        pub async fn #{op[:name]}(#{params.map { |f, t| "#{f[:name]}: #{t}" }.join(', ')}) -> Result<String, String> {
            let #{"mut " unless params.empty?}args = serde_json::Map::new();
        #{lines.join("\n")}
            call(#{op[:name].inspect}, args).await
        }
      RS
    end

    # name and version are validated in Reader (name regex, SEMVER), so plain
    # interpolation into TOML is safe here.
    def cargo(ir)
      <<~TOML
        [package]
        name = "#{ir['name']}"
        version = "#{ir['version']}"
        edition = "2021"

        [dependencies]
        # The one rmcp version this rmcp_dsl is tested with (RmcpDsl::RMCP_VERSION); it uses schemars 1.x.
        rmcp = #{rmcp_dep(rmcp_features(ir))}
        serde = #{DEPS['serde']}
        schemars = #{DEPS['schemars']}
        tokio = #{DEPS['tokio']}
        anyhow = #{DEPS['anyhow']}#{http?(ir) ? "\naxum = #{DEPS['axum']}" : ""}#{regex_dep(ir)}#{crate_deps(ir)}
      TOML
    end

    def http?(ir) = ir["transport"] == "http"

    # A tool body that calls `elicit` needs the rmcp `elicitation` feature; nothing else changes when it is unused.
    def uses_elicit?(ir) = ir["tools"].to_a.any? { |t| t["body"]["uses_elicit"] }

    # A server that declares `feature :logging` advertises the logging capability and answers logging/setLevel.
    # SEP-2577 deprecates logging, so the generated builder and call are scoped with #[allow(deprecated)].
    def logging?(ir) = ir["features"].to_a.any? { |f| f["name"] == "logging" }

    def rmcp_features(ir)
      features = http?(ir) ? ['"server"', '"transport-streamable-http-server"'] : ['"server"', '"transport-io"']
      features << '"elicitation"' if uses_elicit?(ir)
      features.join(", ")
    end

    # The regex crate is only a dependency when some body uses a regex literal.
    def regex_dep(ir) = ir["regexes"].to_a.empty? ? "" : "\nregex = #{DEPS['regex']}"

    # Extra dependencies declared with rust_crate (name and version validated in Reader).
    # A binding's `crate "x", path:` is a local crate, written with its absolute path.
    def crate_deps(ir)
      ir["crates"].to_a.map { |c| c["path"] ? "\n#{c['name']} = { path = #{c['path'].inspect} }" : "\n#{c['name']} = \"#{c['version']}\"" }.join
    end

    def main_rs(ir, src, main: true)
      srv = ir["name"].split(/[-_]/).map(&:capitalize).join
      regexes = ir["regexes"].to_a
      o = []
      ranges = []
      o << "// Generated by rmcp_dsl #{VERSION} for rmcp #{RMCP_VERSION} from #{File.basename(src)}. Do not edit."
      # Parameters wraps a tool's or prompt's arguments; a server of only resources never names it
      wrapper = ir["tools"].any? { |t| t["output"] } ? "{Json, Parameters}" : "Parameters"
      uses_parameters = !ir["tools"].empty? || !ir["prompts"].to_a.empty?
      o << "use rmcp::{#{"handler::server::wrapper::#{wrapper}, " if uses_parameters}tool_handler, tool_router, ServerHandler#{http?(ir) ? "" : ", ServiceExt"}};"
      o << "use rmcp::tool;" unless ir["tools"].empty?
      o << "use schemars::JsonSchema;"
      o << "use serde::{Deserialize, Serialize};"
      # a paged server writes list_prompts and get_prompt itself, so it never names prompt_handler
      o << "use rmcp::{prompt, #{'prompt_handler, ' unless paged?(ir)}prompt_router};" unless ir["prompts"].to_a.empty?
      o << "use rmcp::model::{PromptMessage, Role};" unless ir["prompts"].to_a.empty?
      o << "use rmcp::task_manager::{TaskExit, TaskManager, TaskOptions};" if tasks?(ir)
      o << "use rmcp::model::{CompleteRequestParams, CompleteResult, CompletionInfo, Reference};" if completions?(ir)
      unless ir["resources"].to_a.empty?
        o << "use rmcp::model::{ListResourcesResult, PaginatedRequestParams, ReadResourceRequestParams, ReadResourceResponse, ReadResourceResult, #{"Resource, " unless ir["resources"].all? { |res| res["template"] }}ResourceContents#{templates?(ir) ? ", ListResourceTemplatesResult, ResourceTemplate" : ""}};"
      end
      # the handler methods written out (resources, completion, tasks, paged lists) take a request context, and
      # so does a tool fn whose body read one of BODY_SURFACE.context
      if tasks?(ir) || completions?(ir) || paged?(ir) || logging?(ir) || !ir["resources"].to_a.empty? || ir["tools"].any? { |t| t["body"]["uses_context"] }
        o << "use rmcp::service::RequestContext;"
        o << "use rmcp::RoleServer;"
      end
      cb = ir["tools"].any? { |t| t["body"]["fallible"] || t["body"]["type"] == "blocks" || checked?(ir["params"].find { |x| x["name"] == t["params"] }, ir) }
      if cb
        o << "use rmcp::model::{CallToolResult, ContentBlock};"
      elsif ir["tools"].any? { |t| t["output"] }
        o << "use rmcp::model::CallToolResult;"
      end
      unless regexes.empty?
        o << "use regex::Regex;"
        o << "use std::sync::LazyLock;"
      end
      ir["modules"].to_a.each { |m| o << "mod #{m['name']};" }
      o << ""
      clone = clone_structs(ir)
      ir["params"].each do |p|
        mapped(o, ranges, p, "params `#{p['name']}`") do
          o << (clone.key?(p["name"]) ? "#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]" : "#[derive(Debug, Serialize, Deserialize, JsonSchema)]")
          o << "struct #{p['name']} {"
          p["fields"].each do |f|
            field_attrs(f, p["name"]).each { |a| o << "    #{a}" }
            ty = field_rust_type(f["type"])
            o << "    #{f['name']}: #{f['optional'] ? "Option<#{ty}>" : ty},"
          end
          o << "}"
        end
        p["fields"].select { |f| f.key?("default") }.each { |f| o.concat(["", *default_fn(p["name"], f)]) }
        o.concat(["", *check_impl(p, ir)]) if checked?(p, ir)
        o << ""
      end
      ir["outputs"].to_a.each do |p|
        mapped(o, ranges, p, "output `#{p['name']}`") do
          o << (clone.key?(p["name"]) ? "#[derive(Clone, Serialize, JsonSchema)]" : "#[derive(Serialize, JsonSchema)]")
          o << "struct #{p['name']} {"
          p["fields"].each do |f|
            field_attrs(f, p["name"]).each { |a| o << "    #{a}" }
            ty = field_rust_type(f["type"])
            o << "    #{f['name']}: #{f['optional'] ? "Option<#{ty}>" : ty},"
          end
          o << "}"
        end
        o << ""
      end
      o.concat([*PERCENT_DECODE.lines.map(&:chomp), ""]) if templates?(ir)
      o.concat([*PERCENT_LIST.lines.map(&:chomp), ""]) if template_vars?(ir) { |v| v["explode"] }
      o.concat([*QUERY_PARAM.lines.map(&:chomp), ""]) if template_vars?(ir) { |v| v["op"] == "?" }
      o.concat([*META_OBJECT.lines.map(&:chomp), ""]) if meta?(ir)
      regexes.each do |r|
        o << "static #{r['id']}: LazyLock<Regex> = LazyLock::new(|| Regex::new(#{RmcpDsl.rstr(r['pattern'])}).unwrap());"
      end
      o << "" unless regexes.empty?
      ir["items"].to_a.each do |code|
        o << "// injected Rust (rust_item): written by hand, not generated"
        o.concat(code.lines.map(&:chomp))
        o << ""
      end
      if ir["subprocs"].to_a.any? || ir["modules"].to_a.any? { |m| m["uses"] == "subprocess" }
        o << "// subprocess helper and wrappers (cmd_fn / script_fn): written by the compiler"
        o.concat(RUN_SUBPROCESS.lines.map(&:chomp))
        o << ""
        ir["subprocs"].to_a.each do |sp|
          mapped(o, ranges, sp, "subprocess `#{sp['name']}`") { o.concat(subproc_fn(sp)) }
          o << ""
        end
      end
      ir["binding_rust_items"].to_a.each do |code|
        o << "// binding support items (see bindings/): written by the compiler"
        o.concat(code.lines.map(&:chomp))
        o << ""
      end
      ir["binding_fns"].to_a.each do |b|
        o << "// binding function (see bindings/): written by the compiler"
        o.concat(binding_fn(b))
        o << ""
      end
      CompositeTypes::Opaque.types.reject { |t| t.fields.to_a.empty? }.each { |t| record_check(o, ranges, t) }
      unless ir["checked"].to_a.empty?
        o << "// overflow-checked integer arithmetic (only what this server uses): written by the compiler"
        o.concat(checked_int_lines(ir["checked"]))
      end
      { "str_to_i" => ["String#to_i", STR_TO_I], "str_to_int" => ["Integer(text, 10)", STR_TO_INT] }.each do |key, (what, rust)|
        next unless ir["helpers"].to_a.include?(key)

        o << "// #{what} (Ruby rules, i64 result): written by the compiler"
        o.concat(rust.lines.map(&:chomp))
        o << ""
      end
      ir["user_helpers"].to_a.each do |h|
        mapped(o, ranges, h, "helper `#{h['name']}`") { o.concat(helper_fn(h)) }
        o << ""
      end
      # One task manager for the whole process, so a task survives the session that created it (HTTP makes a handler
      # per session) and a client can poll it after reconnecting.
      o.concat(["static TASKS: std::sync::LazyLock<TaskManager> = std::sync::LazyLock::new(TaskManager::new);", ""]) if tasks?(ir)
      o.concat([*notify_runtime(ir), ""]) if notifies?(ir)
      o.concat([*tool_visibility_runtime(ir), ""]) if tool_visibility?(ir)
      o.concat([*page_fn(ir), ""]) if paged?(ir)
      o.concat([*settings_runtime(ir), ""]) if settings?(ir)
      o.concat([*http_port_fn(ir, composed: !main), ""]) if ir["port_setting"]
      o.concat(files_runtime(ir))
      o.concat([*http_auth_runtime(ir), ""]) if http_auth?(ir)
      o.concat([*http_oauth_runtime(ir), ""]) if http_oauth?(ir)
      o << "#[derive(Clone)]"
      o << "struct #{srv};"
      o << ""
      # tool_router refuses an impl with no tools unless told it is intended (a server of only prompts and resources).
      o << (ir["tools"].empty? ? "#[tool_router(allow_empty)]" : "#[tool_router]")
      o << "impl #{srv} {"
      ir["tools"].each_with_index do |t, i|
        o << "" if i.positive?
        mapped(o, ranges, t, "tool `#{t['name']}`") { o.concat(tool_fn(t, ir)) }
      end
      o << "}"
      o << ""
      prompts = ir["prompts"].to_a
      resources = ir["resources"].to_a
      unless prompts.empty?
        o << "#[prompt_router]"
        o << "impl #{srv} {"
        prompts.each_with_index do |pr, i|
          o << "" if i.positive?
          mapped(o, ranges, pr, "prompt `#{pr['name']}`") { o.concat(prompt_fn(pr, ir)) }
        end
        o << "}"
        o << ""
      end
      unless resources.empty?
        o << "impl #{srv} {"
        resources.each_with_index do |res, i|
          o << "" if i.positive?
          mapped(o, ranges, res, "resource `#{res['name']}`") { o.concat(resource_fn(res, ir)) }
        end
        o << "}"
        o << ""
      end
      # Explicit handler instead of `#[tool_router(server_handler)]`, which would leave
      # the MCP serverInfo as rmcp's own name and version (rmcp-macros 3.10.0). The macro writes get_info()
      # and enables the tools capability, and the prompts capability when `prompt_handler` is on the same
      # impl. Resources have no macro, so a server with resources writes get_info() and the two resource
      # methods itself.
      # Title, description, website and icon do not fit the macro's attributes either, so they also mean a
      # hand-written get_info().
      manual = !resources.empty? || completions?(ir) || tasks?(ir) || paged?(ir) || logging?(ir) || tool_visibility?(ir) || %w[title description website_url icon].any? { |k| ir[k] }
      extra = ir["instructions"] ? ", instructions = #{RmcpDsl.rstr(ir['instructions'])}" : ""
      if manual
        o << "#[tool_handler(router = Self::tool_router())]"
      else
        o << "#[tool_handler(router = Self::tool_router(), name = #{RmcpDsl.rstr(ir['name'])}, version = #{RmcpDsl.rstr(ir['version'])}#{extra})]"
      end
      o << "#[prompt_handler]" unless prompts.empty? || paged?(ir) # a paged server writes list_prompts and get_prompt itself
      if manual
        o << "impl ServerHandler for #{srv} {"
        o.concat(resources.empty? ? get_info_lines(ir, prompts) : resource_handler(ir, prompts))
        o.concat(["", *complete_lines(ir)]) if completions?(ir)
        o.concat(["", *paged_list_lines(ir)]) if paged?(ir)
        o.concat(["", *list_tools_lines(ir)]) if tool_visibility?(ir) && !paged?(ir)
        o.concat(["", *task_lines(ir)]) if tasks?(ir)
        o.concat(["", *call_tool_lines(ir)]) if tool_visibility?(ir) && !tasks?(ir)
        o.concat(["", *notify_lines(ir)]) if notifies?(ir)
        o.concat(["", *set_level_lines]) if logging?(ir)
        o << "}"
      else
        o << "impl ServerHandler for #{srv} {}"
      end
      o << ""
      o.concat(main_fn(ir, srv, main: main))
      o.concat(regex_test(regexes))
      ["#{o.join("\n")}\n", source_map(o, ranges, src)]
    end

    # Records that o[first..last], as built by the block, came from the DSL declaration `decl` (its "line", and its
    # "file" when a use_dsl fragment holds it).
    def mapped(o, ranges, decl, what)
      first = o.size
      yield
      ranges << [first, o.size - 1, decl["line"], what, decl["file"]] if decl["line"]
    end

    # Which main.rs lines each DSL declaration produced, so CargoBuild can point rustc errors
    # back at the DSL. Lines are 1-based and inclusive; an element of `o` may hold newlines.
    def source_map(o, ranges, src)
      start = []
      at = 1
      o.each do |s|
        start << at
        at += 1 + s.count("\n")
      end
      { "source" => src,
        "ranges" => ranges.map do |first, last, line, what, file|
          range = { "from" => start[first], "to" => start[last] + o[last].count("\n"), "dsl_line" => line, "what" => what }
          file ? range.merge("dsl_file" => file) : range
        end }
    end

    # A record's declared fields, checked by rustc against its Rust type: each line reads one field at its declared
    # type and is mapped to that `field` line in the binding, so a Rust struct that drifts from the declaration
    # fails the build there, not at a tool. A record is read by cloning, so it must be Clone (the `class` line).
    def record_check(o, ranges, t)
      o << "// a record's fields as its binding declares them (see bindings/), checked here: written by the compiler"
      o << "#[allow(dead_code)]"
      o << "fn check_record_#{t.name.gsub('::', '_').downcase}(r: &#{t.rust}) {"
      mapped(o, ranges, { "line" => t.line, "file" => t.path }, "record #{t.name}") { o << "    let _: #{t.rust} = r.clone();" }
      t.fields.each do |fname, sym, line|
        mapped(o, ranges, { "line" => line, "file" => t.path }, "field `#{fname}` of record #{t.name}") do
          o << "    let _: &#{rust_type(sym)} = &r.#{fname};"
        end
      end
      o << "}"
      o << ""
    end

    # One wrapper per binding function the server calls. The types come from the binding's sig, so
    # rustc checks a `rust "..."` template against them; a Ruby-bodied binding is compiled here.
    def binding_fn(b)
      params = b["args"].map { |n, t| "#{n}: #{rust_type(t, param: true)}" }
      verb = b["async"] ? "async fn" : "fn"
      lines = ["#{verb} #{b['name']}(#{params.join(', ')}) -> #{rust_type(b['returns'])} {"]
      if b["rust"]
        lines << "    #{b['rust']}"
      else
        lines.concat(body_lines(b["body"]).map { |l| "    #{l}" })
      end
      lines << "}"
    end

    # A helper is a plain function over owned values. If its body can fail (raise, return, checked
    # arithmetic, to_i, a helper that can fail) it returns Result<T, String> and callers use `?`.
    def helper_fn(h)
      params = (h["args"].map { |n, t| [n, t] } + h["kw"].to_a.map { |k| [k["name"], k["type"]] })
               .map { |n, t| "#{n}: #{rust_type(t)}" }.join(", ")
      ret = rust_type(h["returns"])
      body = h["body"]
      return async_helper_fn(h, params, ret, body) if h["async"]

      locals = body["locals"].map { |l| "    #{l}" }
      if body["fallible"]
        ["fn helper_#{h['name']}(#{params}) -> Result<#{ret}, String> {", *locals, "    Ok(#{body['expr']})", "}"]
      else
        ["fn helper_#{h['name']}(#{params}) -> #{ret} {", *locals, "    #{body['expr']}", "}"]
      end
    end

    # An async helper's body runs in the async closure `closure_wrap` builds, so `raise`/`return` keep
    # their meaning and the caller awaits: `async fn helper_x(..) -> T { (async || -> T { .. })().await }`.
    def async_helper_fn(h, params, ret, body)
      ok = body["fallible"] ? "Result<#{ret}, String>" : ret
      open, call = closure_wrap(body)
      locals = body["locals"].map { |l| "        #{l}" }
      tail = body["fallible"] ? "        Ok(#{body['expr']})" : "        #{body['expr']}"
      ["async fn helper_#{h['name']}(#{params}) -> #{ok} {",
       "    #{open}#{ok} {",
       *locals,
       tail,
       "    #{call}",
       "}"]
    end

    # The Rust type of a DSL type: parameters borrow (&str, &[String]), results own. Nil-able types are Option.
    def rust_type(type, param: false)
      if CompositeTypes::Opaque.symbol?(type)
        rust = CompositeTypes::Opaque.rust(CompositeTypes::Opaque.name_of(type))
        return param ? "&#{rust}" : rust
      end
      if (inner = Body::OPT[type.to_sym]) && CompositeTypes::Opaque.symbol?(inner)
        return "Option<#{CompositeTypes::Opaque.rust(CompositeTypes::Opaque.name_of(inner))}>"
      end
      if (elem = CompositeTypes::Opaque.list_element(type))
        rust = CompositeTypes::Opaque.rust(elem)
        return param ? "&[#{rust}]" : "Vec<#{rust}>"
      end
      if (inner = Body::OPT[type.to_sym]) && (elem = CompositeTypes::Opaque.list_element(inner))
        return "Option<Vec<#{CompositeTypes::Opaque.rust(elem)}>>"
      end

      case type.to_sym
      when :string then param ? "&str" : "String"
      when :strs then param ? "&[String]" : "Vec<String>"
      when :i64s then param ? "&[i64]" : "Vec<i64>"
      when :f64s then param ? "&[f64]" : "Vec<f64>"
      when :ostr then "Option<String>"
      when :oi64 then "Option<i64>"
      when :oi32 then "Option<i32>"
      when :of64 then "Option<f64>"
      when :obool then "Option<bool>"
      when :ostrs then "Option<Vec<String>>"
      when :oi64s then "Option<Vec<i64>>"
      when :of64s then "Option<Vec<f64>>"
      else TYPES.fetch(type.to_sym)
      end
    end

    # Rust for exactly the checked operations a server uses (keys like "add:i32", "neg:i64").
    def checked_int_lines(used)
      lines = []
      unless used.all? { |u| u.start_with?("neg:") }
        lines.concat(ARITH_ERROR.lines.map(&:chomp))
        lines << ""
      end
      used.each do |key|
        kind, ty = key.split(":")
        if kind == "neg"
          lines << "fn ck_neg_#{ty}(a: #{ty}, at: &str) -> Result<#{ty}, String> {"
          lines << "    a.checked_neg().ok_or_else(|| {"
          lines << "        format!(\"error: integer overflow at {at}: negating {a} does not fit in #{ty} ({}..={}). " \
                   "Fix: limit the input range before negating, or use a wider type.\", #{ty}::MIN, #{ty}::MAX)"
        else
          op, expr = CHECKED_BIN.fetch(kind)
          lines << "fn ck_#{kind}_#{ty}(a: #{ty}, b: #{ty}, at: &str) -> Result<#{ty}, String> {"
          lines << "    #{expr}.ok_or_else(|| {"
          lines << "        arith_error(#{RmcpDsl.rstr(op)}, a, b, b == 0, \"#{ty}\", #{ty}::MIN as i128, #{ty}::MAX as i128, at)"
        end
        lines << "    })"
        lines << "}"
        lines << ""
      end
      lines
    end

    # The closure that gives `return` and `raise` their meaning: a `(|| -> ...)()` for a sync body, and an
    # `(async || -> ...)().await` for one that sends progress. An async closure is still a `return` boundary,
    # so the emitted `return Ok(..)`/`return Err(..)` leave the closure exactly as before, and it is awaited
    # immediately, so nothing else about the generated function changes. It borrows rather than moves its
    # captures (`async move` would move `__ctx`, breaking a body that reads the context after a progress
    # call); borrowing is Send because RequestContext is Sync.
    def closure_wrap(b)
      b["uses_async"] ? ["(async || -> ", "})().await"] : ["(|| -> ", "})()"]
    end

    # A tool with an output returns Json<Output>, which rmcp turns into structured content plus the text of
    # the same JSON, and publishes the type's schema as the tool's outputSchema. A failure is still an
    # isError result, so the Err side is a CallToolResult.
    def output_lines(b, out)
      return [*b["locals"], "Ok(Json(#{b['expr']}))"] unless b["fallible"]

      open, call = closure_wrap(b)
      ["match #{open}Result<#{out}, String> {",
       *b["locals"].map { |l| "    #{l}" },
       "    Ok(#{b['expr']})",
       "#{call} {",
       "    Ok(v) => Ok(Json(v)),",
       "    Err(e) => Err(CallToolResult::error(vec![ContentBlock::text(e)])),",
       "}"]
    end

    # A body that uses checked arithmetic or `raise` runs in a closure so `?` and `return Err` can
    # leave it. A tool (mcp: true) turns the error into an MCP error result, isError: true; a
    # binding function returns the error text as its String. A body that sends progress is async
    # (closure_wrap), awaited at the call site.
    def body_lines(b, mcp: false, force: false)
      return b["locals"] + [b["expr"]] unless b["fallible"] || force

      blocks = b["type"] == "blocks" # the body ends in content blocks, not a string
      ok, err = mcp ? [blocks ? "CallToolResult::success(s)" : "CallToolResult::success(vec![ContentBlock::text(s)])", "CallToolResult::error(vec![ContentBlock::text(e)])"] : %w[s e]
      ok_type = blocks ? "Vec<ContentBlock>" : "String"
      open, call = closure_wrap(b)
      [mcp ? "Ok(match #{open}Result<#{ok_type}, String> {" : "match #{open}Result<#{ok_type}, String> {",
       *b["locals"].map { |l| "    #{l}" },
       "    Ok(#{b['expr']})",
       "#{call} {",
       "    Ok(s) => #{ok},",
       "    Err(e) => #{err},",
       mcp ? "})" : "}"]
    end

    # Field options the generated server enforces itself (the JSON schema only advises the client).
    CHECKED_OPTIONS = %w[min max exclusive_min exclusive_max multiple_of min_length max_length pattern enum min_items max_items].freeze
    ANNOTATION_ATTRS = { "read_only" => "read_only_hint", "destructive" => "destructive_hint",
                         "idempotent" => "idempotent_hint", "open_world" => "open_world_hint" }.freeze

    # The params/output structs that must derive Clone: the element of a list(:Name) field is cloned when it is
    # indexed or built by select/reject/find, plus every struct reachable from one (a cloned struct needs its own
    # fields Clone too). With no object list the set is empty, so the derives do not change.
    def clone_structs(ir)
      all = (ir["params"] + ir["outputs"].to_a).to_h { |p| [p["name"], p] }
      fields = (ir["params"] + ir["outputs"].to_a).flat_map { |p| p["fields"] }
      seen = {}
      stack = fields.filter_map { |f| CompositeTypes.object_list_name(f["type"]) || CompositeTypes.object_map_name(f["type"]) }
      until stack.empty?
        name = stack.pop
        next if seen[name]

        seen[name] = true
        p = all[name] or next
        p["fields"].each do |f|
          stack << f["type"] if f["type"].match?(CAMEL)
          inner = CompositeTypes.object_list_name(f["type"]) || CompositeTypes.object_map_name(f["type"])
          stack << inner if inner
        end
      end
      seen
    end

    # Does this params struct (or an object nested in it) have constraints the server enforces itself?
    def checked?(params, ir = nil)
      params["fields"].any? do |f|
        CHECKED_OPTIONS.any? { |k| f.key?(k) } ||
          (ir && (nested = f["type"].match?(CAMEL) ? f["type"] : CompositeTypes.object_list_name(f["type"]) || CompositeTypes.object_map_name(f["type"])) &&
            (inner = ir["params"].find { |x| x["name"] == nested }) && checked?(inner, ir))
      end
    end

    # The Rust type of a field: scalars, lists, or the name of a nested params struct.
    def field_rust_type(type)
      case type
      when "string_list" then "Vec<String>"
      when "i64_list" then "Vec<i64>"
      when "f64_list" then "Vec<f64>"
      when CompositeTypes::MAP_FIELD, CompositeTypes::MAP_OF_MAP_FIELD
        CompositeTypes.map_rust(CompositeTypes.field_symbol(type).then { |s| CompositeTypes.map_value(s) })
      when CompositeTypes::OBJECT_LIST_FIELD then "Vec<#{CompositeTypes.object_list_name(type)}>"
      when CAMEL then type
      when CompositeTypes::OPAQUE_FIELD then CompositeTypes::Opaque.rust(type)
      when CompositeTypes::OPAQUE_LIST_FIELD then "Vec<#{CompositeTypes::Opaque.rust(type[CompositeTypes::OPAQUE_LIST_FIELD, 1])}>"
      else TYPES.fetch(type.to_sym)
      end
    end

    # serde calls this when the field is missing, and schemars reads it for the schema's default.
    def default_fn(struct, f)
      value =
        case f["type"]
        when "string" then "#{RmcpDsl.rstr(f['default'])}.to_string()"
        when "f64" then f["default"].to_f.to_s
        when "string_list" then "vec![#{f['default'].map { |v| "#{RmcpDsl.rstr(v)}.to_string()" }.join(', ')}]"
        when "i64_list" then "vec![#{f['default'].join(', ')}]"
        when "f64_list" then "vec![#{f['default'].map { |v| v.to_f.to_s }.join(', ')}]"
        else f["default"].to_s
        end
      ["fn #{default_name(struct, f)}() -> #{field_rust_type(f['type'])} {", "    #{value}", "}"]
    end

    def default_name(struct, f) = "default_#{struct.gsub(/([a-z0-9])([A-Z])/, '\1_\2').downcase}_#{f['name']}"

    # A numeric bound as a Rust literal of the field's type (f64 needs a decimal point).
    def bound(field, value) = field["type"] == "f64" ? value.to_f.to_s : value.to_s

    # The #[schemars(...)] attributes of a field: its description and JSON schema constraints.
    def field_attrs(f, struct)
      attrs = []
      attrs << "#[schemars(description = #{RmcpDsl.rstr(f['description'])})]" if f["description"]
      bounds = %w[min max].select { |k| f.key?(k) }.map { |k| "#{k} = #{bound(f, f[k])}" }
      attrs << "#[schemars(range(#{bounds.join(', ')}))]" unless bounds.empty?
      if CompositeTypes.map_field_text?(f["type"]) # a map is an object: schema bounds use min/maxProperties
        bounds = []
        bounds << "\"minProperties\" = #{f['min_items']}" if f["min_items"]
        bounds << "\"maxProperties\" = #{f['max_items']}" if f["max_items"]
        attrs << "#[schemars(extend(#{bounds.join(', ')}))]" unless bounds.empty?
      else
        lengths = %w[min max].select { |k| f.key?("#{k}_length") || f.key?("#{k}_items") }.map { |k| "#{k} = #{f["#{k}_length"] || f["#{k}_items"]}" }
        attrs << "#[schemars(length(#{lengths.join(', ')}))]" unless lengths.empty?
      end
      attrs << "#[schemars(regex(pattern = #{RmcpDsl.rstr(f['pattern'])}))]" if f["pattern"]
      attrs << "#[schemars(extend(\"enum\" = [#{f['enum'].map { |v| RmcpDsl.rstr(v) }.join(', ')}]))]" if f["enum"]
      attrs << "#[serde(default = \"#{default_name(struct, f)}\")]" if f.key?("default")
      attrs << "#[schemars(extend(\"format\" = #{RmcpDsl.rstr(f['format'])}))]" if f["format"]
      extra = []
      extra << "\"exclusiveMinimum\" = #{bound(f, f['exclusive_min'])}" if f["exclusive_min"]
      extra << "\"exclusiveMaximum\" = #{bound(f, f['exclusive_max'])}" if f["exclusive_max"]
      extra << "\"multipleOf\" = #{bound(f, f['multiple_of'])}" if f["multiple_of"]
      attrs << "#[schemars(extend(#{extra.join(', ')}))]" unless extra.empty?
      attrs
    end

    # impl P { fn check(&self) }: rejects values that break a constraint, with an error message.
    def check_impl(params, ir)
      body = params["fields"].flat_map { |f| field_checks(f, ir) }
      ["impl #{params['name']} {", "    fn check(&self) -> Result<(), String> {",
       *body.map { |l| "        #{l}" }, "        Ok(())", "    }", "}"]
    end

    # The min_items/max_items checks for a map or list variable `var` (one entry-count test per bound).
    def item_checks(var, f, name)
      tests = []
      fail_if = lambda do |cond, fmt, *args|
        tests.push("if #{cond} {", "    return Err(format!(#{RmcpDsl.rstr(fmt)}, #{[name, *args].join(', ')}));", "}")
      end
      fail_if.call("#{var}.len() < #{f['min_items']}", "error: invalid value for {}: it has {} items, fewer than the minimum of {}", "#{var}.len()", f["min_items"].to_s) if f["min_items"]
      fail_if.call("#{var}.len() > #{f['max_items']}", "error: invalid value for {}: it has {} items, more than the maximum of {}", "#{var}.len()", f["max_items"].to_s) if f["max_items"]
      tests
    end

    def field_checks(f, ir)
      name = RmcpDsl.rstr(f["name"])
      if (oname = CompositeTypes.object_list_name(f["type"])) # a list of objects: size limits and every element
        inner = ir["params"].find { |x| x["name"] == oname }
        tests = []
        fail_if = lambda do |cond, fmt, *args|
          tests.push("if #{cond} {", "    return Err(format!(#{RmcpDsl.rstr(fmt)}, #{[name, *args].join(', ')}));", "}")
        end
        fail_if.call("v.len() < #{f['min_items']}", "error: invalid value for {}: it has {} items, fewer than the minimum of {}", "v.len()", f["min_items"].to_s) if f["min_items"]
        fail_if.call("v.len() > #{f['max_items']}", "error: invalid value for {}: it has {} items, more than the maximum of {}", "v.len()", f["max_items"].to_s) if f["max_items"]
        if inner && checked?(inner, ir)
          tests.push("if let Err(e) = v.iter().try_for_each(|e| e.check()) {", "    return Err(e);", "}")
        end
        return [] if tests.empty?

        return f["optional"] ? ["if let Some(v) = &self.#{f['name']} {", *tests.map { |l| "    #{l}" }, "}"] : ["{", "    let v = &self.#{f['name']};", *tests.map { |l| "    #{l}" }, "}"]
      end
      if CompositeTypes.map_field_text?(f["type"]) # maps: entry-count bounds, and nested values
        tests = item_checks("v", f, name)
        if (mname = CompositeTypes.object_map_name(f["type"]))
          inner = ir["params"].find { |x| x["name"] == mname }
          tests.push("if let Err(e) = v.values().try_for_each(|e| e.check()) {", "    return Err(e);", "}") if inner && checked?(inner, ir)
        elsif CompositeTypes.map_of_map_name(f["type"])
          inner = item_checks("inner", f, name)
          tests.push("for inner in v.values() {", *inner.map { |l| "    #{l}" }, "}") unless inner.empty?
        end
        return [] if tests.empty?

        return f["optional"] ? ["if let Some(v) = &self.#{f['name']} {", *tests.map { |l| "    #{l}" }, "}"] : ["{", "    let v = &self.#{f['name']};", *tests.map { |l| "    #{l}" }, "}"]
      end
      if f["type"].match?(CAMEL) # a nested object checks itself
        inner = ir["params"].find { |x| x["name"] == f["type"] }
        return [] unless inner && checked?(inner, ir)

        if f["optional"]
          return ["if let Some(v) = &self.#{f['name']} {", "    if let Err(e) = v.check() {", "        return Err(e);", "    }", "}"]
        end
        return ["if let Err(e) = self.#{f['name']}.check() {", "    return Err(e);", "}"]
      end
      tests = []
      fail_if = lambda do |cond, fmt, *args|
        tests.push("if #{cond} {", "    return Err(format!(#{RmcpDsl.rstr(fmt)}, #{[name, *args].join(', ')}));", "}")
      end
      fail_if.call("*v < #{bound(f, f['min'])}", "error: invalid value for {}: {} is below the minimum of {}", "v", RmcpDsl.rstr(bound(f, f["min"]))) if f["min"]
      fail_if.call("*v > #{bound(f, f['max'])}", "error: invalid value for {}: {} is above the maximum of {}", "v", RmcpDsl.rstr(bound(f, f["max"]))) if f["max"]
      fail_if.call("*v <= #{bound(f, f['exclusive_min'])}", "error: invalid value for {}: {} is not above the exclusive minimum of {}", "v", RmcpDsl.rstr(bound(f, f["exclusive_min"]))) if f["exclusive_min"]
      fail_if.call("*v >= #{bound(f, f['exclusive_max'])}", "error: invalid value for {}: {} is not below the exclusive maximum of {}", "v", RmcpDsl.rstr(bound(f, f["exclusive_max"]))) if f["exclusive_max"]
      fail_if.call("*v % #{f['multiple_of']} != 0", "error: invalid value for {}: {} is not a multiple of {}", "v", f["multiple_of"].to_s) if f["multiple_of"]
      if f["min_length"]
        fail_if.call("v.chars().count() < #{f['min_length']}", "error: invalid value for {}: it has {} characters, fewer than the minimum of {}",
                     "v.chars().count()", f["min_length"].to_s)
      end
      if f["max_length"]
        fail_if.call("v.chars().count() > #{f['max_length']}", "error: invalid value for {}: it has {} characters, more than the maximum of {}",
                     "v.chars().count()", f["max_length"].to_s)
      end
      if f["min_items"]
        fail_if.call("v.len() < #{f['min_items']}", "error: invalid value for {}: it has {} items, fewer than the minimum of {}", "v.len()", f["min_items"].to_s)
      end
      if f["max_items"]
        fail_if.call("v.len() > #{f['max_items']}", "error: invalid value for {}: it has {} items, more than the maximum of {}", "v.len()", f["max_items"].to_s)
      end
      fail_if.call("!#{f['pattern_id']}.is_match(v)", "error: invalid value for {}: {:?} does not match the pattern {}", "v", RmcpDsl.rstr(f["pattern"])) if f["pattern"]
      if f["enum"]
        list = f["enum"].map { |v| RmcpDsl.rstr(v) }.join(", ")
        fail_if.call("![#{list}].contains(&v.as_str())", "error: invalid value for {}: {:?} is not one of {}", "v", RmcpDsl.rstr(f["enum"].join(", ")))
      end
      return [] if tests.empty?

      if f["optional"]
        ["if let Some(v) = &self.#{f['name']} {", *tests.map { |l| "    #{l}" }, "}"]
      else
        ["{", "    let v = &self.#{f['name']};", *tests.map { |l| "    #{l}" }, "}"]
      end
    end

    # #[tool(description = ..., annotations(...))]: the annotations tell a client whether a tool is safe to
    # call without asking.
    def tool_attr(tool)
      ann = tool["annotations"] || {}
      parts = []
      parts << "title = #{RmcpDsl.rstr(ann['title'])}" if ann["title"]
      ANNOTATION_ATTRS.each { |key, rust| parts << "#{rust} = #{ann[key]}" if ann.key?(key) }
      extra = parts.empty? ? "" : ", annotations(#{parts.join(', ')})"
      extra = ", title = #{RmcpDsl.rstr(ann['title'])}#{extra}" if ann["title"]
      extra += ", icons = #{icon_list(tool['icon'])}" if tool["icon"]
      extra += ", meta = #{meta_expr(tool['meta'])}" if tool["meta"]
      extra += ", input_schema = #{input_schema_expr(tool['input_schema'])}" if tool["input_schema"]
      "    #[tool(description = #{RmcpDsl.rstr(tool['description'])}#{extra})]"
    end

    # A prompt method: the body's string becomes one user message. A broken constraint or a failure in the
    # body is a protocol error (invalid params), because a prompt has no error-result form.
    def prompt_fn(pr, ir)
      prm = ir["params"].find { |x| x["name"] == pr["params"] }
      messages = pr["messages"] || [{ "role" => "user", "body" => pr["body"] }]
      used = messages.flat_map { |m| m["body"]["args"] }.uniq
      pat =
        if used.empty? then "_"
        else "#{prm['name']} { #{used.join(', ')}#{used.size < prm['fields'].size ? ', ..' : ''} }"
        end
      checked = checked?(prm, ir)
      head =
        if checked
          ["    async fn prompt_#{pr['name']}(&self, Parameters(params): Parameters<#{prm['name']}>) -> Result<Vec<PromptMessage>, rmcp::ErrorData> {",
           "        if let Err(e) = params.check() {",
           "            return Err(rmcp::ErrorData::invalid_params(e, None));",
           "        }",
           *(used.empty? ? [] : ["        let #{pat} = params;"])]
        else
          ["    async fn prompt_#{pr['name']}(&self, Parameters(#{pat}): Parameters<#{prm['name']}>) -> Result<Vec<PromptMessage>, rmcp::ErrorData> {"]
        end
      attrs = "name = #{RmcpDsl.rstr(pr['name'])}, description = #{RmcpDsl.rstr(pr['description'])}"
      attrs += ", title = #{RmcpDsl.rstr(pr['title'])}" if pr["title"]
      attrs += ", icons = #{icon_list(pr['icon'])}" if pr["icon"]
      attrs += ", meta = #{meta_expr(pr['meta'])}" if pr["meta"]
      # Each message is computed on its own; the first one that fails ends the prompt.
      built = messages.flat_map do |m|
        b = m["body"]
        role = m["role"] == "assistant" ? "Role::Assistant" : "Role::User"
        open, call = closure_wrap(b)
        if b["type"] == "blocks"
          ["        match #{open}Result<Vec<rmcp::model::ContentBlock>, String> {",
           *b["locals"].map { |l| "            #{l}" },
           "            Ok(#{b['expr']})",
           "#{call} {",
           "            Ok(bs) => messages.extend(bs.into_iter().map(|b| PromptMessage::new(#{role}.clone(), b))),",
           "            Err(e) => return Err(rmcp::ErrorData::invalid_params(e, None)),",
           "        }"]
        else
          ["        match #{open}Result<String, String> {",
           *b["locals"].map { |l| "            #{l}" },
           "            Ok(#{b['expr']})",
           "#{call} {",
           "            Ok(s) => messages.push(PromptMessage::new_text(#{role}, s)),",
           "            Err(e) => return Err(rmcp::ErrorData::invalid_params(e, None)),",
           "        }"]
        end
      end
      ["    #[prompt(#{attrs})]", *head,
       "        let mut messages: Vec<PromptMessage> = Vec::new();",
       *built,
       "        Ok(messages)",
       "    }"]
    end

    # The contents of a resource, computed on every read. Always a Result so a body that can fail needs no
    # special case. The read uri is a parameter, so each content's `uri:` defaults to it; a plain string body
    # still becomes one text content with the resource's MIME type.
    def resource_fn(res, ir)
      b = res["body"]
      verb = b["uses_async"] ? "async fn" : "fn"
      uses_uri = b["type"] == "string" || b["uses_uri"]
      uri = uses_uri ? "uri" : "_uri"
      body =
        if b["type"] == "string"
          mime = res["mime_type"] ? ".with_mime_type(#{RmcpDsl.rstr(res['mime_type'])})" : ""
          "vec![ResourceContents::text(#{b['expr']}, uri)#{mime}]"
        else
          b["expr"]
        end
      if res["template"]
        prm = ir["params"].find { |x| x["name"] == res["params"] }
        unpack = b["args"].empty? ? [] : ["        let #{prm['name']} { #{b['args'].join(', ')}#{b['args'].size < prm['fields'].size ? ', ..' : ''} } = params;"]
        return ["    #{verb} resource_#{res['name']}(&self, #{b['args'].empty? ? '_params' : 'params'}: #{prm['name']}, #{uri}: &str) -> Result<Vec<ResourceContents>, String> {",
                *unpack,
                *b["locals"].map { |l| "        #{l}" },
                "        Ok(#{body})",
                "    }"]
      end
      ["    #{verb} resource_#{res['name']}(&self, #{uri}: &str) -> Result<Vec<ResourceContents>, String> {",
       *b["locals"].map { |l| "        #{l}" },
       "        Ok(#{body})",
       "    }"]
    end

    def templates?(ir) = ir["resources"].to_a.any? { |res| res["template"] }

    def template_vars?(ir, &test) = ir["resources"].to_a.any? { |res| res["vars"].to_a.any?(&test) }

    # {x*}: the value is a comma-separated list, each item percent-decoded; the empty string is the empty list.
    PERCENT_LIST = <<~'RS'
      fn percent_list(s: &str) -> Result<Vec<String>, String> {
          if s.is_empty() {
              return Ok(Vec::new());
          }
          s.split(',').map(percent_decode).collect()
      }
    RS

    # {?q,limit}: form-style query variables (RFC 6570). A variable that is not in the query is None; one that
    # appears twice is refused, because which value was meant is a guess. Other parameters are ignored.
    QUERY_PARAM = <<~'RS'
      fn query_param(query: Option<&str>, name: &str) -> Result<Option<String>, String> {
          let mut found: Option<String> = None;
          for pair in query.unwrap_or("").split('&').filter(|p| !p.is_empty()) {
              let (key, value) = pair.split_once('=').unwrap_or((pair, ""));
              if percent_decode(key)? == name {
                  if found.is_some() {
                      return Err("it appears twice in the query".to_string());
                  }
                  found = Some(percent_decode(value)?);
              }
          }
          Ok(found)
      }
    RS

    # A uri placeholder's value arrives percent-encoded (RFC 6570 expands it that way); a bad escape is the
    # caller's mistake and is reported as one.
    PERCENT_DECODE = <<~'RS'
      fn percent_decode(s: &str) -> Result<String, String> {
          let bytes = s.as_bytes();
          let mut out = Vec::with_capacity(bytes.len());
          let mut i = 0;
          while i < bytes.len() {
              if bytes[i] == b'%' {
                  let hex = s.get(i + 1..i + 3).filter(|h| h.bytes().all(|c| c.is_ascii_hexdigit()));
                  match hex.and_then(|h| u8::from_str_radix(h, 16).ok()) {
                      Some(b) => out.push(b),
                      None => return Err(format!("{:?} is not a valid escape", s.get(i..(i + 3).min(s.len())).unwrap_or("%"))),
                  }
                  i += 3;
              } else {
                  out.push(bytes[i]);
                  i += 1;
              }
          }
          String::from_utf8(out).map_err(|_| "the decoded bytes are not valid UTF-8".to_string())
      }
    RS

    def icon_list(url) = "vec![rmcp::model::Icon::new(#{RmcpDsl.rstr(url)})]"

    # `input_schema:` is the tool's whole input schema as a JSON object (rmcp wants an object, not a value).
    def input_schema_expr(value) = "rmcp::serde_json::json!(#{json_rust(value)}).as_object().cloned().unwrap_or_default()"

    # `meta:` is a JSON literal checked by the reader; it becomes the `_meta` object of a tool, prompt or resource.
    def meta_expr(value) = "meta_object(rmcp::serde_json::json!(#{json_rust(value)}))"

    def json_rust(value) = JsonLiteral.rust(value)

    def meta?(ir) = (ir["tools"].to_a + ir["prompts"].to_a + ir["resources"].to_a).any? { |x| x["meta"] }

    # MetaObject is a newtype around a JSON object; the reader has already checked that the literal is one.
    META_OBJECT = <<~'RS'
      fn meta_object(value: rmcp::serde_json::Value) -> rmcp::model::MetaObject {
          match value {
              rmcp::serde_json::Value::Object(map) => rmcp::model::MetaObject(map),
              _ => rmcp::model::MetaObject::new(),
          }
      }
    RS

    # The prompts and resource templates completion applies to; a tool's arguments are not a Reference and
    # are never completed. `complete` blocks and `complete:`/`enum:` fields are found on these sources.
    def completion_sources(ir)
      ir["prompts"].to_a + ir["resources"].to_a.select { |res| res["template"] }
    end

    # The fields of one completion source's params struct.
    def completion_fields(ir, src)
      ir["params"].find { |x| x["name"] == src["params"] }["fields"]
    end

    def completions?(ir)
      completion_sources(ir).any? do |src|
        src["complete_body"] || completion_fields(ir, src).any? { |f| f["enum"] || f["complete"] }
      end
    end

    # The match arms for one argument list: an enum offers its values, a `complete:` field calls its helper,
    # a `complete` block runs for every argument the reference has, and any other argument has nothing to
    # offer (empty, as rmcp's default does). A name the prompt or template does not have is invalid params.
    def completion_arms(ir, src, key, what)
      prm = ir["params"].find { |x| x["name"] == src["params"] }
      if src["complete_body"]
        names = prm["fields"].map { |f| RmcpDsl.rstr(f["name"]) }
        pattern = names.size == 1 ? names[0] : "(#{names.join(' | ')})"
        return ["                (#{key}, arg @ #{pattern}) => {",
                "                    let arg = arg.to_string();",
                "                    let typed = typed.to_string();",
                *complete_body_value(src["complete_body"]).map { |l| "                    #{l}" },
                "                },",
                "                (#{key}, other) => return Err(rmcp::ErrorData::invalid_params(format!(\"#{what} `{}` has no argument `{}`\", #{key}, other), None)),"]
      end
      fields = prm["fields"].map do |f|
        field = RmcpDsl.rstr(f["name"])
        if f["enum"]
          "                (#{key}, #{field}) => vec![#{f['enum'].map { |v| "#{RmcpDsl.rstr(v)}.to_string()" }.join(', ')}],"
        elsif f["complete"]
          "                (#{key}, #{field}) => #{completer_call(ir, f['complete'])},"
        else
          "                (#{key}, #{field}) => return Ok(CompleteResult::default()),"
        end
      end
      [*fields,
       "                (#{key}, other) => return Err(rmcp::ErrorData::invalid_params(format!(\"#{what} `{}` has no argument `{}`\", #{key}, other), None)),"]
    end

    # A `complete:` field calls `helper_name(typed)`. A helper that can fail returns a Result; an error in a
    # completion dropdown becomes no values rather than a protocol error.
    def completer_call(ir, name)
      call = "helper_#{name}(typed.to_string())"
      helper = ir["user_helpers"].to_a.find { |h| h["name"] == name }
      call = "#{call}.await" if helper && helper["async"]
      helper && helper["body"]["fallible"] ? "match #{call} { Ok(v) => v, Err(_) => Vec::new() }" : call
    end

    # The Rust for a `complete` block body, an expression of type Vec<String>; `arg` and `typed` are in scope
    # as Strings. A fallible body runs in a closure and a failure becomes no values.
    def complete_body_value(body)
      if body["fallible"]
        ["(|| -> Result<Vec<String>, String> {",
         *body["locals"].map { |l| "    #{l}" },
         "    Ok(#{body['expr']})",
         "})().unwrap_or_default()"]
      else
        ["{", *body["locals"].map { |l| "    #{l}" }, "    #{body['expr']}", "}"]
      end
    end

    # completion/complete. rmcp's own default answers with an empty CompleteResult, so anything this server has
    # nothing to offer for gets exactly that; an enum field offers its values, a `complete:` field calls its
    # helper, and a `complete` block answers for its reference's arguments. Every answer is filtered to the
    # text typed so far.
    def complete_lines(ir)
      prompt_arms = ir["prompts"].to_a.flat_map { |pr| completion_arms(ir, pr, RmcpDsl.rstr(pr["name"]), "prompt") }
      template_arms = ir["resources"].to_a.select { |res| res["template"] }
                                     .flat_map { |res| completion_arms(ir, res, RmcpDsl.rstr(res["uri"]), "resource template") }
      ["    async fn complete(&self, request: CompleteRequestParams, _context: RequestContext<RoleServer>) -> Result<CompleteResult, rmcp::ErrorData> {",
       "        let typed = request.argument.value.as_str();",
       "        let values: Vec<String> = match &request.r#ref {",
       "            Reference::Prompt(p) => match (p.name.as_str(), request.argument.name.as_str()) {",
       *prompt_arms,
       "                (name, _) => return Err(rmcp::ErrorData::invalid_params(format!(\"unknown prompt `{name}`\"), None)),",
       "            },",
       "            Reference::Resource(t) => match (t.uri.as_str(), request.argument.name.as_str()) {",
       *template_arms,
       "                (uri, _) => return Err(rmcp::ErrorData::invalid_params(format!(\"unknown resource template `{uri}`\"), None)),",
       "            },",
       "            _ => return Ok(CompleteResult::default()),",
       "        };",
       "        // At most 100 values go out; total and hasMore say how many matched (MCP completion).",
       "        let all: Vec<String> = values.into_iter().filter(|v| v.starts_with(typed)).collect();",
       "        let total = all.len();",
       "        let shown: Vec<String> = all.into_iter().take(CompletionInfo::MAX_VALUES).collect();",
       "        match CompletionInfo::with_pagination(shown, Some(total as u32), total > CompletionInfo::MAX_VALUES) {",
       "            Ok(info) => Ok(CompleteResult::new(info)),",
       "            Err(e) => Err(rmcp::ErrorData::internal_error(e, None)),",
       "        }",
       "    }"]
    end

    def tasks?(ir) = ir["tools"].any? { |t| t["task"] }

    # A tool body changed the advertised list at run time (hide_tool/show_tool); the server then writes
    # list_tools and call_tool itself and advertises the tools/list_changed capability.
    def tool_visibility?(ir) = ir["tools"].any? { |t| t["body"]["tool_visibility"] }

    # The settings Settings carries: all but one only `port: setting(:name)` reads (see http_port_fn).
    def settings_list(ir) = ir["settings"].to_a.reject { |s| s["port_only"] }

    def settings?(ir) = !settings_list(ir).empty?

    # `transport :http, auth_setting: :name`: a layer in front of /mcp that lets a request through only when it carries
    # `Authorization: Bearer <the setting's value>`. Anything else is a 401 with a `WWW-Authenticate: Bearer` challenge, before
    # rmcp sees the request. The comparison does not stop at the first differing byte.
    def http_auth?(ir) = http?(ir) && !ir["auth_setting"].nil?

    # What follows nest_service on the router: the bearer layer, or the OAuth layer plus the metadata route (added after
    # the layer, so the layer does not wrap it).
    def router_auth(ir)
      if http_oauth?(ir)
        ".layer(axum::middleware::from_fn(require_oauth)).route(\"/.well-known/oauth-protected-resource\", axum::routing::get(protected_resource_metadata))"
      elsif http_auth?(ir)
        ".layer(axum::middleware::from_fn(require_bearer))"
      else
        ""
      end
    end

    def http_auth_runtime(ir)
      field = ir["auth_setting"]
      [
        *BEARER_TOKEN_FN.lines.map(&:chomp), "",
        "fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {",
        "    a.len() == b.len() && a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0",
        "}", "",
        "async fn require_bearer(req: axum::extract::Request, next: axum::middleware::Next) -> axum::response::Response {",
        "    let allowed = req",
        "        .headers()",
        "        .get(axum::http::header::AUTHORIZATION)",
        "        .and_then(|value| value.to_str().ok())",
        "        .and_then(bearer_token)",
        "        .is_some_and(|token| constant_time_eq(token.as_bytes(), settings().#{field}.as_bytes()));",
        "    if allowed {",
        "        next.run(req).await",
        "    } else {",
        "        axum::response::IntoResponse::into_response((",
        "            axum::http::StatusCode::UNAUTHORIZED,",
        "            [(axum::http::header::WWW_AUTHENTICATE, \"Bearer\")],",
        "            \"unauthorized\",",
        "        ))",
        "    }",
        "}"
      ]
    end


    # `    # `transport :http, oauth_issuer:, oauth_audience:`: the server is an OAuth resource server. A layer in front of /mcp
    # accepts a request only with `Authorization: Bearer <JWT>` that the issuer signed (RS256 or ES256, key found by `kid` in
    # the issuer's JWKS) for this audience and that has not expired. Anything else is a 401 whose WWW-Authenticate points at
    # /.well-known/oauth-protected-resource (RFC 9728), which this server answers without a token. The issuer's metadata is
    # found as RFC 8414 says (then OpenID Connect discovery, then /.well-known/jwks.json). The JWKS is kept for ten minutes
    # and fetched again for a key id it does not know; every attempt, failed or not, is at least thirty seconds after the
    # last, and while the issuer cannot be reached the key already held keeps working.
    def http_oauth?(ir) = http?(ir) && !ir["oauth"].nil?

    # The `Bearer` scheme is matched without regard to case (RFC 7235); both auth layers use it.
    BEARER_TOKEN_FN = <<~'RS'
      fn bearer_token(value: &str) -> Option<&str> {
          let (scheme, token) = value.split_once(' ')?;
          scheme.eq_ignore_ascii_case("bearer").then(|| token.trim())
      }
    RS

    OAUTH_RUNTIME = <<~'RS'
      static JWKS: std::sync::LazyLock<std::sync::Mutex<Option<(std::time::Instant, jsonwebtoken::jwk::JwkSet)>>> =
          std::sync::LazyLock::new(|| std::sync::Mutex::new(None));
      static JWKS_ATTEMPT: std::sync::LazyLock<std::sync::Mutex<Option<std::time::Instant>>> =
          std::sync::LazyLock::new(|| std::sync::Mutex::new(None));

      fn http_get(url: String) -> Result<String, String> {
          let agent = ureq::AgentBuilder::new().timeout(std::time::Duration::from_secs(5)).build();
          agent.get(&url).call().map_err(|e| e.to_string())?.into_string().map_err(|e| e.to_string())
      }

      // Where the issuer describes itself: RFC 8414 first, with the well-known part inserted before the issuer's path, then
      // OpenID Connect discovery in both spellings.
      fn discovery_urls(issuer: &str) -> Vec<String> {
          let (origin, path) = match issuer.find("://").and_then(|i| issuer[i + 3..].find('/').map(|j| i + 3 + j)) {
              Some(at) => (&issuer[..at], &issuer[at..]),
              None => (issuer, ""),
          };
          let mut urls = vec![
              format!("{origin}/.well-known/oauth-authorization-server{path}"),
              format!("{origin}/.well-known/openid-configuration{path}"),
              format!("{issuer}/.well-known/openid-configuration"),
          ];
          urls.dedup();
          urls
      }

      async fn fetch_jwks() -> Result<jsonwebtoken::jwk::JwkSet, String> {
          let issuer = settings().__ISSUER__.trim_end_matches('/').to_string();
          let mut uri = format!("{issuer}/.well-known/jwks.json");
          for url in discovery_urls(&issuer) {
              let body = tokio::task::spawn_blocking(move || http_get(url)).await.map_err(|e| e.to_string())?;
              let found = body
                  .ok()
                  .and_then(|text| serde_json::from_str::<serde_json::Value>(&text).ok())
                  .and_then(|doc| doc.get("jwks_uri").and_then(|value| value.as_str().map(String::from)));
              if let Some(found) = found {
                  uri = found;
                  break;
              }
          }
          let body = tokio::task::spawn_blocking(move || http_get(uri)).await.map_err(|e| e.to_string())??;
          serde_json::from_str(&body).map_err(|e| e.to_string())
      }

      async fn find_key(kid: &str) -> Option<jsonwebtoken::jwk::Jwk> {
          let (age, hit) = {
              let cache = JWKS.lock().ok()?;
              match cache.as_ref() {
                  Some((fetched, set)) => (Some(fetched.elapsed()), set.find(kid).cloned()),
                  None => (None, None),
              }
          };
          if let (Some(age), Some(_)) = (age, &hit) {
              if age < std::time::Duration::from_secs(600) {
                  return hit;
              }
          }
          {
              let mut attempt = JWKS_ATTEMPT.lock().ok()?;
              if let Some(at) = *attempt {
                  if at.elapsed() < std::time::Duration::from_secs(30) {
                      return hit;
                  }
              }
              *attempt = Some(std::time::Instant::now());
          }
          match fetch_jwks().await {
              Ok(set) => {
                  let found = set.find(kid).cloned();
                  *JWKS.lock().ok()? = Some((std::time::Instant::now(), set));
                  found
              }
              Err(_) => hit,
          }
      }

      async fn verify_token(token: &str) -> Result<(), ()> {
          let header = jsonwebtoken::decode_header(token).map_err(|_| ())?;
          let alg = header.alg;
          if !matches!(alg, jsonwebtoken::Algorithm::RS256 | jsonwebtoken::Algorithm::ES256) {
              return Err(());
          }
          let kid = header.kid.ok_or(())?;
          let jwk = find_key(&kid).await.ok_or(())?;
          let key = jsonwebtoken::DecodingKey::from_jwk(&jwk).map_err(|_| ())?;
          let mut validation = jsonwebtoken::Validation::new(alg);
          validation.set_issuer(&[settings().__ISSUER__.as_str()]);
          validation.set_audience(&[settings().__AUDIENCE__.as_str()]);
          validation.set_required_spec_claims(&["exp", "iss", "aud"]);
          jsonwebtoken::decode::<serde_json::Value>(token, &key, &validation).map(|_| ()).map_err(|_| ())
      }

      fn resource_base() -> String {
          __RESOURCE_BASE__
      }

      fn oauth_unauthorized(error: Option<&str>) -> axum::response::Response {
          let metadata = format!("{}/.well-known/oauth-protected-resource", resource_base());
          let challenge = match error {
              Some(code) => format!("Bearer error=\"{code}\", resource_metadata=\"{metadata}\""),
              None => format!("Bearer resource_metadata=\"{metadata}\""),
          };
          axum::response::IntoResponse::into_response((
              axum::http::StatusCode::UNAUTHORIZED,
              [(axum::http::header::WWW_AUTHENTICATE, challenge)],
              "unauthorized",
          ))
      }

      async fn require_oauth(req: axum::extract::Request, next: axum::middleware::Next) -> axum::response::Response {
          let token = req
              .headers()
              .get(axum::http::header::AUTHORIZATION)
              .and_then(|value| value.to_str().ok())
              .and_then(bearer_token)
              .map(str::to_string);
          match token {
              None => oauth_unauthorized(None),
              Some(token) => match verify_token(&token).await {
                  Ok(()) => next.run(req).await,
                  Err(()) => oauth_unauthorized(Some("invalid_token")),
              },
          }
      }

      async fn protected_resource_metadata() -> axum::response::Response {
          let body = serde_json::json!({
              "resource": format!("{}/mcp", resource_base()),
              "authorization_servers": [settings().__ISSUER__.as_str()],
              "bearer_methods_supported": ["header"],
          })
          .to_string();
          axum::response::IntoResponse::into_response(([(axum::http::header::CONTENT_TYPE, "application/json")], body))
      }
    RS

    # The public URL in the metadata and the challenge: the declared setting, else this server on loopback (never the
    # request's Host header, which any client can set).
    def http_oauth_runtime(ir)
      oauth = ir["oauth"]
      base = if oauth["resource"]
               "settings().#{oauth['resource']}.trim_end_matches('/').to_string()"
             else
               ir["port_setting"] ? "format!(\"http://127.0.0.1:{}\", http_port().unwrap_or(#{ir['port']}))" : "format!(\"http://127.0.0.1:#{ir['port']}\")"
             end
      text = OAUTH_RUNTIME.gsub("__ISSUER__", oauth["issuer"]).gsub("__AUDIENCE__", oauth["audience"]).gsub("__RESOURCE_BASE__", base)
      [*BEARER_TOKEN_FN.lines.map(&:chomp), "", *text.lines.map(&:chomp)]
    end

    # The HTTP config and bind address: the defaults, an allowed-Host list a caller not on loopback can add,
    # and a bind address such a caller can dial (the default 127.0.0.1 is loopback-only).
    def http_config(ir)
      calls = []
      hosts = ir["allowed_hosts"] || []
      calls << ".with_allowed_hosts([#{hosts.map { |h| RmcpDsl.rstr(h) }.join(', ')}])" unless hosts.empty?
      origins = ir["allowed_origins"] || []
      calls << ".with_allowed_origins([#{origins.map { |o| RmcpDsl.rstr(o) }.join(', ')}])" unless origins.empty?
      calls << ".with_json_response(true)" if ir["json_response"]
      calls << ".with_legacy_session_mode(false)" if ir["stateless"]
      calls << ".with_sse_keep_alive(Some(std::time::Duration::from_secs(#{ir['sse_keep_alive']})))" if ir["sse_keep_alive"]
      calls << ".with_sse_retry(Some(std::time::Duration::from_secs(#{ir['sse_retry']})))" if ir["sse_retry"]
      calls << ".with_max_request_body_bytes(#{ir['max_body_bytes']})" if ir["max_body_bytes"]
      "rmcp::transport::streamable_http_server::StreamableHttpServerConfig::default()#{calls.join}"
    end

    def http_bind(ir) = ir["bind"] || "127.0.0.1"

    # `port: setting(:name)`: the port is read from the setting's variable when the server starts, before anything else.
    # Unset or empty is the default; a value that is not a port stops the server with that one line, never the default.
    # One function, so a later source (a flag) can be put in front of it.
    # In a composed binary (`composed`) the kernel's `main` hands over the `--port` flag (`set_flag`) and the shared
    # `settings` resolver, pasted into the crate by the kernel, puts it before the variable and the default.
    def http_port_fn(ir, composed: false)
      s = ir["settings"].find { |e| e["name"] == ir["port_setting"] }
      env = RmcpDsl.rstr(s["env"])
      d = s["declared"]
      fix = RmcpDsl.rstr("--#{port_flag(ir)[:name]} #{s['default']} or #{s['env']}=#{s['default']}") if composed
      # the standalone server has no settings module: the same declaration lines as `settings::explain`, spelled out
      unless composed
        w = d["line"].to_s.size
        where = RmcpDsl.rstr("\n#{' ' * (w + 1)}--> #{d['file']}:#{d['line']}\n#{' ' * (w + 2)}|\n #{d['line']} | #{d['text']}\n" \
                             "#{' ' * (w + 2)}= fix: #{s['env']}=#{s['default']}")
      end
      if composed
        return ["static PORT_FLAG: std::sync::OnceLock<(String, Option<String>)> = std::sync::OnceLock::new();",
                "",
                "#[allow(dead_code)]",
                "pub fn set_flag(program: &str, value: Option<String>) {",
                "    let _ = PORT_FLAG.set((program.to_string(), value));",
                "}",
                "",
                "fn http_port() -> Result<u16, String> {",
                "    let (program, flag) = match PORT_FLAG.get() {",
                "        Some((program, flag)) => (program.as_str(), flag.as_deref()),",
                "        None => (\"\", None),",
                "    };",
                "    let fail = |message: String| format!(\"{program}: {message}\");",
                "    let declared = |message: String| crate::settings::explain(fail(message), #{RmcpDsl.rstr(d['file'])}, #{d['line']}, #{RmcpDsl.rstr(d['text'])}, #{fix});",
                "    let env = match std::env::var(#{env}) {",
                "        Ok(value) if !value.is_empty() => Some(value.trim().to_string()),",
                "        Ok(_) | Err(std::env::VarError::NotPresent) => None,",
                "        Err(std::env::VarError::NotUnicode(_)) => return Err(declared(format!(\"{} is not valid UTF-8\", #{env}))),",
                "    };",
                "    let resolved = crate::settings::resolve(#{RmcpDsl.rstr(port_flag(ir)[:name])}, flag, #{env}, env.as_deref(), Some(#{RmcpDsl.rstr(s['default'].to_s)})).map_err(&declared)?;",
                "    // a value that is not a port is the only line printed: the override note is for a flag that is used",
                "    let port = crate::settings::parse::<u16>(&resolved).map_err(declared)?;",
                "    if let Some(warning) = &resolved.warning {",
                "        eprintln!(\"{program}: {warning}\");",
                "    }",
                "    Ok(port)",
                "}"]
      end
      ["fn http_port() -> Result<u16, String> {",
       "    match std::env::var(#{env}) {",
       "        Ok(value) if !value.is_empty() => value",
       "            .trim()",
       "            .parse::<u16>()",
       "            .map_err(|_| format!(\"error: {} is not a port number (0 to 65535): {value}{}\", #{env}, #{where})),",
       "        Ok(_) | Err(std::env::VarError::NotPresent) => Ok(#{s['default']}),",
       "        Err(std::env::VarError::NotUnicode(_)) => Err(format!(\"error: {} is not valid UTF-8{}\", #{env}, #{where})),",
       "    }",
       "}"]
    end

    # A typed setting (`type: :i64`, `:f64`, `:bool`) is read as text like any other, then parsed with Rust's FromStr; a
    # value that does not parse joins the unreadable-variable problems, so the server does not start on a bad number.
    SETTING_RUST = { "i64" => "i64", "f64" => "f64", "bool" => "bool" }.freeze
    SETTING_EXPECT = { "i64" => "an integer", "f64" => "a number", "bool" => "true or false" }.freeze

# The settings the server reads from its environment: read once at startup (load_settings, called from main), then
    # read by bodies as settings().name. A value counts as set when it is not empty. A missing or unreadable variable
    # stops the server with a message that names the variables, never their values; Settings has no Debug, so a value
    # cannot be printed by accident either.
    def settings_runtime(ir)
      list = settings_list(ir)
      typed = list.any? { |s| s["type"] }
      needs_missing = list.any? { |s| !s["optional"] && !s.key?("default") }
      fields = list.map do |s|
        rust = SETTING_RUST.fetch(s["type"], "String")
        "    #{s['name']}: #{s['optional'] ? "Option<#{rust}>" : rust},"
      end
      reads = list.flat_map do |s|
        env = RmcpDsl.rstr(s["env"])
        what = s["description"] ? "#{s['name']}: #{s['description']}" : s["name"]
        next typed_setting_read(s, env, what) if s["type"]

        if s.key?("default")
          ["    let #{s['name']} = read(#{env}, &mut problems).unwrap_or_else(|| #{RmcpDsl.rstr(s['default'])}.to_string());"]
        elsif s["optional"]
          ["    let #{s['name']} = read(#{env}, &mut problems);"]
        else
          ["    let #{s['name']} = read(#{env}, &mut problems);",
           "    if #{s['name']}.is_none() {",
           "        missing.push(#{RmcpDsl.rstr(setting_missing_entry(s, what))});",
           "    }"]
        end
      end
      build = list.map { |s| "        #{s['name']}: #{s['name']}#{s['optional'] || s.key?('default') ? '' : '.unwrap_or_default()'}," }
      ["struct Settings {", *fields, "}", "",
       "static SETTINGS: std::sync::OnceLock<Settings> = std::sync::OnceLock::new();", "",
       "fn settings() -> &'static Settings {",
       "    SETTINGS.get().expect(\"settings are loaded before the server starts\")",
       "}", "",
       "fn load_settings() -> Result<Settings, String> {",
       "    fn read(env: &str, problems: &mut Vec<String>) -> Option<String> {",
       "        match std::env::var(env) {",
       "            Ok(value) if !value.is_empty() => Some(value),",
       "            Ok(_) | Err(std::env::VarError::NotPresent) => None,",
       "            Err(std::env::VarError::NotUnicode(_)) => {",
       "                problems.push(format!(\"  {env} is not valid UTF-8\"));",
       "                None",
       "            }",
       "        }",
       "    }",
       *(typed ? setting_parser : []),
       "    let #{needs_missing ? 'mut ' : ''}missing: Vec<&str> = Vec::new();",
       "    let mut problems: Vec<String> = Vec::new();",
       *reads,
       "    if !missing.is_empty() || !problems.is_empty() {",
       "        let mut message = String::new();",
       "        if !missing.is_empty() {",
       "            message.push_str(\"error: the server needs these environment variables:\\n\");",
       "            message.push_str(&missing.join(\"\\n\"));",
       "            message.push('\\n');",
       "        }",
       "        if !problems.is_empty() {",
       "            message.push_str(\"error: unreadable environment variables:\\n\");",
       "            message.push_str(&problems.join(\"\\n\"));",
       "            message.push('\\n');",
       "        }",
       "        message.push_str(\"Set them in the environment of the process that starts this server (a .env file is not read).\");",
       "        return Err(message);",
       "    }",
       "    Ok(Settings {", *build, "    })",
       "}"]
    end

    # Each `file`: file_path_<name>() is the path the `env:` variable names when it is set, else where the compiler
    # found the file. file_text_<name>() (for a file a body reads) reads it from disk on every call, so an edit needs
    # no rebuild, and re-checks its entries unless `unchecked: %i[each_read]`. check_files() runs at startup.
    def files_runtime(ir)
      files = ir["files"].to_a
      return [] if files.empty?

      out = files.any? { |f| !f["entries"].empty? } ? FILE_CHECK.lines.map(&:chomp) + [""] : []
      files.each do |f|
        name = f["name"]
        built = "std::path::PathBuf::from(#{RmcpDsl.rstr(f['real'])})"
        path = f["env"] ? "match std::env::var(#{RmcpDsl.rstr(f['env'])}) { Ok(p) if !p.is_empty() => std::path::PathBuf::from(p), _ => #{built} }" : built
        out.push("fn file_path_#{name}() -> std::path::PathBuf {", "    #{path}", "}", "")
        out.push("static FILE_ENTRIES_#{name.upcase}: &[FileEntry] = &[", *file_entry_rows(f), "];", "") unless f["entries"].empty?
        next unless f["text_read"]

        recheck = !f["entries"].empty? && !f["unchecked"].include?("each_read")
        out.push("fn file_text_#{name}() -> Result<String, String> {",
                 "    let path = file_path_#{name}();",
                 "    let text = std::fs::read_to_string(&path).map_err(|e| format!(\"error: cannot read file `#{name}` at {}: {e}\", path.display()))?;",
                 *(recheck ? ["    check_file_entries(#{RmcpDsl.rstr(name)}, &path, &text, FILE_ENTRIES_#{name.upcase})?;"] : []),
                 "    Ok(text)", "}", "")
      end
      out.push("fn check_files() -> Result<(), String> {")
      files.each do |f|
        name = f["name"]
        out.push("    {", "        let path = file_path_#{name}();",
                 "        let #{f['entries'].empty? ? '_text' : 'text'} = std::fs::read_to_string(&path).map_err(|e| format!(\"error: cannot read file `#{name}` at {}: {e}\", path.display()))?;")
        out << "        check_file_entries(#{RmcpDsl.rstr(name)}, &path, &text, FILE_ENTRIES_#{name.upcase})?;" unless f["entries"].empty?
        out << "    }"
      end
      out.push("    Ok(())", "}", "")
    end

    def file_entry_rows(f)
      f["entries"].map do |e|
        sig = f["sigs"].fetch(e)
        fields = sig["dict_lines"].map { |n, l| "(#{RmcpDsl.rstr(n)}, #{RmcpDsl.rstr(l)})" }.join(", ")
        "    FileEntry { name: #{RmcpDsl.rstr(e)}, header: #{RmcpDsl.rstr(sig['header'])}, dict: #{RmcpDsl.rstr(sig['dict'])}, fields: &[#{fields}] },"
      end
    end

    # The running server's re-check of a `file`'s entries, against what the compiler read (PythonSig): the `def`
    # header and, for a TypedDict parameter, its field lines, each with comments dropped and whitespace collapsed.
    # An empty header means the args check is off, so only the `def`'s existence is checked.
    FILE_CHECK = <<~'RS'
      struct FileEntry {
          name: &'static str,
          header: &'static str,
          dict: &'static str,
          fields: &'static [(&'static str, &'static str)],
      }

      fn py_norm(line: &str) -> String {
          let mut out = String::new();
          let mut quote: Option<char> = None;
          for c in line.chars() {
              match quote {
                  Some(q) if c == q => quote = None,
                  Some(_) => {}
                  None if c == '"' || c == '\'' => quote = Some(c),
                  None if c == '#' => break,
                  None => {}
              }
              out.push(c);
          }
          out.split_whitespace().collect::<Vec<_>>().join(" ")
      }

      fn py_top_level(raw: &str) -> bool {
          !raw.starts_with(' ') && !raw.starts_with('\t')
      }

      fn py_def_header(text: &str, name: &str) -> Option<String> {
          let lines: Vec<&str> = text.lines().collect();
          // From the end: Python keeps the last top-level def of a name.
          for (i, raw) in lines.iter().enumerate().rev() {
              let n = py_norm(raw);
              let rest = n.strip_prefix("async ").unwrap_or(&n);
              let Some(after) = rest.strip_prefix("def ") else { continue };
              if !py_top_level(raw) || !after.starts_with(name) || !after[name.len()..].trim_start().starts_with('(') {
                  continue;
              }
              let mut header = Vec::new();
              let mut depth = 0i32;
              let mut opened = false;
              for line in &lines[i..] {
                  let part = py_norm(line);
                  for c in part.chars() {
                      match c {
                          '(' | '[' | '{' => {
                              depth += 1;
                              opened = true;
                          }
                          ')' | ']' | '}' => depth -= 1,
                          _ => {}
                      }
                  }
                  let done = opened && depth == 0 && part.ends_with(':');
                  header.push(part);
                  if done {
                      return Some(header.join(" ").split_whitespace().collect::<Vec<_>>().join(" "));
                  }
              }
              return None;
          }
          None
      }

      fn py_dict_fields(text: &str, dict: &str) -> Option<Vec<(String, String)>> {
          let lines: Vec<&str> = text.lines().collect();
          let start = lines.iter().rposition(|raw| {
              let n = py_norm(raw);
              py_top_level(raw)
                  && n.strip_prefix("class ").is_some_and(|r| r.starts_with(dict) && r[dict.len()..].trim_start().starts_with('('))
          })?;
          let mut out = Vec::new();
          let mut in_doc: Option<&str> = None;
          for raw in &lines[start + 1..] {
              if let Some(q) = in_doc {
                  if raw.contains(q) {
                      in_doc = None;
                  }
                  continue;
              }
              let n = py_norm(raw);
              if !n.is_empty() && py_top_level(raw) {
                  break;
              }
              if n.is_empty() || n == "pass" {
                  continue;
              }
              if let Some(q) = ["\"\"\"", "'''"].into_iter().find(|q| n.starts_with(q)) {
                  if !(n.len() > 3 && n[3..].contains(q)) {
                      in_doc = Some(q);
                  }
                  continue;
              }
              let field = n.split_once(':').map_or(n.as_str(), |(f, _)| f).trim().to_string();
              out.push((field, n));
          }
          Some(out)
      }

      fn check_file_entries(file: &str, path: &std::path::Path, text: &str, entries: &[FileEntry]) -> Result<(), String> {
          let at = path.display();
          for e in entries {
              let Some(header) = py_def_header(text, e.name) else {
                  return Err(format!("error: {at} has no top-level `def {}(` any more, but file `{file}` lists it in entries:; restore it or rebuild the server", e.name));
              };
              if e.header.is_empty() {
                  continue;
              }
              if header != e.header {
                  return Err(format!("error: `def {}` in {at} changed since the server was built (was `{}`, now `{header}`); rebuild the server so its arguments are checked again", e.name, e.header));
              }
              if e.dict.is_empty() {
                  continue;
              }
              let Some(now) = py_dict_fields(text, e.dict) else {
                  return Err(format!("error: {at} has no `class {}(TypedDict)` any more, which `def {}` takes; restore it or rebuild the server", e.dict, e.name));
              };
              for (name, line) in e.fields {
                  match now.iter().find(|(n, _)| n.as_str() == *name) {
                      None => return Err(format!("error: {at}: field `{name}` of {} is gone; rebuild the server", e.dict)),
                      Some((_, l)) if l.as_str() != *line => {
                          return Err(format!("error: {at}: field `{name}` of {} changed (was `{line}`, now `{l}`); rebuild the server", e.dict));
                      }
                      _ => {}
                  }
              }
              if let Some((n, _)) = now.iter().find(|(n, _)| !e.fields.iter().any(|(f, _)| *f == n.as_str())) {
                  return Err(format!("error: {at}: {} has a field `{n}` the server was built without; rebuild the server", e.dict));
              }
          }
          Ok(())
      }
    RS

    SETTING_FIX_SAMPLE = { "i64" => "8080", "f64" => "1.0", "bool" => "true" }.freeze

    def setting_where(s)
      d = s["declared"]
      return "" unless d

      w = d["line"].to_s.size
      sample = s.key?("default") ? s["default"] : SETTING_FIX_SAMPLE.fetch(s["type"], "<value>")
      "\n#{' ' * (w + 1)}--> #{d['file']}:#{d['line']}\n#{' ' * (w + 2)}|\n #{d['line']} | #{d['text']}\n" \
      "#{' ' * (w + 2)}= fix: #{s['env']}=#{sample}"
    end

    def setting_missing_entry(s, what) = "  #{s['env']}  (#{what})#{setting_where(s)}"

    # The read of one typed setting: the raw text, the missing check for a required one, then the parse.
    def typed_setting_read(s, env, what)
      name = s["name"]
      where = RmcpDsl.rstr(setting_where(s))
      parse = "parse_setting::<#{SETTING_RUST.fetch(s['type'])}>(#{env}, #{name}_raw, #{RmcpDsl.rstr(SETTING_EXPECT.fetch(s['type']))}, #{where}, &mut problems)"
      lines = ["    let #{name}_raw = read(#{env}, &mut problems);"]
      if s.key?("default")
        lines << "    let #{name} = #{parse}.unwrap_or(#{setting_default_rust(s)});"
      elsif s["optional"]
        lines << "    let #{name} = #{parse};"
      else
        lines.push("    if #{name}_raw.is_none() {",
                   "        missing.push(#{RmcpDsl.rstr(setting_missing_entry(s, what))});",
                   "    }",
                   "    let #{name} = #{parse};")
      end
      lines
    end

    def setting_default_rust(s)
      v = s["default"]
      case s["type"]
      when "f64" then Float(v).to_s
      when "i64" then v.negative? ? "(#{v})" : v.to_s
      else v.to_s
      end
    end

    # parse_setting reads a typed setting's text; a failure names the variable and the kind of value it wanted, never the
    # value itself, followed by the declaration line and fix.
    def setting_parser
      ["    fn parse_setting<T: std::str::FromStr>(env: &str, raw: Option<String>, expect: &str, where_: &str, problems: &mut Vec<String>) -> Option<T> {",
       "        let raw = raw?;",
       "        match raw.trim().parse::<T>() {",
       "            Ok(value) => Some(value),",
       "            Err(_) => {",
       "                problems.push(format!(\"  {env} is not {expect}{where_}\"));",
       "                None",
       "            }",
       "        }",
       "    }"]
    end

    # `page_size:` on the server: each list is cut into pages of that many items. The cursor is opaque to clients: here
    # it is `c` and the offset of the page's first item in hex. A cursor that is not one of ours (or points past the
    # end) is invalid params, as the specification says.
    def paged?(ir) = !ir["page_size"].nil?

    def page_fn(ir)
      ["fn page<T>(items: Vec<T>, cursor: Option<&str>) -> Result<(Vec<T>, Option<String>), rmcp::ErrorData> {",
       "    const PAGE_SIZE: usize = #{ir['page_size']};",
       "    let start = match cursor {",
       "        None => 0,",
       "        Some(c) => c",
       "            .strip_prefix('c')",
       "            .and_then(|n| usize::from_str_radix(n, 16).ok())",
       "            .filter(|n| *n <= items.len())",
       "            .ok_or_else(|| rmcp::ErrorData::invalid_params(format!(\"invalid cursor {c:?}\"), None))?,",
       "    };",
       "    let end = (start + PAGE_SIZE).min(items.len());",
       "    let next = (end < items.len()).then(|| format!(\"c{end:x}\"));",
       "    Ok((items.into_iter().skip(start).take(end - start).collect(), next))",
       "}"]
    end

    # list_tools (and list_prompts with get_prompt, which the prompt macro would overwrite) written out with paging.
    def paged_list_lines(ir)
      cache = ["        let supports_cache_hints = context.protocol_version().is_some_and(|version| version >= rmcp::model::ProtocolVersion::V_2026_07_28);"]
      tail = ["            ttl_ms: supports_cache_hints.then_some(0),",
              "            cache_scope: supports_cache_hints.then_some(rmcp::model::CacheScope::Public),"]
      lines = ["    async fn list_tools(&self, request: Option<rmcp::model::PaginatedRequestParams>, context: RequestContext<RoleServer>) -> Result<rmcp::model::ListToolsResult, rmcp::ErrorData> {",
               *cache,
               "        let (tools, next_cursor) = page(#{visible_tools_expr(ir)}, request.and_then(|r| r.cursor).as_deref())?;",
               "        Ok(rmcp::model::ListToolsResult {",
               "            result_type: Some(rmcp::model::ResultType::COMPLETE),",
               "            tools,",
               "            meta: None,",
               "            next_cursor,",
               *tail,
               "        })",
               "    }"]
      return lines if ir["prompts"].to_a.empty?

      [*lines, "",
       "    async fn list_prompts(&self, request: Option<rmcp::model::PaginatedRequestParams>, context: RequestContext<RoleServer>) -> Result<rmcp::model::ListPromptsResult, rmcp::ErrorData> {",
       *cache,
       "        let (prompts, next_cursor) = page(Self::prompt_router().list_all(), request.and_then(|r| r.cursor).as_deref())?;",
       "        Ok(rmcp::model::ListPromptsResult {",
       "            result_type: Some(rmcp::model::ResultType::COMPLETE),",
       "            prompts,",
       "            meta: None,",
       "            next_cursor,",
       *tail,
       "        })",
       "    }",
       "",
       "    async fn get_prompt(&self, request: rmcp::model::GetPromptRequestParams, context: RequestContext<RoleServer>) -> Result<rmcp::model::GetPromptResponse, rmcp::ErrorData> {",
       "        let prompt_context = rmcp::handler::server::prompt::PromptContext::new(self, request.name, request.arguments, context);",
       "        Self::prompt_router().get_prompt(prompt_context).await",
       "    }"]
    end

    # Tools hidden at run time (hide_tool) are kept in one process-wide set, like TASKS, and a hidden tool is
    # left out of list_tools and refused by call_tool as if it did not exist (invalid params, "tool not found").
    def tool_visibility_runtime(ir)
      [
        "// Tools hidden at run time with hide_tool, and shown again with show_tool. One set for the whole",
        "// process, like TASKS, so a tool hidden by one call stays hidden for later calls and clients.",
        "static HIDDEN_TOOLS: std::sync::LazyLock<std::sync::Mutex<std::collections::HashSet<String>>> =",
        "    std::sync::LazyLock::new(|| std::sync::Mutex::new(std::collections::HashSet::new()));",
        "",
        "fn set_tool_hidden(name: &str, hidden: bool) {",
        "    let mut set = HIDDEN_TOOLS.lock().unwrap_or_else(|e| e.into_inner());",
        "    if hidden {",
        "        set.insert(name.to_string());",
        "    } else {",
        "        set.remove(name);",
        "    }",
        "}",
        "",
        "fn tool_hidden(name: &str) -> bool {",
        "    HIDDEN_TOOLS.lock().unwrap_or_else(|e| e.into_inner()).contains(name)",
        "}"
      ]
    end

    # The tools list_tools offers: every route, minus the hidden ones.
    def visible_tools_expr(ir)
      return "Self::tool_router().list_all()" unless tool_visibility?(ir)

      "Self::tool_router().list_all().into_iter().filter(|t| !tool_hidden(&t.name)).collect()"
    end

    # The check a hand-written call_tool starts with: a hidden tool is refused as if it did not exist, with
    # the same invalid-params error rmcp gives an unknown tool.
    def hidden_guard(ir)
      return [] unless tool_visibility?(ir)

      ["        if tool_hidden(&request.name) {",
       "            return Err(rmcp::ErrorData::invalid_params(\"tool not found\", None));",
       "        }"]
    end

    # list_tools with hidden tools left out, for a server that does not page. A paged server filters in
    # paged_list_lines, which already writes list_tools.
    def list_tools_lines(ir)
      ["    async fn list_tools(&self, _request: Option<rmcp::model::PaginatedRequestParams>, context: RequestContext<RoleServer>) -> Result<rmcp::model::ListToolsResult, rmcp::ErrorData> {",
       "        let supports_cache_hints = context.protocol_version().is_some_and(|version| version >= rmcp::model::ProtocolVersion::V_2026_07_28);",
       "        Ok(rmcp::model::ListToolsResult {",
       "            result_type: Some(rmcp::model::ResultType::COMPLETE),",
       "            tools: #{visible_tools_expr(ir)},",
       "            meta: None,",
       "            next_cursor: None,",
       "            ttl_ms: supports_cache_hints.then_some(0),",
       "            cache_scope: supports_cache_hints.then_some(rmcp::model::CacheScope::Public),",
       "        })",
       "    }"]
    end

    # call_tool when no task can be involved: refuse a hidden tool, then route.
    def call_tool_lines(ir)
      ["    async fn call_tool(&self, request: rmcp::model::CallToolRequestParams, context: RequestContext<RoleServer>) -> Result<rmcp::model::CallToolResponse, rmcp::ErrorData> {",
       *hidden_guard(ir),
       "        let call = rmcp::handler::server::tool::ToolCallContext::new(self, request, context);",
       "        Self::tool_router().call(call).await",
       "    }"]
    end

    # Tools that say which resources they change (`updates:`) or that they add or remove some (`resource_list_changed:`).
    def subscribes?(ir) = ir["tools"].any? { |t| t["updates"] }

    def list_changes?(ir) = ir["tools"].any? { |t| t["list_changed"] }

    def notifies?(ir) = subscribes?(ir) || list_changes?(ir)

    # What the server keeps to tell clients about changes. A client on protocol 2026-07-28 opens a subscriptions/listen
    # stream (STREAMS holds its sink, which only lets through what the client asked for); a client on an earlier version
    # calls resources/subscribe and is told about the uris it subscribed to, and about list changes if it initialized
    # (LEGACY). Both lists are one per process, so a notification reaches every client the server is talking to.
    def notify_runtime(ir)
      lines = [
        "static STREAMS: std::sync::Mutex<Vec<rmcp::service::SubscriptionSink>> = std::sync::Mutex::new(Vec::new());",
        "static LEGACY: std::sync::Mutex<Vec<Legacy>> = std::sync::Mutex::new(Vec::new());",
        "",
        "struct Legacy {",
        "    peer: rmcp::service::Peer<RoleServer>,",
        "    uris: Vec<String>,",
        "}",
        "",
        "fn same_peer(a: &rmcp::service::Peer<RoleServer>, b: &rmcp::service::Peer<RoleServer>) -> bool {",
        "    match (a.peer_info(), b.peer_info()) {",
        "        (Some(x), Some(y)) => std::sync::Arc::ptr_eq(&x, &y),",
        "        _ => false,",
        "    }",
        "}",
        "",
        "fn legacy_entry<'a>(list: &'a mut Vec<Legacy>, peer: &rmcp::service::Peer<RoleServer>) -> &'a mut Legacy {",
        "    let at = match list.iter().position(|l| same_peer(&l.peer, peer)) {",
        "        Some(at) => at,",
        "        None => {",
        "            list.push(Legacy { peer: peer.clone(), uris: Vec::new() });",
        "            list.len() - 1",
        "        }",
        "    };",
        "    &mut list[at]",
        "}",
        "",
        "// Tell every client that asked. Runs apart from the tool call, so a slow client never delays the result.",
        "fn notify_resources(updated: Vec<String>, list_changed: bool) {",
        "    tokio::spawn(async move {",
        "        let streams: Vec<rmcp::service::SubscriptionSink> = STREAMS.lock().unwrap_or_else(|e| e.into_inner()).clone();",
        "        let mut closed = Vec::new();",
        "        for sink in &streams {",
        "            let mut results = Vec::new();",
        "            for uri in &updated {",
        "                results.push(sink.notify_resource_updated(uri.clone()).await);",
        "            }",
        "            if list_changed {",
        "                results.push(sink.notify_resource_list_changed().await);",
        "            }",
        "            if results.iter().any(|r| matches!(r, Err(rmcp::service::SubscriptionSendError::SubscriptionClosed))) {",
        "                closed.push(sink.id().clone());",
        "            }",
        "        }",
        "        if !closed.is_empty() {",
        "            STREAMS.lock().unwrap_or_else(|e| e.into_inner()).retain(|s| !closed.contains(s.id()));",
        "        }",
        "        let legacy: Vec<(rmcp::service::Peer<RoleServer>, Vec<String>)> =",
        "            LEGACY.lock().unwrap_or_else(|e| e.into_inner()).iter().map(|l| (l.peer.clone(), l.uris.clone())).collect();",
        "        for (peer, uris) in &legacy {",
        "            if list_changed {",
        "                let _ = peer.notify_resource_list_changed().await;",
        "            }",
        "            for uri in updated.iter().filter(|u| uris.contains(u)) {",
        "                let _ = peer.notify_resource_updated(rmcp::model::ResourceUpdatedNotificationParam::new(uri.clone())).await;",
        "            }",
        "        }",
        "        LEGACY.lock().unwrap_or_else(|e| e.into_inner()).retain(|l| !l.peer.is_transport_closed());",
        "    });",
        "}"
      ]
      if ir["tools"].any? { |t| (t["updates"] || []).any? { |parts| parts.any? { |kind, _| kind == "var" } } }
        lines.concat(["",
                      "// A value in a uri: everything but unreserved characters is percent-encoded ({+x} also keeps reserved ones).",
                      "fn uri_part(value: &str, keep_reserved: bool) -> String {",
                      "    let mut out = String::new();",
                      "    for b in value.bytes() {",
                      "        if b.is_ascii_alphanumeric() || b\"-._~\".contains(&b) || (keep_reserved && b\":/?#[]@!$&'()*+,;=\".contains(&b)) {",
                      "            out.push(b as char);",
                      "        } else {",
                      "            out.push_str(&format!(\"%{:02X}\", b));",
                      "        }",
                      "    }",
                      "    out",
                      "}"])
      end
      lines
    end

    # Is this uri one the server serves? Used to refuse subscribing to a resource that does not exist.
    def known_resource_fn(ir)
      statics = ir["resources"].reject { |r| r["template"] }.map { |r| RmcpDsl.rstr(r["uri"]) }
      templates = ir["resources"].select { |r| r["template"] }.map { |r| "#{r['regex_id']}.is_match(uri)" }
      checks = [(statics.empty? ? nil : "matches!(uri, #{statics.join(' | ')})"), *templates].compact
      ["    fn known_resource(uri: &str) -> bool {", "        #{checks.empty? ? 'false' : checks.join(' || ')}", "    }"]
    end

    # The handler methods: the 2026-07-28 subscriptions/listen stream, the earlier resources/subscribe and unsubscribe,
    # and on_initialized to remember who can be told about list changes.
    def notify_lines(ir)
      accepted = []
      accepted << "        accepted.resources_list_changed = requested.resources_list_changed;" if list_changes?(ir)
      if subscribes?(ir)
        accepted << "        accepted.resource_subscriptions = requested.resource_subscriptions.as_ref().map(|uris| uris.iter().filter(|u| known_resource(u)).cloned().collect());"
      end
      known = ["        fn known_resource(uri: &str) -> bool {", *known_resource_fn(ir)[1..-2].map { |l| "    #{l}" }, "        }"]
      lines = [
        "    fn accepted_subscription_filter(&self, requested: &rmcp::model::SubscriptionFilter) -> Option<rmcp::model::SubscriptionFilter> {",
        *(subscribes?(ir) ? known : []),
        "        let mut accepted = rmcp::model::SubscriptionFilter::new();",
        *accepted,
        "        Some(accepted)",
        "    }",
        "",
        "    async fn listen(&self, context: rmcp::service::SubscriptionContext) -> Result<(), rmcp::ErrorData> {",
        "        STREAMS.lock().unwrap_or_else(|e| e.into_inner()).push(context.sink().clone());",
        "        context.cancelled().await;",
        "        Ok(())",
        "    }",
        "",
        "    async fn on_initialized(&self, context: rmcp::service::NotificationContext<RoleServer>) {",
        "        legacy_entry(&mut LEGACY.lock().unwrap_or_else(|e| e.into_inner()), &context.peer);",
        "    }"
      ]
      return lines unless subscribes?(ir)

      [*lines, "",
       "    #[allow(deprecated)]",
       "    async fn subscribe(&self, request: rmcp::model::SubscribeRequestParams, context: RequestContext<RoleServer>) -> Result<(), rmcp::ErrorData> {",
       *known,
       "        if !known_resource(&request.uri) {",
       "            return Err(rmcp::ErrorData::resource_not_found(format!(\"unknown resource {}\", request.uri), Some(rmcp::serde_json::json!({ \"uri\": request.uri }))));",
       "        }",
       "        let mut legacy = LEGACY.lock().unwrap_or_else(|e| e.into_inner());",
       "        let entry = legacy_entry(&mut legacy, &context.peer);",
       "        if !entry.uris.contains(&request.uri) {",
       "            entry.uris.push(request.uri);",
       "        }",
       "        Ok(())",
       "    }",
       "",
       "    #[allow(deprecated)]",
       "    async fn unsubscribe(&self, request: rmcp::model::UnsubscribeRequestParams, context: RequestContext<RoleServer>) -> Result<(), rmcp::ErrorData> {",
       "        let mut legacy = LEGACY.lock().unwrap_or_else(|e| e.into_inner());",
       "        legacy_entry(&mut legacy, &context.peer).uris.retain(|u| u != &request.uri);",
       "        Ok(())",
       "    }"]
    end

    # The notification a tool sends once it has succeeded, as the Rust that builds the list of uris.
    def notify_call(tool)
      uris = (tool["updates"] || []).map do |parts|
        if parts.all? { |kind, _| kind == "lit" }
          "#{RmcpDsl.rstr(parts.map(&:last).join)}.to_string()"
        else
          fmt = parts.map { |kind, text| kind == "lit" ? text.gsub("{", "{{").gsub("}", "}}") : "{}" }.join
          vars = parts.select { |kind, _| kind == "var" }.map { |_, name, plus| "uri_part(&#{name}, #{plus})" }
          "format!(#{RmcpDsl.rstr(fmt)}, #{vars.join(', ')})"
        end
      end
      "notify_resources(vec![#{uris.join(', ')}], #{tool['list_changed'] ? 'true' : 'false'});"
    end

    # A tool is successful when its result is not an error: the plain string always is, a CallToolResult unless it says
    # isError, and a structured result when it is the Ok side.
    def with_notification(tool, ret, lines)
      ["let __result = {", *lines.map { |l| "    #{l}" }, "};",
       *(case ret
         when "String" then [notify_call(tool)]
         when /\AResult<Json/ then ["if __result.is_ok() {", "    #{notify_call(tool)}", "}"]
         else ["if matches!(&__result, Ok(r) if r.is_error != Some(true)) {", "    #{notify_call(tool)}", "}"]
         end),
       "__result"]
    end

    # The tasks extension (io.modelcontextprotocol/tasks, SEP-2663), as rmcp's own task test writes it. A tool
    # declared with `task: true` runs inside a task when the client declared the extension; the client gets a handle
    # (`resultType: "task"`) and polls tasks/get, and the body is the same one a plain call runs. Everything else goes
    # to the router as usual. The task is created before the response is sent (TaskManager::spawn), and errors in
    # the arguments surface as the task's own result, as they would from the router. A body cannot be interrupted:
    # cancelling is acknowledged, and a task whose body is already running still finishes (the extension allows it).
    def task_lines(ir)
      arms = ir["tools"].select { |t| t["task"] }.map do |t|
        opts = +"TaskOptions::new()"
        opts << ".with_ttl_ms(#{t['task']['ttl_ms']}u64)" if t["task"]["ttl_ms"]
        opts << ".with_poll_interval_ms(#{t['task']['poll_ms']}u64)" if t["task"]["poll_ms"]
        "            #{RmcpDsl.rstr(t['name'])} => Some(#{opts}),"
      end
      ["    async fn call_tool(&self, request: rmcp::model::CallToolRequestParams, context: RequestContext<RoleServer>) -> Result<rmcp::model::CallToolResponse, rmcp::ErrorData> {",
       *hidden_guard(ir),
       "        let options = match request.name.as_ref() {",
       *arms,
       "            _ => None,",
       "        };",
       "        if let Some(options) = options {",
       "            if context.client_capabilities().is_some_and(|caps| caps.supports_tasks()) {",
       "                let this = self.clone();",
       "                let task = TASKS.spawn(options, move |_task| {",
       "                    Box::pin(async move {",
       "                        let call = rmcp::handler::server::tool::ToolCallContext::new(&this, request, context);",
       "                        match Self::tool_router().call(call).await {",
       "                            Ok(rmcp::model::CallToolResponse::Complete(result)) => Ok(result),",
       "                            Ok(_) => Err(TaskExit::Error(rmcp::ErrorData::internal_error(\"a task body cannot ask for more input\", None))),",
       "                            Err(e) => Err(TaskExit::Error(e)),",
       "                        }",
       "                    })",
       "                });",
       "                return Ok(rmcp::model::CallToolResponse::Task(rmcp::model::CreateTaskResult::new(task)));",
       "            }",
       "        }",
       "        let call = rmcp::handler::server::tool::ToolCallContext::new(self, request, context);",
       "        Self::tool_router().call(call).await",
       "    }",
       "",
       "    async fn get_task(&self, request: rmcp::model::GetTaskParams, _context: RequestContext<RoleServer>) -> Result<rmcp::model::GetTaskResult, rmcp::ErrorData> {",
       "        Ok(rmcp::model::GetTaskResult::new(TASKS.get_task(&request.task_id)?))",
       "    }",
       "",
       "    async fn update_task(&self, request: rmcp::model::UpdateTaskParams, _context: RequestContext<RoleServer>) -> Result<(), rmcp::ErrorData> {",
       "        TASKS.update_task(&request.task_id, request.input_responses)",
       "    }",
       "",
       "    async fn cancel_task(&self, request: rmcp::model::CancelTaskParams, _context: RequestContext<RoleServer>) -> Result<(), rmcp::ErrorData> {",
       "        TASKS.cancel_task(&request.task_id)",
       "    }"]
    end

    # get_info written out: the macro cannot enable resources or set the title, description, website and icon.
    def get_info_lines(ir, prompts)
      resources = !ir["resources"].to_a.empty?
      caps = [".enable_tools()", (".enable_tool_list_changed()" if tool_visibility?(ir)), (".enable_prompts()" unless prompts.empty?), (".enable_resources()" if resources),
              (".enable_resources_subscribe()" if subscribes?(ir)), (".enable_resources_list_changed()" if list_changes?(ir)),
              (".enable_completions()" if completions?(ir)), (".enable_tasks()" if tasks?(ir)), (".enable_logging()" if logging?(ir))].compact.join
      instructions = ir["instructions"] ? ".with_instructions(#{RmcpDsl.rstr(ir['instructions'])}.to_string())" : ""
      impl = "rmcp::model::Implementation::new(#{RmcpDsl.rstr(ir['name'])}, #{RmcpDsl.rstr(ir['version'])})"
      impl += ".with_title(#{RmcpDsl.rstr(ir['title'])})" if ir["title"]
      impl += ".with_description(#{RmcpDsl.rstr(ir['description'])})" if ir["description"]
      impl += ".with_website_url(#{RmcpDsl.rstr(ir['website_url'])})" if ir["website_url"]
      impl += ".with_icons(#{icon_list(ir['icon'])})" if ir["icon"]
      head = logging?(ir) ? ["    #[allow(deprecated)]"] : []
      [*head, "    fn get_info(&self) -> rmcp::model::ServerConfig {",
       "        rmcp::model::ServerConfig::new(rmcp::model::ServerCapabilities::builder()#{caps}.build())",
       "            .with_server_info(#{impl})#{instructions}",
       "    }"]
    end

    # The logging handler method: rmcp's default set_level returns method_not_found, so a server that
    # declared `feature :logging` must accept logging/setLevel. Accepting the level (and doing nothing
    # with it) is enough; the request type and field are deprecated by SEP-2577, hence the scoped allow.
    def set_level_lines
      ["    #[allow(deprecated)]",
       "    async fn set_level(&self, request: rmcp::model::SetLevelRequestParams, _context: RequestContext<RoleServer>) -> Result<(), rmcp::ErrorData> {",
       "        let _ = request.level;",
       "        Ok(())",
       "    }"]
    end

    # get_info, list_resources and read_resource.
    # Title, description, MIME type, icon and annotations: the same chain on a Resource and a ResourceTemplate.
    def resource_attrs(res)
      value = +""
      value << ".with_title(#{RmcpDsl.rstr(res['title'])})" if res["title"]
      value << ".with_description(#{RmcpDsl.rstr(res['description'])})" if res["description"]
      value << ".with_mime_type(#{RmcpDsl.rstr(res['mime_type'])})" if res["mime_type"]
      value << ".with_icons(#{icon_list(res['icon'])})" if res["icon"]
      value << ".with_meta(#{meta_expr(res['meta'])})" if res["meta"]
      value << ".with_size(#{res['size']}u64)" if res["size"]
      if res["audience"] || res["priority"]
        ann = "rmcp::model::Annotations::default()"
        ann += ".with_audience(vec![#{res['audience'].map { |a| "rmcp::model::Role::#{a.capitalize}" }.join(', ')}])" if res["audience"]
        ann += ".with_priority(#{res['priority'].to_f})" if res["priority"]
        value << ".with_annotations(#{ann})"
      end
      value
    end

    # A uri matching a template: the placeholder values are percent-decoded, checked against the params'
    # constraints (a violation is invalid params), and handed to the body. A body that raises means the resource
    # does not exist, which rmcp reports as not found (-32002, or -32602 for peers on protocol 2026-07-28).
    def template_read(res, ir)
      prm = ir["params"].find { |x| x["name"] == res["params"] }
      fields = res["vars"].map do |v|
        name = v["name"]
        value =
          if v["op"] == "?" then "query_param(caps.get(#{v['group']}).map(|m| m.as_str()), #{RmcpDsl.rstr(name)})"
          elsif v["explode"] then "percent_list(&caps[#{v['group']}])"
          else "percent_decode(&caps[#{v['group']}])"
          end
        what = v["op"] == "?" ? "invalid query parameter `#{name}`" : "invalid percent-encoding in `{{#{name}#{'*' if v['explode']}}}`"
        "                #{name}: #{value}.map_err(|e| rmcp::ErrorData::invalid_params(format!(\"#{what}: {}\", e), None))?,"
      end
      check = checked?(prm, ir) ? ["            if let Err(e) = params.check() {", "                return Err(rmcp::ErrorData::invalid_params(e, None));", "            }"] : []
      ["        if let Some(caps) = #{res['regex_id']}.captures(request.uri.as_str()) {",
       "            let params = #{prm['name']} {",
       *fields,
       "            };",
       *check,
       "            return match self.resource_#{res['name']}(params, &request.uri)#{res['body']['uses_async'] ? '.await' : ''} {",
       "                Ok(contents) => Ok(ReadResourceResult::new(contents).into()),",
       "                Err(e) => Err(rmcp::ErrorData::resource_not_found(e, Some(rmcp::serde_json::json!({ \"uri\": request.uri })))),",
       "            };",
       "        }"]
    end

    def resource_handler(ir, prompts)
      statics = ir["resources"].reject { |res| res["template"] }
      templates = ir["resources"].select { |res| res["template"] }
      listed = statics.map do |res|
        "            Resource::new(#{RmcpDsl.rstr(res['uri'])}, #{RmcpDsl.rstr(res['name'])})#{resource_attrs(res)},"
      end
      paged = paged?(ir)
      cursor = "request.and_then(|r| r.cursor).as_deref()"
      template_items = templates.map { |res| "                ResourceTemplate::new(#{RmcpDsl.rstr(res['uri'])}, #{RmcpDsl.rstr(res['name'])})#{resource_attrs(res)}," }
      template_list = templates.empty? ? [] : [
        "",
        "    async fn list_resource_templates(&self, #{paged ? '' : '_'}request: Option<PaginatedRequestParams>, _context: RequestContext<RoleServer>) -> Result<ListResourceTemplatesResult, rmcp::ErrorData> {",
        *(paged ? ["        let (resource_templates, next_cursor) = page(vec![", *template_items, "        ], #{cursor})?;",
                   "        Ok(ListResourceTemplatesResult { resource_templates, next_cursor, ..Default::default() })"] :
                  ["        Ok(ListResourceTemplatesResult {", "            resource_templates: vec![", *template_items, "            ],", "            ..Default::default()", "        })"]),
        "    }"
      ]
      list_resources = [
        "    async fn list_resources(&self, #{paged ? '' : '_'}request: Option<PaginatedRequestParams>, _context: RequestContext<RoleServer>) -> Result<ListResourcesResult, rmcp::ErrorData> {",
        *(paged ? ["        let (resources, next_cursor) = page(vec![", *listed.map { |l| "    #{l}" }, "        ], #{cursor})?;",
                   "        Ok(ListResourcesResult { resources, next_cursor, ..Default::default() })"] :
                  ["        Ok(ListResourcesResult {", "            resources: vec![", *listed.map { |l| "    #{l}" }, "            ],", "            ..Default::default()", "        })"]),
        "    }"
      ]
      arms = statics.flat_map do |res|
        ["            #{RmcpDsl.rstr(res['uri'])} => match self.resource_#{res['name']}(&request.uri)#{res['body']['uses_async'] ? '.await' : ''} {",
         "                Ok(contents) => Ok(ReadResourceResult::new(contents).into()),",
         "                Err(e) => Err(rmcp::ErrorData::internal_error(e, None)),",
         "            },"]
      end
      [*get_info_lines(ir, prompts),
       "",
       *list_resources,
       *template_list,
       "",
       "    async fn read_resource(&self, request: ReadResourceRequestParams, _context: RequestContext<RoleServer>) -> Result<ReadResourceResponse, rmcp::ErrorData> {",
       *templates.flat_map { |res| template_read(res, ir) },
       "        match request.uri.as_str() {",
       *arms,
       "            _ => Err(rmcp::ErrorData::resource_not_found(format!(\"unknown resource {}\", request.uri), Some(rmcp::serde_json::json!({ \"uri\": request.uri })))),",
       "        }",
       "    }"]
    end

    def tool_fn(tool, ir)
      b = tool["body"]
      prm = ir["params"].find { |x| x["name"] == tool["params"] }
      checked = checked?(prm, ir)
      out = tool["output"]
      blocks = b["type"] == "blocks"
      ret = if out then "Result<Json<#{out}>, CallToolResult>"
            elsif b["fallible"] || checked || blocks then "Result<CallToolResult, rmcp::ErrorData>"
            else "String"
            end
      # the fields the body reads, and those a uri in `updates:` is filled from
      args = (b["args"] + (tool["updates"] || []).flat_map { |parts| parts.select { |k, _| k == "var" }.map { |_, n, _| n } }).uniq
      pat =
        if args.empty? then "_"
        else "#{prm['name']} { #{args.join(', ')}#{args.size < prm['fields'].size ? ', ..' : ''} }"
        end
      # a body that read the request context makes the tool take one as its last extracted parameter; a body
      # that sends progress makes it async (the rmcp #[tool] macro boxes the future it returns).
      ctx = b["uses_context"] ? ", __ctx: RequestContext<RoleServer>" : ""
      verb = b["uses_async"] ? "async fn" : "fn"
      head =
        if checked
          ["    #{verb} #{tool['name']}(&self, Parameters(params): Parameters<#{prm['name']}>#{ctx}) -> #{ret} {",
           "        if let Err(e) = params.check() {",
           "            return #{out ? "Err" : "Ok"}(CallToolResult::error(vec![ContentBlock::text(e)]));",
           "        }",
           *(args.empty? ? [] : ["        let #{pat} = params;"])]
        else
          ["    #{verb} #{tool['name']}(&self, Parameters(#{pat}): Parameters<#{prm['name']}>#{ctx}) -> #{ret} {"]
        end
      lines = out ? output_lines(b, out) : body_lines(b, mcp: true, force: checked || blocks)
      lines = with_notification(tool, ret, lines) if tool["updates"] || tool["list_changed"]
      # A body that used a SEP-2577 feature (roots, sampling, logging) touches deprecated rmcp items; the
      # whole tool fn is scoped, because a field read of a deprecated value lives in the caller's block,
      # not in the scoped call. Keeps the generated crate warning-free under -D warnings.
      allow_deprecated = b["uses_deprecated"] ? ["    #[allow(deprecated)]"] : []
      [*allow_deprecated, tool_attr(tool), *head, *lines.map { |l| "        #{l}" }, "    }"]
    end

    # Compiles every regex under `cargo test`, so a pattern Rust rejects fails a test
    # instead of panicking the first time a tool runs.
    # One wrapper per cmd_fn/script_fn: fixed argv prefix, then the call arguments.
    def subproc_fn(sp)
      params = sp["args"].each_with_index.map { |t, i| "a#{i}: #{t == 'string' ? '&str' : TYPES.fetch(t.to_sym)}" }
      prefix = sp["argv"].map { |s| "#{RmcpDsl.rstr(s)}.to_string()" }
      stdin = sp["pass"] == "stdin"
      mut = !stdin && !sp["args"].empty? ? "mut " : ""
      lines = ["fn #{sp['name']}(#{params.join(', ')}) -> String {",
               "    let #{mut}argv: Vec<String> = vec![#{prefix.join(', ')}];"]
      if stdin
        lines << "    run_subprocess(#{RmcpDsl.rstr(sp['program'])}, &argv, Some(a0))"
      else
        sp["args"].each_index { |i| lines << "    argv.push(a#{i}.to_string());" }
        lines << "    run_subprocess(#{RmcpDsl.rstr(sp['program'])}, &argv, None)"
      end
      lines << "}"
    end

    def regex_test(regexes)
      return [] if regexes.empty?

      [
        "",
        "#[cfg(test)]",
        "mod tests {",
        "    use super::*;",
        "",
        "    #[test]",
        "    fn regexes_compile() {",
        *regexes.map { |r| "        LazyLock::force(&#{r['id']});" },
        "    }",
        "}"
      ]
    end

    # The function the kernel-written `main` calls (R2rCore::MainFn); registered with the kernel in r2r_dialect/rmcp.rb.
    ENTRY = R2rCore::Dialects::Entry.new(fn: "run", async: true, attribute: "#[tokio::main]", serves: true)

    # The streamable HTTP server is wired the way rmcp's own tests do it: a StreamableHttpService with the
    # default session manager and the default config, mounted at /mcp, served by axum on 127.0.0.1.
    def main_fn(ir, srv, main: true)
      # the settings are read before the first request can arrive; a server that cannot be configured does not start
      start = settings?(ir) ? ["    match load_settings() {",
                           "        Ok(loaded) => {",
                           "            let _ = SETTINGS.set(loaded);",
                           "        }",
                           "        Err(message) => {",
                           "            eprintln!(\"{message}\");",
                           "            return std::process::ExitCode::from(2);",
                           "        }",
                           "    }"] : []
      if ir["port_setting"]
        start += ["    let port = match http_port() {",
                  "        Ok(port) => port,",
                  "        Err(message) => {",
                  "            eprintln!(\"{message}\");",
                  "            return std::process::ExitCode::from(2);",
                  "        }",
                  "    };"]
      end
      # a `file` that is missing, or whose entries no longer match the build, stops the server before it serves
      unless ir["files"].to_a.empty?
        start += ["    if let Err(message) = check_files() {",
                  "        eprintln!(\"{message}\");",
                  "        return std::process::ExitCode::from(2);",
                  "    }"]
      end
      # a serving error prints what `main -> Result` would (`Error: {e:?}`) and exits 1
      finish = ["    match served {",
                "        Ok(()) => std::process::ExitCode::SUCCESS,",
                "        Err(e) => {",
                "            eprintln!(\"Error: {e:?}\");",
                "            std::process::ExitCode::FAILURE",
                "        }",
                "    }",
                "}"]
      head = ["pub async fn run() -> std::process::ExitCode {", *start, "    let served: anyhow::Result<()> = async {"]
      body =
        if http?(ir)
          [
          "    let service: rmcp::transport::streamable_http_server::StreamableHttpService<#{srv}, rmcp::transport::streamable_http_server::session::local::LocalSessionManager> =",
          "        rmcp::transport::streamable_http_server::StreamableHttpService::new(",
          "            || Ok(#{srv}),",
          "            Default::default(),",
          "            #{http_config(ir)},",
          "        );",
          "    let router = axum::Router::new().nest_service(\"/mcp\", service)#{router_auth(ir)};",
          (ir["port_setting"] ? "    let listener = tokio::net::TcpListener::bind(format!(\"#{http_bind(ir)}:{port}\")).await?;" : "    let listener = tokio::net::TcpListener::bind(\"#{http_bind(ir)}:#{ir['port']}\").await?;"),
          "    axum::serve(listener, router).await?;"
          ]
        else
          ["    let service = #{srv}.serve(rmcp::transport::stdio()).await?;",
           "    service.waiting().await?;"]
        end
      [*head, *body.map { |l| "    #{l}" }, "        Ok(())", "    }", "    .await;", *finish, *(main ? ["", *R2rCore::MainFn.lines([ENTRY])] : [])]
    end
  end
end
