# frozen_string_literal: true

# Shared vetted `jiff` binding (`use_bindings :jiff`) in rmcp_dsl: resolves from r2r-core with no
# local bindings/ folder, emits `jiff = "0.2"` plus `R2rJiffClock` support items and `jiff_*` wrappers
# in both `Emit.files` and `Emit.part`, generates Sorbet RBI declarations, and integrates with vetted
# pinning without breaking Wave J1a's existing lockfile tests.
#
#   ruby -Ilib test/test_jiff_binding.rb
require "minitest/autorun"
require "tmpdir"
require "rmcp_dsl"

class TestJiffBinding < Minitest::Test
  ALL_TYPES_DSL = <<~'RUBY'
    # typed: true
    mcp "jiff_mcp", version: "0.1.0" do
      use_bindings :jiff

      params :TimeQuery do
        field :tz, :string
      end

      helper :epoch_httpdate, args: [:i64], returns: :string do |secs|
        ts = Jiff.timestamp_from_second(secs) || raise("invalid epoch")
        Jiff.timestamp_httpdate(ts)
      end

      tool :inspect_time, params: :TimeQuery, description: "Exercise all 9 Jiff types" do
        body do |tz|
          sys = Jiff.clock_system
          now_ts = Jiff.clock_now(sys)
          fixed = Jiff.clock_fixed(now_ts)
          dur = Jiff.duration_from_secs(60)
          later_clk = Jiff.clock_advance(fixed, dur)
          later_ts = Jiff.clock_now(later_clk)

          zone = Jiff.tz_get(tz) || Jiff.tz_utc
          z = Jiff.timestamp_in_tz(later_ts, zone)

          d = Jiff.date(2024, 3, 10) || raise("bad date")
          t = Jiff.time(2, 30, 0, 0) || raise("bad time")
          dt = Jiff.date_at(d, t)
          sp = Jiff.span_days(1) || raise("bad span")
          dt2 = Jiff.datetime_add_span(dt, sp) || dt

          z_compat = Jiff.datetime_in_tz(dt, zone)
          z_strict = Jiff.datetime_in_tz_reject(dt, zone)
          strict_tag = z_strict.nil? ? "rejected" : "ok"
          compat_tag = z_compat.nil? ? "none" : Jiff.zoned_to_string(z)

          "#{epoch_httpdate(0)}|#{Jiff.datetime_to_string(dt2)}|#{strict_tag}|#{compat_tag}"
        end
      end

      transport :stdio
    end
  RUBY

  def with_dsl(src, filename: "server.rbst")
    Dir.mktmpdir("rmcp_jiff") do |dir|
      # Deliberately NO bindings/ folder in dir: must resolve via R2rCore.shared_binding_path(:jiff).
      path = File.join(dir, filename)
      File.write(path, src)
      yield path, dir
    end
  end

  def test_compiles_without_local_bindings_folder_and_emits_files_and_part
    with_dsl(ALL_TYPES_DSL) do |path, _dir|
      RmcpDsl::Notify.reset!
      ir = RmcpDsl.read(path)
      notes = RmcpDsl::Notify.notes.map(&:code)
      assert_includes notes, "N-BINDING"
      refute_includes notes, "N-RUST-INJECTED", "binding rust_item must not trigger N-RUST-INJECTED"

      files = RmcpDsl::Emit.files(ir, path)
      cargo = files["Cargo.toml"]
      main = files["src/main.rs"]

      assert_includes cargo, 'jiff = "0.2"'
      assert_jiff_rust(main)

      part = RmcpDsl::Emit.part(ir, path)
      assert_equal '"0.2"', part.deps["jiff"]
      assert_jiff_rust(part.source)
    end
  end

  def test_rbi_generate_succeeds_on_jiff_rbst
    with_dsl(ALL_TYPES_DSL) do |path, _dir|
      rbi = RmcpDsl::Rbi.generate([path])
      assert_match(/\A# typed: strict\n/, rbi)
      assert_includes rbi, "def epoch_httpdate(secs); end"
      %w[Timestamp Zoned Date Time DateTime Span SignedDuration TimeZone Clock].each do |t|
        assert_includes rbi, "class Jiff::#{t}; end"
      end
    end
  end

  def test_vetted_deps_and_vetted_predicate_for_jiff
    assert_includes RmcpDsl::Emit.vetted_deps, 'jiff = "0.2"'
    refute RmcpDsl::Emit.vetted?({ "name" => "jiff", "version" => "0.1" })
    refute RmcpDsl::Emit.vetted?({ "name" => "jiff", "path" => "/tmp/jiff" })

    has_jiff = RmcpDsl::Lockfile.parse(File.read(RmcpDsl::Emit::VETTED_LOCK)).any? { |p| p["name"] == "jiff" }
    assert_equal has_jiff, RmcpDsl::Emit.vetted?({ "name" => "jiff", "version" => "0.2" })
    assert_equal has_jiff, RmcpDsl::Emit.pinned?({ "crates" => [{ "name" => "jiff", "version" => "0.2" }] })
  end

  private

  def assert_jiff_rust(rust)
    assert_includes rust, "enum R2rJiffClock {"
    assert_includes rust, "impl R2rJiffClock {"
    assert_includes rust, "fn jiff_clock_system() -> R2rJiffClock {"
    assert_includes rust, "fn jiff_clock_fixed(ts: &jiff::Timestamp) -> R2rJiffClock {"
    assert_includes rust, "fn jiff_clock_advance(clock: &R2rJiffClock, dur: &jiff::SignedDuration) -> R2rJiffClock {"
    assert_includes rust, "fn jiff_tz_get(name: &str) -> Option<jiff::tz::TimeZone> {"
    assert_includes rust, "fn jiff_tz_utc() -> jiff::tz::TimeZone {"
    assert_includes rust, "fn jiff_timestamp_from_second(secs: i64) -> Option<jiff::Timestamp> {"
    assert_includes rust, "fn jiff_timestamp_httpdate(ts: &jiff::Timestamp) -> String {"
    assert_includes rust, "fn jiff_timestamp_in_tz(ts: &jiff::Timestamp, tz: &jiff::tz::TimeZone) -> jiff::Zoned {"
    assert_includes rust, "fn jiff_zoned_to_string(z: &jiff::Zoned) -> String {"
    assert_includes rust, "fn jiff_date(year: i32, month: i32, day: i32) -> Option<jiff::civil::Date> {"
    assert_includes rust, "fn jiff_time(hour: i32, minute: i32, second: i32, nanosecond: i32) -> Option<jiff::civil::Time> {"
    assert_includes rust, "fn jiff_date_at(d: &jiff::civil::Date, t: &jiff::civil::Time) -> jiff::civil::DateTime {"
    assert_includes rust, "fn jiff_span_days(n: i64) -> Option<jiff::Span> {"
    assert_includes rust, "fn jiff_datetime_add_span(dt: &jiff::civil::DateTime, span: &jiff::Span) -> Option<jiff::civil::DateTime> {"
    assert_includes rust, "fn jiff_datetime_in_tz(dt: &jiff::civil::DateTime, tz: &jiff::tz::TimeZone) -> Option<jiff::Zoned> {"
    assert_includes rust, "fn jiff_datetime_in_tz_reject(dt: &jiff::civil::DateTime, tz: &jiff::tz::TimeZone) -> Option<jiff::Zoned> {"
    assert_includes rust, "fn jiff_duration_from_secs(secs: i64) -> jiff::SignedDuration {"
  end
end
