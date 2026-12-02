# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "open3"
require "tmpdir"

# Runs the real commands: `r2r build FILE --emit-only` (the dialect found through the load path) and the
# dialect's own command for the same example write byte-identical crates. Run from the repository root.
class TestR2rBuildRmcp < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  R2R = File.expand_path("../../r2r-core/exe/r2r", __dir__)
  OWN = File.join(ROOT, "exe/rmcp_dsl")
  LIB = File.join(ROOT, "lib")
  FILE = "examples/add.rbst"

  def r2r(*args) = Open3.capture3("ruby", "-I", LIB, R2R, *args, chdir: ROOT)

  def tree(dir) = Dir.glob("**/*", base: dir).select { |f| File.file?(File.join(dir, f)) }.sort.to_h { |f| [f, File.binread(File.join(dir, f))] }

  def test_r2r_build_writes_what_the_dialects_own_command_writes
    Dir.mktmpdir do |dir|
      mine = File.join(dir, "r2r")
      own = File.join(dir, "own")
      _, err, st = r2r("build", FILE, "-o", mine, "--emit-only")
      assert st.success?, err
      _, err, st = Open3.capture3("ruby", OWN, "build", FILE, "-o", own, "--emit-only", chdir: ROOT)
      assert st.success?, err
      refute_empty tree(own)
      assert_equal tree(own), tree(mine)
    end
  end

  def test_unknown_root_keyword_fails_with_an_r2r_error
    Dir.mktmpdir do |dir|
      path = File.join(dir, "x.rb")
      File.write(path, "nonesuch \"a\"\n")
      _, err, st = r2r("build", path, "-o", File.join(dir, "out"), "--emit-only")
      assert_equal 1, st.exitstatus
      assert_match(/\Ar2r: /, err)
    end
  end

  def test_an_mcp_server_can_consume_another_mcp_server_in_a_composition
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "daemon.rbst"), <<~RB)
        mcp "daemon", version: "0.1.0" do
          params :NoParams do
          end
          tool :reload, params: :NoParams, description: "reload daemon" do
            body { "ok" }
          end
          transport :http, port: 18432
        end
      RB
      File.write(File.join(dir, "exec.rbst"), <<~RB)
        mcp "exec", version: "0.1.0" do
          params :NoParams do
          end
          tool :reload, params: :NoParams, description: "reload exec" do
            body { "ok" }
          end
          transport :http, port: 18433
        end
      RB
      comp = File.join(dir, "compose.rbst")
      File.write(comp, <<~RB)
        compose :exec do
          part :daemon, dsl: :mcp
          part :exec, dsl: :mcp
          output :binary do
            serve :exec
            connect :exec, to: :daemon, over: :mcp
          end
        end
      RB
      out = File.join(dir, "out")
      _, err, st = r2r("build", comp, "-o", out, "--emit-only")
      assert st.success?, err
      assert File.file?(File.join(out, "src/exec.rs"))
      assert File.file?(File.join(out, "src/daemon/client.rs"))
      refute File.exist?(File.join(out, "src/daemon.rs"))
      main = File.read(File.join(out, "src/main.rs"))
      assert_includes main, "mod exec;"
      assert_includes main, "mod daemon_client;"
      assert_includes main, "pub mod settings {"
      cargo = File.read(File.join(out, "Cargo.toml"))
      assert_includes cargo, '"transport-streamable-http-server"'
      assert_includes cargo, '"transport-streamable-http-client"'
    end
  end
end
