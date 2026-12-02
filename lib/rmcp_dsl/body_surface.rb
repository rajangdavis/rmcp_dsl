# frozen_string_literal: true

module RmcpDsl
  # The body compiler is shared (r2r-core/lib/r2r_core/body.rb); what is rmcp's is this surface.
  Body = R2rCore::Body

  # The request-context values a tool body may read, as [Rust, type]. Using one makes the generated tool fn
  # take a `RequestContext` parameter (Emit#tool_fn); the nil-able ones follow the usual `|| default`,
  # `.nil?` and `.to_s` rules. `request_id` is a String and `cancelled?` a bool.
  CONTEXT_BUILTINS = {
    client_name: ["__ctx.client_info().map(|i| i.name.clone())", :ostr],
    client_version: ["__ctx.client_info().map(|i| i.version.clone())", :ostr],
    protocol_version: ["__ctx.protocol_version().map(|v| v.to_string())", :ostr],
    request_id: ["__ctx.id.to_string()", :string],
    progress_token: ["__ctx.meta.get_progress_token().map(|t| t.0.to_string())", :ostr],
    cancelled?: ["__ctx.ct.is_cancelled()", :bool]
  }.freeze

  # Every body rmcp compiles gets this surface: the context built-ins above, and the MCP calls, statements and
  # value methods of RmcpDsl::BodyBuiltins (body_builtins.rb, where each handler reports its own file:line);
  # nothing refused, no receiver calls. `BODY_SURFACE.allowed_methods` is the method list the refusal message and the
  # generated skill show.
  BODY_SURFACE = R2rCore::BodySurface.build(host: self, context: CONTEXT_BUILTINS, calls: BodyBuiltins::CALLS,
                                            statements: BodyBuiltins::STATEMENTS, values: BodyBuiltins::VALUES,
                                            lists: BodyBuiltins::LISTS, structs: BodyBuiltins::STRUCTS)
end
