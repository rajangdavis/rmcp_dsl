# frozen_string_literal: true

require "prism"
require "digest"
require_relative "rmcp_dsl/version"
require "json"
# The sibling r2r-core checkout (the Gemfile's path entry) wins over an installed gem, so a change to it is seen
# without a reinstall; an installed dialect gem has no sibling and loads the installed r2r-core.
r2r_core_sibling = File.expand_path("../../r2r-core/lib", __dir__)
$LOAD_PATH.unshift(r2r_core_sibling) if File.directory?(r2r_core_sibling)
require "r2r_core"

module RmcpDsl
  # The kernel's error (message, suggestions, diagnostics) and its Diag; only the path to show is ours.
  CompileError = R2rCore::CompileError

  module Diag
    include R2rCore::Diag

    def diag_file(node) = RmcpDsl.file_of(node) || @path
    def diag_code = "E-MCP"
  end

  # The file each parse came from, for the files `use_dsl` splices in. A Prism node knows its parse's Source
  # object but no path, so the reader registers each parse here ([shown path, absolute path]) and an error or a
  # notice on any node, however late it is raised, names that node's own file. Reset for each compile.
  SOURCE_FILES = {}.compare_by_identity

  def self.register_source(program, shown, real) = SOURCE_FILES[program.location.send(:source)] = [shown, real]
  def self.file_of(node) = SOURCE_FILES[node.location.send(:source)]&.first
  def self.real_file_of(node) = SOURCE_FILES[node.location.send(:source)]&.last

  # A path as the registry and the language server compare it: resolved when it exists, absolute when it does
  # not (an editor buffer not yet saved).
  def self.canon(path) = File.exist?(path) ? File.realpath(path) : File.expand_path(path)

  RUST_ESC = { "\\" => "\\\\", "\"" => "\\\"", "\n" => "\\n", "\r" => "\\r", "\t" => "\\t", "\x00" => "\\0" }.freeze

  # Escape order matters: callers double `{`/`}` AFTER esc, and esc never emits braces.
  def self.esc(str) = str.gsub(/[\\"\n\r\t\x00]/, RUST_ESC)
  def self.rstr(str) = "\"#{esc(str)}\""

  # A Rust char literal for one character (used by tr and delete).
  def self.rchar(chr)
    return "'\\''" if chr == "'"

    chr.ord.between?(0x20, 0x7e) ? "'#{chr}'" : format("'\\u{%x}'", chr.ord)
  end

  def self.read(path, types: nil) = Reader.new(path, types: types).read

  # A short content digest, for a notice that names which bytes of an input a build read: a driver can
  # compare it against a buffer to tell whether the build used stale disk text.
  def self.short_digest(text) = Digest::SHA256.hexdigest(text)[0, 12]
end

module RmcpDsl
  # The plain shared modules are aliased; the host-bound ones are installed below, where each is first needed.
  Suggest = R2rCore::Suggest
  RegexTranslate = R2rCore::RegexTranslate
  CompositeTypes = R2rCore::CompositeTypes
end
require_relative "rmcp_dsl/docs"
require_relative "rmcp_dsl/features"
require_relative "rmcp_dsl/schema"
R2rCore.install(RmcpDsl, :notify, prefix: "RMCP_DSL")
R2rCore.install(RmcpDsl, :bindings)
require_relative "rmcp_dsl/body_builtins" # its TYPE_NAMES are part of the type-name table installed next
R2rCore.install(RmcpDsl, :type_names, scalars: RmcpDsl::BodyBuiltins::TYPE_NAMES)
R2rCore.install(RmcpDsl, :json_literal)
require_relative "rmcp_dsl/python_sig"
require_relative "rmcp_dsl/body_surface"

require_relative "rmcp_dsl/openapi"
R2rCore.install(RmcpDsl, :reader_common)
require_relative "rmcp_dsl/reader"
require_relative "rmcp_dsl/emit"
R2rCore.install(RmcpDsl, :lockfile)
R2rCore.install(RmcpDsl, :cargo_build, name: "rmcp_dsl")
require_relative "rmcp_dsl/cargo_build"
require_relative "rmcp_dsl/build"
require_relative "rmcp_dsl/skill"
R2rCore.install(RmcpDsl, :rbi)
require_relative "rmcp_dsl/lsp"
