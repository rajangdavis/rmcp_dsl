# frozen_string_literal: true

# What `transport :http` emits for each way of protecting /mcp: nothing, a bearer token, or OAuth (with and without a
# declared public URL). The end-to-end scripts (make e2e-httpauth, e2e-httpoauth) run the result; this pins the shapes
# they do not reach, such as the Host-header fallback, and that no parameter is left unused for rustc to warn about.
#
#   ruby -Ilib test/test_http_auth.rb
require "minitest/autorun"
require "rmcp_dsl"
require "tmpdir"

class TestHttpAuth < Minitest::Test
  def source(transport, settings)
    <<~RB
      mcp "authed", version: "0.1.0" do
      #{settings.map { |s| "  #{s}" }.join("\n")}
        params :P do
          field :t, :string
        end
        tool :t, params: :P, description: "x" do
          body do |t|
            t
          end
        end
        #{transport}
      end
    RB
  end

  def emit(transport, settings = [])
    Dir.mktmpdir("http-auth") do |dir|
      path = File.join(dir, "authed.rbst")
      File.write(path, source(transport, settings))
      RmcpDsl::Notify.reset!
      return RmcpDsl::Emit.files(RmcpDsl.read(path), path)["src/main.rs"]
    end
  end

  def client(part)
    Dir.mktmpdir("http-auth") do |dir|
      path = File.join(dir, "authed.rbst")
      File.write(path, source("transport :http, port: 8765", []))
      return RmcpDsl::Emit.client(RmcpDsl.read(path), [], bin: "duo", part: part)[:source]
    end
  end

  def test_the_client_reads_the_part_s_address_variable_and_keeps_the_port_as_default
    rs = client("indexer")
    assert_includes rs, %q(const ADDR_VAR: &str = "INDEXER_ADDR";)
    assert_includes rs, %q(const DEFAULT_ADDR: &str = "127.0.0.1:8765";)
    assert_includes rs, %q(crate::settings::resolve("indexer-addr", flag, ADDR_VAR, env.as_deref(), Some(DEFAULT_ADDR)))
    assert_includes rs, "pub fn set_addr(flag: Option<String>)"
    assert_includes rs, %q(Ok(value) if !value.is_empty() => Some(value))
    assert_includes rs, %q(eprintln!("{BIN}: {warning}");)
    refute_includes rs, "AUTH_VAR"
  end

  def test_the_client_carries_the_provider_s_bearer_setting_when_auth_setting_is_declared
    Dir.mktmpdir("http-auth") do |dir|
      path = File.join(dir, "authed.rbst")
      File.write(path, source("transport :http, port: 8765, auth_setting: :tok", ['setting :tok, env: "RAJ_MCP_TOKEN", secret: true']))
      rs = RmcpDsl::Emit.client(RmcpDsl.read(path), [], bin: "duo", part: "daemon")[:source]
      assert_includes rs, %q(const AUTH_VAR: &str = "RAJ_MCP_TOKEN";)
      assert_includes rs, "std::env::var(AUTH_VAR)"
      assert_includes rs, ".auth_header(token)"
    end
  end

  def test_the_client_of_a_contract_part_has_no_default_address_and_exits_with_one_line
    ops = [{ name: "add", about: "Add", input: [{ name: "a", type: "i32", optional: false }], source: "app.rb:5" }]
    client = RmcpDsl::Emit.client(nil, ops, bin: "multi", part: "calculator")
    assert_nil client[:default_addr]
    rs = client[:source]
    assert_includes rs, %q(const ADDR_VAR: &str = "CALCULATOR_ADDR";)
    assert_includes rs, %q(const SERVER: &str = "calculator";)
    refute_includes rs, "DEFAULT_ADDR"
    refute_includes rs, "127.0.0.1"
    assert_includes rs, %q(crate::settings::resolve("calculator-addr", flag, ADDR_VAR, env.as_deref(), None))
    assert_includes rs, %q(eprintln!("{BIN}: {message} to reach part calculator");)
    assert_includes rs, "std::process::exit(1)"
    assert_includes rs, "pub async fn add(a: i32)"
  end

  def test_the_client_takes_a_list_of_strings_or_of_integers
    ops = [{ name: "tag", about: "Tag", source: "app.rb:5",
             input: [{ name: "names", type: "string_list", optional: false }, { name: "counts", type: "i64_list", optional: true }] }]
    rs = RmcpDsl::Emit.client(nil, ops, bin: "multi", part: "notes")[:source]
    assert_includes rs, "pub async fn tag(names: Vec<String>, counts: Option<Vec<i64>>)"
    assert_includes rs, %q(args.insert("names".to_string(), serde_json::json!(names));)
    bad = [{ name: "tag", about: "Tag", source: "app.rb:5", input: [{ name: "at", type: "map(i64)", optional: false }] }]
    e = assert_raises(R2rCore::Dialects::Error) { RmcpDsl::Emit.client(nil, bad, bin: "multi", part: "notes") }
    assert_includes e.message, "the client cannot take field `at` of type `map(i64)`"
  end

  OAUTH = ['setting :iss, env: "ISS"', 'setting :aud, env: "AUD"'].freeze

  def test_plain_http_has_no_layer
    rs = emit("transport :http, port: 8765")
    refute_includes rs, "from_fn"
    refute_includes rs, "require_bearer"
  end

  def test_bearer_wraps_the_mcp_service_in_a_layer
    rs = emit("transport :http, port: 8765, auth_setting: :tok", ['setting :tok, env: "TOK", secret: true'])
    assert_includes rs, ".layer(axum::middleware::from_fn(require_bearer))"
    assert_includes rs, "constant_time_eq"
    refute_includes rs, "require_oauth"
  end

  def test_oauth_serves_the_metadata_outside_the_layer
    rs = emit("transport :http, port: 8765, oauth_issuer: :iss, oauth_audience: :aud", OAUTH)
    layer = rs.index(".layer(axum::middleware::from_fn(require_oauth))") or flunk "no OAuth layer"
    route = rs.index('.route("/.well-known/oauth-protected-resource"') or flunk "no metadata route"
    assert_operator layer, :<, route, "the metadata route must come after the layer so the layer does not wrap it"
    assert_includes rs, "jsonwebtoken::Algorithm::RS256 | jsonwebtoken::Algorithm::ES256"
  end

  def test_oauth_without_a_public_url_uses_loopback_and_never_the_host_header
    rs = emit("transport :http, port: 8765, oauth_issuer: :iss, oauth_audience: :aud", OAUTH)
    assert_includes rs, "fn resource_base() -> String"
    assert_includes rs, %q(format!("http://127.0.0.1:8765"))
    refute_includes rs, "axum::http::header::HOST"
  end

  def test_oauth_with_a_public_url_reads_the_setting
    rs = emit("transport :http, port: 8765, oauth_issuer: :iss, oauth_audience: :aud, oauth_resource: :url",
              [*OAUTH, 'setting :url, env: "URL", default: "http://127.0.0.1:8765"'])
    assert_includes rs, "settings().url.trim_end_matches("
    refute_includes rs, "axum::http::header::HOST"
  end

  def test_oauth_finds_the_issuer_by_rfc_8414_before_openid_connect
    rs = emit("transport :http, port: 8765, oauth_issuer: :iss, oauth_audience: :aud", OAUTH)
    assert_operator rs.index("/.well-known/oauth-authorization-server"), :<, rs.index("/.well-known/openid-configuration")
    assert_includes rs, "/.well-known/jwks.json"
  end

  def test_a_failed_jwks_fetch_still_counts_as_an_attempt_and_keeps_the_held_key
    rs = emit("transport :http, port: 8765, oauth_issuer: :iss, oauth_audience: :aud", OAUTH)
    assert_includes rs, "JWKS_ATTEMPT"
    assert_includes rs, "Err(_) => hit"
  end

  def test_both_layers_match_the_bearer_scheme_without_regard_to_case
    bearer = emit("transport :http, port: 8765, auth_setting: :tok", ['setting :tok, env: "TOK", secret: true'])
    oauth = emit("transport :http, port: 8765, oauth_issuer: :iss, oauth_audience: :aud", OAUTH)
    [bearer, oauth].each do |rs|
      assert_includes rs, "scheme.eq_ignore_ascii_case(\"bearer\")"
      assert_includes rs, ".and_then(bearer_token)"
      refute_includes rs, %q(strip_prefix("Bearer "))
    end
  end

  PORT_SETTING = ['setting :port, env: "MCP_PORT", default: 8765, type: :i64'].freeze

  def refused(transport, settings)
    Dir.mktmpdir("http-auth") do |dir|
      path = File.join(dir, "authed.rbst")
      File.write(path, source(transport, settings))
      RmcpDsl::Notify.reset!
      return assert_raises(RmcpDsl::CompileError) { RmcpDsl.read(path) }.message
    end
  end

  def test_a_literal_port_binds_as_before_and_emits_no_port_reader
    rs = emit("transport :http, port: 8765")
    assert_includes rs, "8765"
    refute_includes rs, "http_port"
  end

  def test_a_setting_port_is_read_from_its_variable_with_the_default_and_a_friendly_error
    rs = emit("transport :http, port: setting(:port)", PORT_SETTING)
    assert_includes rs, 'std::env::var("MCP_PORT")'
    assert_includes rs, "8765"
    assert_includes rs, "not a port number"
    assert_includes rs, "{port}"
    refute_includes rs, "struct Settings"
    refute_includes rs, "crate::settings"
  end

  def test_a_setting_port_error_prints_the_declaration_line_and_a_fix_after_the_first_line
    rs = emit("transport :http, port: setting(:port)", PORT_SETTING)
    assert_includes rs, 'not a port number (0 to 65535): {value}{}", "MCP_PORT", "\n  --> authed.rbst:'
    assert_includes rs, '| setting :port, env: \"MCP_PORT\", default: 8765, type: :i64'
    assert_includes rs, "= fix: MCP_PORT=8765"
  end

  def test_a_setting_port_records_the_default_and_the_setting_in_the_ir
    ir = Dir.mktmpdir("http-auth") do |dir|
      path = File.join(dir, "authed.rbst")
      File.write(path, source("transport :http, port: setting(:port)", PORT_SETTING))
      RmcpDsl::Notify.reset!
      RmcpDsl.read(path)
    end
    srv = ir["server"] || ir
    assert_equal 8765, srv["port"]
    assert_equal "port", srv["port_setting"]
    assert(ir["settings"].any? { |s| s["name"] == "port" })
  end

  def test_a_setting_port_that_cannot_be_a_port_is_refused
    t = "transport :http, port: setting(:port)"
    refused(t, [])
    refused(t, ['setting :port, env: "MCP_PORT", default: 8765'])
    refused(t, ['setting :port, env: "MCP_PORT", type: :i64'])
    refused(t, ['setting :port, env: "MCP_PORT", default: 70_000, type: :i64'])
    refused("transport :http, port: setting(:port, :other)", PORT_SETTING)
    refused('transport :http, port: "8765"', [])
  end

  def test_oauth_adds_the_crates_it_uses

    ir = Dir.mktmpdir("http-auth") do |dir|
      path = File.join(dir, "authed.rbst")
      File.write(path, source("transport :http, port: 8765, oauth_issuer: :iss, oauth_audience: :aud", OAUTH))
      RmcpDsl::Notify.reset!
      RmcpDsl.read(path)
    end
    assert_equal %w[jsonwebtoken serde_json ureq], ir["crates"].map { |c| c["name"] }.sort
  end
end
