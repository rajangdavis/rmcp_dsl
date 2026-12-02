# frozen_string_literal: true

# Incremental lowering (R2rCore::Verbs.incr, R2rCore::Incr) in the rmcp reader and its language server.
# A cached read must give exactly the IR, notices and types an uncached one gives; an edit to one body must lower only
# that body again; and the numbers (read-all, one-line edit of the biggest example) are printed for the record.
#
#   ruby -Ilib -Itest test/test_two_pass.rb
require "minitest/autorun"
require "json"
require "tmpdir"
require "rmcp_dsl"

class TestTwoPass < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  EXAMPLES = Dir.chdir(ROOT) { Dir["examples/*.rbst"] }.sort.freeze

  def ms
    t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t) * 1000
  end

  # The IR as JSON and the notices, with the db (or none) lowering the bodies.
  def read(rel, db)
    Dir.chdir(ROOT) do
      RmcpDsl::Notify.reset!
      ir = R2rCore::Verbs.with_incr(db) { RmcpDsl.read(rel) }
      [JSON.pretty_generate(ir), RmcpDsl::Notify.notes.map(&:to_a)]
    end
  rescue RmcpDsl::CompileError => e
    [e.message, []]
  end

  def lowered(db) = db.stats[:lower][:computed]

  def test_cached_reads_equal_uncached_reads
    db = R2rCore::Incr::Db.new
    EXAMPLES.each do |rel|
      want = read(rel, nil)
      assert_equal want, read(rel, db), "#{rel}: a cold cached read differs"
      assert_equal want, read(rel, db), "#{rel}: a warm cached read differs"
    end
  end

  def test_an_edited_body_is_lowered_again_and_nothing_else
    src = File.read(File.join(ROOT, "examples/arith.rbst"))
    edited = src.sub("(a - b).to_s", "(a - b - 1).to_s")
    refute_equal src, edited
    Dir.mktmpdir("incr") do |dir|
      path = File.join(dir, "arith.rbst")
      go = lambda do |text, db|
        File.write(path, text)
        RmcpDsl::Notify.reset!
        R2rCore::Verbs.with_incr(db) { JSON.pretty_generate(RmcpDsl.read(path)).gsub(dir, "<dir>") }
      end
      db = R2rCore::Incr::Db.new
      cold = go.call(src, db)
      verbs = lowered(db)
      assert_equal cold, go.call(src, nil)
      assert_equal cold, go.call(src, db)
      assert_equal verbs, lowered(db), "an unchanged file lowers nothing again"
      assert_equal go.call(edited, nil), go.call(edited, db)
      assert_equal verbs + 1, lowered(db), "editing one body lowers exactly that body again"
    end
  end

  def test_timing_read_all_examples
    warm = R2rCore::Incr::Db.new
    EXAMPLES.each { |rel| read(rel, warm) }
    t = { "uncached" => nil, "cached, warm" => warm }.transform_values { |db| 3.times.map { ms { EXAMPLES.each { |rel| read(rel, db) } } }.min }
    warn format("incr: read+lower %d examples: uncached %.0f ms, cached with every body warm %.0f ms", EXAMPLES.size, t["uncached"], t["cached, warm"])
    pass
  end

  # The biggest example, through the language server's Analysis: open it, then edit one line inside a body.
  def test_language_server_edit_relowers_one_body
    rel = EXAMPLES.max_by { |r| File.size(File.join(ROOT, r)) }
    path = File.join(ROOT, rel)
    text = File.read(path)
    lines = text.lines
    in_body = false
    at = lines.index do |l|
      in_body = true if l.match?(/^\s*body do/)
      in_body && l.match?(/"[^"\n#\\]*"/)
    end
    refute_nil at, "#{rel} has no body with a plain string to edit"
    edited = lines.dup.tap { |ls| ls[at] = ls[at].sub(/"([^"\n#\\]*)"/, '"\1!"') }.join
    fresh = -> { RmcpDsl::Lsp::Analysis.instance_variable_set(:@lowerings, nil) }
    open_ = ->(body) { RmcpDsl::Lsp::Analysis.new(path, body) }
    shape = ->(a) { [a.ok?, a.diagnostics.map(&:to_h), a.types, a.all_types] }

    t_parse = ms { Prism.parse(text) }
    fresh.call
    a1 = nil
    t_open = ms { a1 = open_.call(text) }
    verbs = lowered(RmcpDsl::Lsp::Analysis.lowerings)
    a2 = nil
    t_again = ms { a2 = open_.call(text) }
    a3 = nil
    t_edit = ms { a3 = open_.call(edited) }
    relowered = lowered(RmcpDsl::Lsp::Analysis.lowerings) - verbs
    fresh.call
    a4 = nil
    t_edit_cold = ms { a4 = open_.call(edited) }

    assert_equal shape.call(a1), shape.call(a2), "types or diagnostics differ when every body is reused"
    assert_equal shape.call(a4), shape.call(a3), "types or diagnostics differ after a one-line edit"
    assert_equal 1, relowered, "a one-line edit inside one body lowers that body only"
    warn format("incr: lsp on %s (%d bodies, %d lines): open+compile %.0f ms (all lowered); same text again %.0f ms; one-line edit line %d %.0f ms " \
                "(%d body lowered) against %.0f ms with nothing cached; Prism.parse alone is %.1f ms", rel, verbs, lines.size, t_open, t_again, at + 1, t_edit, relowered, t_edit_cold, t_parse)
  end

  # Declaration headers (R2rCore::DeclHeader): pure values of one node, the cross-reference checks run after them.
  HEADER_SRC = <<~RB
    mcp "t", version: "0.1.0" do
      transport :stdio
      params :P do
        field :a, :i32
        field :b, :string, optional: true
      end
      output :O do
        field :n, :i32
      end
      tool :go, params: :P, output: :O, description: "d" do
        body do
          O.new(n: a)
        end
      end
      params :S do
        field :text, :string
      end
      helper :wrap, args: [:string], returns: :string do |s|
        "[\#{s}]"
      end
      prompt :ask, params: :S, description: "ask" do
        body do
          wrap(text)
        end
      end
      resource :doc, uri: "t://doc", description: "d" do
        body do
          "x"
        end
      end
    end
  RB

  # The headers of the declarations of a source, by [kind, name], each computed straight from its node.
  def headers_of(source)
    Dir.mktmpdir("hdr") do |dir|
      path = File.join(dir, "t.rbst")
      File.write(path, source)
      reader = RmcpDsl::Reader.new(path)
      top = reader.instance_variable_get(:@program).statements.body[0]
      _, _, blk = reader.call(top, :top)
      R2rCore::DeclHeader.children(reader, blk, :mcp).filter_map do |n, _p, _k, _b|
        h = reader.header_for(n)
        [[h.kind, h.name], h] if h
      end.to_h
    end
  end

  VERBS_SRC = <<~RB
    mcp "t", version: "0.1.0" do
      transport :stdio
      params :P do
        field :a, :i32
      end
      tool :go, params: :P, description: "d" do
        body do |a|
          a.to_s
        end
      end
      params :S do
        field :word, :string
      end
      helper :wrap, args: [:string], returns: :string do |s|
        "[\#{s}]"
      end
      prompt :ask, params: :S, description: "ask" do
        body do |word|
          wrap(word)
        end
        complete do |arg, typed|
          ["a", "b"].select { |n| n.start_with?(typed) && arg == "word" }
        end
      end
      resource :doc, uri: "t://doc", description: "d" do
        body do
          "x"
        end
      end
    end
  RB

  # The reader records one R2rCore::Verb per declared body, helpers first (they are read before any body that calls
  # them), then in declaration order. Its header is the pure header of the node, and nil for a `complete` block, which
  # has no declaration of its own.
  def test_the_reader_records_its_verbs_in_order
    Dir.mktmpdir("verbs") do |dir|
      path = File.join(dir, "t.rbst")
      File.write(path, VERBS_SRC)
      reader = RmcpDsl::Reader.new(path)
      reader.read
      assert_equal %i[helper tool prompt complete resource], reader.verbs.map(&:slot)
      want = headers_of(VERBS_SRC)
      assert_equal [want[[:helper, "wrap"]], want[[:tool, "go"]], want[[:prompt, "ask"]], nil, want[[:resource, "doc"]]],
                   reader.verbs.map(&:header)
      assert(reader.verbs.all? { |v| v.frame[:slot] == v.slot })
    end
  end

  def test_the_same_node_always_gives_an_equal_header
    h = headers_of(HEADER_SRC)
    assert_equal h, headers_of(HEADER_SRC)
    assert_equal %i[params output tool params helper prompt resource], h.keys.map(&:first)
    assert_equal [%w[a i32], %w[b string]], h[[:params, "P"]].fields.map { |f| [f.name, f.type] }
    assert_equal({ params: "P", output: "O" }, h[[:tool, "go"]].refs)
    assert_predicate h[[:tool, "go"]], :frozen?
    assert_equal({ params: "S" }, h[[:prompt, "ask"]].refs)
    assert_equal({ params: "S" }, headers_of(HEADER_SRC.sub(%(uri: "t://doc", ), %(uri: "t://doc/{text}", params: :S, )))[[:resource, "doc"]].refs)
    assert_empty h[[:resource, "doc"]].refs
    assert_empty h[[:helper, "wrap"]].refs
    assert_predicate h[[:helper, "wrap"]], :frozen?
  end

  def test_a_header_needs_no_other_declaration
    full = headers_of(HEADER_SRC)
    alone = headers_of(<<~RB)
      mcp "t", version: "0.1.0" do
        transport :stdio
        tool :go, params: :P, output: :O, description: "d" do
          body do
            "x"
          end
        end
      end
    RB
    # params P and output O are not declared here; the header still reads, and says what it points at
    assert_equal full[[:tool, "go"]].to_h.except(:span), alone[[:tool, "go"]].to_h.except(:span)
  end

  def test_the_cross_reference_refusals_keep_their_text
    refuse = lambda do |src|
      Dir.mktmpdir("hdr") do |dir|
        path = File.join(dir, "t.rbst")
        File.write(path, src)
        assert_raises(RmcpDsl::CompileError) { RmcpDsl.read(path) }.message.gsub(path, "FILE")
      end
    end
    assert_includes refuse.call(HEADER_SRC.sub("params: :P", "params: :Q")), "tool `go` refers to undeclared params `Q` (declared above: P, S)"
    assert_includes refuse.call(HEADER_SRC.sub("output: :O, ", "output: :Z, ")), "tool `go` refers to undeclared output `Z` (declared above: O)"
    assert_includes refuse.call(HEADER_SRC.sub("output :O do", "output :P do")), "`P` is already the name of a params struct"
    assert_includes refuse.call(HEADER_SRC.sub("  params :P do", "  output :Q do\n    field :n, :i32\n  end\n  params :Q do").sub("params: :P", "params: :Q")), "`Q` is already the name of an output"
    assert_includes refuse.call(HEADER_SRC.sub("  output :O do", "  params :P do\n    field :a, :i32\n  end\n  output :O do")), "duplicate params `P`"
    assert_includes refuse.call(HEADER_SRC.sub("prompt :ask, params: :S", "prompt :ask, params: :Q")), "prompt `ask` refers to undeclared params `Q` (declared above: P, S)"
    assert_includes refuse.call(HEADER_SRC.sub("  resource :doc", "  prompt :ask, params: :S, description: \"e\" do\n    body { \"y\" }\n  end\n  resource :doc")), "duplicate prompt `ask`"
    assert_includes refuse.call(HEADER_SRC.sub("  resource :doc, uri: \"t://doc\"", "  resource :doc, uri: \"t://other\", description: \"e\" do\n    body { \"y\" }\n  end\n  resource :doc, uri: \"t://doc\"")), "duplicate resource `doc`"
    assert_includes refuse.call(HEADER_SRC.sub("  prompt :ask", "  helper :wrap, args: [:string], returns: :string do |s|\n    s\n  end\n  prompt :ask")), "duplicate helper `wrap`"
  end
end
