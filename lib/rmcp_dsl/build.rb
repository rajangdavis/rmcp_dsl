# frozen_string_literal: true

require "fileutils"

module RmcpDsl
  # Write the files Emit makes for the crate under `out`.
  def self.write_crate(ir, file, out)
    Emit.files(ir, file).each do |rel, text|
      path = File.join(out, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, text)
    end
  end

  # write_crate, then the vetted Cargo.lock; returns the flags cargo takes (--locked or none). `workspace` appends an
  # empty [workspace] table: a build dir inside another cargo workspace would be claimed as a member, and this keeps
  # the crate standalone. Only build and run add it, so -o output stays exactly what the e2e scripts build.
  def self.emit_crate(ir, file, out, workspace:)
    write_crate(ir, file, out)
    File.open(File.join(out, "Cargo.toml"), "a") { |f| f.puts "", "[workspace]" } if workspace
    # Cargo.lock is the vetted set, trimmed to this crate; --locked makes cargo refuse to move off it.
    CargoBuild.pin(ir, out)
  end

  # `rmcp_dsl build FILE`: read, write the crate, pin it, report notices, then cargo build it unless emit_only.
  # Returns false when cargo fails; compile errors raise CompileError.
  def self.build(file, out: nil, emit_only: false, release: false)
    out ||= File.join("build", File.basename(file, ".rbst"))
    ir = read(file)
    locked = emit_crate(ir, file, out, workspace: true)
    Notify.report
    return true if emit_only

    # Errors in generated code are reported at the DSL line that produced them.
    CargoBuild.run(out, release: release, locked: locked)
  end
end
