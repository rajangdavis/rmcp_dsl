# frozen_string_literal: true

# L5 for the dependency pin, run by `make test-ruby-rust`: an emitted crate's Cargo.lock is the vetted set trimmed by
# cargo (only what the crate uses, nothing the set lacks), and a release build carries its dependency list.
#   RMCP_CARGO=1 ruby -Ilib test/test_pinned_e2e.rb
require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require "rmcp_dsl"

class TestPinnedE2e < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  EXE = File.join(ROOT, "exe/rmcp_dsl")
  ADD = File.join(ROOT, "examples/add.rbst")

  def setup
    skip "set RMCP_CARGO=1 to pin and build an emitted crate (make test-ruby-rust)" unless ENV["RMCP_CARGO"]
  end

  def rmcp_dsl(*args) = Open3.capture3(RbConfig.ruby, EXE, *args)

  # A stdio server has no http stack, so the lock cargo trimmed from the vetted set has no axum or hyper in it.
  def test_pinned_lock_is_a_trimmed_subset
    Dir.mktmpdir do |dir|
      _, err, st = rmcp_dsl("build", ADD, "-o", dir, "--emit-only")
      assert st.success?, err
      lock = File.read(File.join(dir, "Cargo.lock"))
      vetted = File.read(RmcpDsl::Emit::VETTED_LOCK)
      assert_empty RmcpDsl::Lockfile.outside(lock, vetted)
      %w[axum hyper].each do |name|
        assert_includes vetted, %(name = "#{name}")
        refute_includes lock, %(name = "#{name}"), "add is a stdio server, so #{name} is trimmed"
      end
    end
  end

  # A release build embeds its dependency list (cargo auditable's .dep-v0 section), so the deployed binary can be
  # audited on its own; without it `cargo audit bin` would only guess from panic messages.
  def test_release_binary_is_auditable
    Dir.mktmpdir do |dir|
      _, err, st = rmcp_dsl("build", ADD, "-o", dir, "--release")
      assert st.success?, err
      bin = File.join(ENV["CARGO_TARGET_DIR"] || File.join(dir, "target"), "release", "calculator")
      assert_includes File.binread(bin), ".dep-v0", "no embedded dependency list in #{bin}"
      out, err, st = Open3.capture3("cargo", "audit", "bin", bin)
      assert st.success?, out + err
    end
  end
end
