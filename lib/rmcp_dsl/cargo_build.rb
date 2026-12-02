# frozen_string_literal: true

# What rmcp_dsl adds to the shared CargoBuild (r2r-core host/cargo_build.rb, installed in rmcp_dsl.rb): the vetted
# lock pin and the auditable release build. The run, the map and the diagnostics are the shared ones.
module RmcpDsl
  module CargoBuild
    module_function

    # Pins the crate written to `dir` to the vetted lock and returns the flags every cargo call in it takes:
    # --locked, so a build uses exactly the versions this rmcp_dsl was tested and audited with. An app with
    # local path crates can point RMCP_DSL_LOCK at its own vetted/Cargo.lock (leaving rmcp_dsl's base lock
    # untouched); otherwise a server whose crates the vetted set lacks is not pinned and prints a warning.
    def pin(ir, dir, io: $stderr)
      custom = ENV["RMCP_DSL_LOCK"]
      if custom && !custom.empty?
        lock = File.expand_path(custom)
        unless File.exist?(lock)
          raise CompileError.new(m = "rmcp_dsl: RMCP_DSL_LOCK points at #{lock}, which does not exist; run make vet-lock first",
                                 diagnostics: [R2rCore::Diagnostic.new(message: m, code: "E-LOCK")])
        end
        Lockfile.pin(dir, lock)
        return ["--locked"]
      end
      if Emit.pinned?(ir)
        Lockfile.pin(dir, Emit::VETTED_LOCK)
        return ["--locked"]
      end

      names = ir["crates"].reject { |c| Emit.vetted?(c) }.map { |c| c["name"] }
      io.puts "rmcp_dsl: rust_crate #{names.join(', ')} is outside the vetted dependency set, " \
              "so dependencies are not pinned and cargo runs without --locked"
      []
    end

    # A release build is the one that gets deployed, so it goes through cargo auditable: the binary carries its
    # dependency list and `cargo audit bin` can check it later, away from this source.
    def subcommand(name, release)
      return [name] unless release && name == "build"
      unless IO.popen(%w[cargo --list], &:read).match?(/^\s+auditable\b/)
        raise CompileError, "rmcp_dsl: --release builds with cargo auditable; install it: cargo install cargo-auditable --locked"
      end

      %w[auditable build]
    end
  end
end
