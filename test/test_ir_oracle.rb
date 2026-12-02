# frozen_string_literal: true

# The oracle for the verb-IR refactor: for every example, the sha256 of the IR as `--dump-ir` prints it and of
# each emitted file, pinned in test/fixtures/ir_oracle.json. A refactor that claims to change nothing must leave
# every digest alone; the failure names the example and which digest moved. Absolute paths (the checkout's root)
# are replaced by <root> before hashing, so the pins hold on any machine.
#
#   ruby -Ilib -Itest test/test_ir_oracle.rb                  check
#   IR_ORACLE=update ruby -Ilib -Itest test/test_ir_oracle.rb  re-pin (deliberately, when output genuinely changes)
require "minitest/autorun"
require "json"
require "digest"
require "fileutils"
require "rmcp_dsl"

class TestIrOracle < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  FIXTURE = File.join(ROOT, "test/fixtures/ir_oracle.json")
  UPDATE = ENV["IR_ORACLE"] == "update"
  EXAMPLES = Dir.chdir(ROOT) { Dir["examples/*.rbst"] }.sort.freeze
  PINNED = (File.file?(FIXTURE) ? JSON.parse(File.read(FIXTURE)) : {}).freeze
  NEW = {}

  if UPDATE
    Minitest.after_run do
      FileUtils.mkdir_p(File.dirname(FIXTURE))
      File.write(FIXTURE, "#{JSON.pretty_generate(NEW.sort.to_h)}\n")
      warn "ir_oracle: pinned #{NEW.size} examples in #{FIXTURE}"
    end
  end

  def relative(text) = text.gsub(ROOT, "<root>")

  # The raw material: the IR as JSON text (keys in the order the reader produced them) and each emitted file.
  def snapshot(rel)
    Dir.chdir(ROOT) do
      RmcpDsl::Notify.reset!
      ir = RmcpDsl.read(rel)
      { "ir" => relative(JSON.pretty_generate(ir)),
        "files" => RmcpDsl::Emit.files(ir, rel).to_h { |name, text| [name, relative(text)] } }
    rescue RmcpDsl::CompileError => e
      { "error" => relative(e.message) }
    end
  end

  def sha(text) = Digest::SHA256.hexdigest(text)

  def digests(snap)
    return { "error" => sha(snap["error"]) } if snap.key?("error")

    { "ir" => sha(snap["ir"]), "files" => snap["files"].transform_values { |t| sha(t) }.sort.to_h }
  end

  EXAMPLES.each do |rel|
    define_method("test_oracle_#{File.basename(rel, '.rbst')}") do
      got = digests(snapshot(rel))
      if UPDATE
        NEW[rel] = got
        pass
        next
      end
      want = PINNED[rel]
      flunk "#{rel} is not pinned; run IR_ORACLE=update ruby -Ilib -Itest test/test_ir_oracle.rb" unless want
      moved = []
      %w[ir error].each { |k| moved << "#{k} digest moved: #{want[k]} -> #{got[k]}" if want[k] != got[k] }
      (want["files"] || {}).merge(got["files"] || {}) { |_, a, _| a }.each_key do |f|
        a = (want["files"] || {})[f]
        b = (got["files"] || {})[f]
        moved << "emitted #{f} #{a ? (b ? 'moved' : 'is gone') : 'is new'}: #{a} -> #{b}" if a != b
      end
      assert_empty moved, "#{rel} changed:\n#{moved.join("\n")}"
    end
  end

  # Computing twice in one process gives identical bytes: nothing in the IR or the output depends on hash
  # order, object ids or time. A difference is reported as the first differing line, not smoothed over.
  def test_deterministic
    EXAMPLES.each do |rel|
      a = snapshot(rel)
      b = snapshot(rel)
      next if a == b

      what = %w[ir error].find { |k| a[k] != b[k] }
      detail =
        if what
          x = a[what].lines
          y = b[what].lines
          i = x.zip(y).index { |l, m| l != m } || 0
          "#{what} line #{i + 1}: #{x[i].inspect} vs #{y[i].inspect}"
        else
          f = a["files"].keys.find { |k| a["files"][k] != b["files"][k] }
          "emitted #{f}"
        end
      flunk "#{rel} is not deterministic: #{detail}"
    end
  end

  # No pin outlives its example, and every example is pinned.
  def test_pins_cover_exactly_the_examples
    skip "re-pinning" if UPDATE
    assert_equal EXAMPLES, PINNED.keys.sort, "test/fixtures/ir_oracle.json and examples/*.rbst disagree"
  end
end
