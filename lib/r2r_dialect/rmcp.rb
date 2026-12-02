# frozen_string_literal: true

require "rmcp_dsl"
require "r2r_core"

R2rCore::Dialects.register(
  root: :mcp, domain: :mcp, name: "rmcp", entry: RmcpDsl::Emit::ENTRY, schema: RmcpDsl::SIG,
  read: lambda do |file|
    RmcpDsl.read(file)
  rescue RmcpDsl::CompileError => e
    raise R2rCore::Dialects::Error, e.message
  end,
  build: lambda do |file, out:, emit_only:, release:|
    RmcpDsl.build(file, out: out, emit_only: emit_only, release: release)
  rescue RmcpDsl::CompileError => e
    warn e.message
    false
  end,
  client: lambda do |file, over:, bin:, part:, ops: nil, only: nil|
    next RmcpDsl::Emit.client(nil, ops, bin: bin, part: part) unless file

    ir = RmcpDsl.read(file)
    # `only`: the operations the connection kept; one that a `resolve ..., hide: true` line hid has no function.
    ops = R2rCore::Exposed.derive(RmcpDsl::SIG, ir, file).select { |op| only.nil? || only.include?(op[:name]) }
    RmcpDsl::Emit.client(ir, ops, bin: bin, part: part)
  rescue RmcpDsl::CompileError => e
    raise R2rCore::Dialects::Error, e.message
  end,
  part: lambda do |file, connect: nil|
    RmcpDsl::Emit.part(RmcpDsl.read(file), file).tap { RmcpDsl::Notify.report }
  rescue RmcpDsl::CompileError => e
    raise R2rCore::Dialects::Error, e.message
  end
)

# The editor server `r2r lsp` forwards a file to: `mcp "name"` files, and the `fragment dsl: :mcp` files they splice in.
R2rCore::Dialects.register_lsp(roots: %i[mcp fragment],
                               command: [RbConfig.ruby, File.expand_path("../../exe/rmcp_dsl", __dir__), "lsp"])
