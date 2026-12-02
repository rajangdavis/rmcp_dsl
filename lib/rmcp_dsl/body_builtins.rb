# frozen_string_literal: true

module RmcpDsl
  # The MCP built-ins of a body, as rmcp registers them on its BodySurface (body_surface.rb): the calls, the
  # statements and the methods of the values they return. The shared body (r2r-core/lib/r2r_core/body.rb) knows none
  # of them; each function lowers one node through the Body's public handler API (expr, coerce, flags, note_use,
  # mark_fallible!, ...). Every handler in CALLS, STATEMENTS and VALUES reports this file:line as its origin.
  module BodyBuiltins
    module_function

    # The surface of the `progress(value, total:, message:)` statement: one numeric value and the optional
    # keywords. It is a statement, not a value, so it is not a context built-in (BodySurface#context).
    PROGRESS_SHAPE = { pos: %i[number], kw: { total: :number, message: :string } }.freeze
    # The statement built-ins that change the advertised tool list: `hide_tool(:name)` hides one of the
    # server's tools and `show_tool(:name)` shows it again. A tool body only; each tells clients with
    # notifications/tools/list_changed.
    TOOL_VISIBILITY_BUILTINS = { hide_tool: true, show_tool: false }.freeze
    # The MCP logging levels accepted by the `log(level, message)` statement (gated by `feature :logging`),
    # mapped to the rmcp enum variant. SEP-2577 deprecates logging, so the emitted call is scoped with
    # #[allow(deprecated)] and the generated crate stays warning-free.
    LOG_LEVELS = { debug: "Debug", info: "Info", notice: "Notice", warning: "Warning",
                   error: "Error", critical: "Critical", alert: "Alert", emergency: "Emergency" }.freeze
    # The surface of the `elicit(message, schema: { ... })` call in a tool body: a string message and a
    # JSON object literal turned into an ElicitationSchema at run time. It is a value, not a statement.
    ELICIT_SHAPE = { pos: [:string], kw: { schema: :schema }, required: [:schema] }.freeze
    # `roots()` asks the client for its roots (a server-to-client `roots/list` request) and returns a list of
    # Root values, each with a `uri` and a nil-able `name`. SEP-2577 deprecates roots, so the emitted call is
    # scoped with #[allow(deprecated)]. The element type reuses the struct-field reader through this synthetic
    # struct (uri: String, name: String?).
    ROOT_TYPE = :"struct:Root"
    ROOT_STRUCT = { "name" => "Root",
                    "fields" => [{ "name" => "uri", "type" => "string" },
                                 { "name" => "name", "type" => "string", "optional" => true }] }.freeze
    # `sample(prompt, max_tokens:, ...)` in a tool body asks the client for an LLM completion (a
    # server-to-client `sampling/createMessage` request) and returns a Sample value: the assistant `text`
    # (nil-able, so non-text content is visible as none), the `model`, the nil-able `stop_reason` and the
    # `role`. SEP-2577 deprecates sampling, so the emitted call is scoped with #[allow(deprecated)]. The value
    # is a local Rust struct with these fields, so the ordinary struct-field reader reads them.
    SAMPLE_TYPE = :"struct:Sample"
    SAMPLE_SHAPE = { pos: [:string], kw: { max_tokens: :int, system: :string, temperature: :number, stop: :strs },
                     required: [:max_tokens] }.freeze
    SAMPLE_STRUCT = { "name" => "Sample",
                      "fields" => [{ "name" => "text", "type" => "string", "optional" => true },
                                   { "name" => "model", "type" => "string" },
                                   { "name" => "stop_reason", "type" => "string", "optional" => true },
                                   { "name" => "role", "type" => "string" }] }.freeze

    def core = R2rCore::Body
    def type_names = RmcpDsl::TypeNames

    # setting(:name): the value of a server setting, read from the environment when the server started. A required
    # setting is a string, an optional one a nil-able string, and a secret has the type :secret, which only a binding or
    # rust_fn function may take (see the checks where a string is expected). A `type: :i64`, `:f64` or `:bool` setting
    # has that type (nil-able when optional).
    def setting(body, node, args)
      body.bad(node, "setting(:name) takes the name of a setting declared with `setting :name, env: \"...\"`") unless args.size == 1 && args[0].is_a?(Prism::SymbolNode)
      unless body.tool.to_s.start_with?("tool ", "prompt ", "resource ")
        body.bad(node, "settings are read in a tool, prompt or resource body, not in a helper or a binding")
      end
      name = args[0].unescaped
      declared = body.flags["settings"] || {}
      entry = declared[name] or
        body.bad(args[0], "no setting `#{name}` is declared#{declared.empty? ? '' : " (declared: #{declared.keys.join(', ')})"}; add `setting :#{name}, env: \"...\"` to the server",
                 word: name, from: declared.keys)
      (body.flags["used_settings"] ||= {})[name] = true
      if (typed = entry["type"])
        # A typed setting was parsed at startup; its Rust value is Copy, so it is read without a clone.
        base = typed.to_sym
        return ["settings().#{name}", entry["optional"] ? core::OPT_OF.fetch(base) : base, true]
      end
      type = entry["secret"] ? :secret : (entry["optional"] ? :ostr : :string)
      ["settings().#{name}.clone()", type, true]
    end

    # file_text(:name): the text of a file declared with `file "path", as: :name`, read from disk on this call, so
    # an edit to the file needs no rebuild. The read can fail, so the call is fallible. A helper may use it.
    def file_text(body, node, args)
      unless args.size == 1 && args[0].is_a?(Prism::SymbolNode)
        body.bad(node, "file_text(:name) takes the `as:` name of a file declared with `file \"path\", as: :name`")
      end
      f = declared_file(body, args[0], "file_text")
      (body.flags["used_files"] ||= {})[f["name"]] = true
      (body.flags["file_texts"] ||= {})[f["name"]] = true # the emitter writes file_text_<name> only for these
      body.mark_fallible!
      ["file_text_#{f['name']}()?", :string, true]
    end

    # file_path(:name): the path the server reads a `file` from (the `env:` variable when it is set, else where the
    # compiler found it), for a message or a traceback that should name the file. It does not read the file.
    def file_path(body, node, args)
      unless args.size == 1 && args[0].is_a?(Prism::SymbolNode)
        body.bad(node, "file_path(:name) takes the `as:` name of a file declared with `file \"path\", as: :name`")
      end
      f = declared_file(body, args[0], "file_path")
      (body.flags["used_files"] ||= {})[f["name"]] = true
      ["file_path_#{f['name']}().display().to_string()", :string, true]
    end

    # entry(:file, :name): the string "name", refused unless :name is one of that file's `entries:`, so a
    # function the server names is one the compiler found in the file.
    def entry(body, node, args)
      unless args.size == 2 && args.all?(Prism::SymbolNode)
        body.bad(node, "entry(:file, :name) takes the file's `as:` name and one of its entries: names")
      end
      f = declared_file(body, args[0], "entry")
      e = declared_entry(body, f, args[1], "entry")
      mark_entry(body, f, e, node)
      [RmcpDsl.rstr(e), :str, true]
    end

    # entry_args(:file, :name, key: value, ...): the JSON text of a call's arguments, written by the compiler from
    # typed values (nil is null) and checked against what `def name` declares: the fields of its one TypedDict
    # parameter, or its plain parameters. With `unchecked: %i[args]` on the file the keys and types are not checked.
    def entry_args(body, node, args, env)
      kw = args.last.is_a?(Prism::KeywordHashNode) ? args.last : nil
      heads = kw ? args[0...-1] : args
      unless heads.size == 2 && heads.all?(Prism::SymbolNode)
        body.bad(node, "entry_args(:file, :name, key: value, ...) takes the file's `as:` name, one of its entries: names and the arguments as keywords")
      end
      f = declared_file(body, heads[0], "entry_args")
      e = declared_entry(body, f, heads[1], "entry_args")
      mark_entry(body, f, e, node)
      (body.flags["built_entries"] ||= {})["#{f['name']}.#{e}"] = true
      sig = f["sigs"].fetch(e)
      call = "entry_args(:#{f['name']}, :#{e})"
      fields = sig["checked"] ? sig["fields"] : nil
      given = {}
      pairs = (kw ? kw.elements : []).map do |el|
        unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode) && !el.value.is_a?(Prism::ImplicitNode)
          body.bad(el, "#{call} takes `key: value` arguments")
        end
        key = el.key.unescaped
        body.bad(el, "#{call}: duplicate `#{key}:`") if given.key?(key)
        given[key] = true
        field = fields&.find { |x| x["name"] == key }
        if fields && field.nil?
          names = fields.map { |x| x["name"] }
          body.bad(el.key, "#{call}: `#{key}` is not a field of #{sig['of']} (#{names.join(', ')})", word: key, from: names)
        end
        "#{RmcpDsl.rstr(key)}: #{entry_arg_value(body, el.value, field, call, sig['of'], env)}"
      end
      fields&.each do |x|
        next if !x["required"] || given.key?(x["name"])

        body.bad(node, "#{call}: #{sig['of']} requires `#{x['name']}` (#{f['path']}:#{x['line']})")
      end
      ["rmcp::serde_json::json!({#{pairs.join(', ')}}).to_string()", :string, true]
    end

    # One entry_args value, as an expression json! serialises by reference (so a local is not moved). With a
    # field, its type must match the field's annotation, and a nil-able value needs a field that allows None.
    def entry_arg_value(body, vnode, field, call, of, env)
      nil_ok = field.nil? || field["nilable"]
      return "rmcp::serde_json::Value::Null" if vnode.is_a?(Prism::NilNode) && nil_ok

      r = vnode.is_a?(Prism::NilNode) ? ["None", :nil, true] : body.expr(vnode, env)
      t = core::RINT.fetch(r[1], r[1])
      body.bad(vnode, "#{call}: a secret cannot be sent as an argument; pass it to a binding or rust_fn function") if t == :secret
      return "(#{body.wrap(r)})" unless field

      key = field["name"]
      if t == :nil || (core::OPT.key?(t) && !nil_ok)
        body.bad(vnode, "#{call}: `#{key}` may be nil here, but #{of} declares `#{key}: #{field['text']}`; use `|| default`")
      end
      inner = core::OPT.key?(t) ? core::OPT.fetch(t) : t
      want = field["base"].to_sym
      ok = case want
           when :string then %i[str string].include?(inner)
           when :int then %i[int i32 i64].include?(inner)
           when :f64 then %i[f64 int i32 i64].include?(inner)
           else inner == want
           end
      body.bad(vnode, "#{call}: `#{key}` is `#{key}: #{field['text']}` in #{of}, got #{type_names.display(r[1])}") unless ok
      entry_literal(body, vnode, field, call, of) if field["literals"]
      "(#{body.wrap(r)})"
    end

    # A `Literal["a", "b"]` field takes a string literal from its list, or a tool parameter whose `enum:` lists
    # only those values. Any other string could carry a value the callee does not accept, so it is refused.
    def entry_literal(body, vnode, field, call, of)
      allowed = field["literals"]
      key = field["name"]
      shown = allowed.map(&:inspect).join(", ")
      if vnode.is_a?(Prism::StringNode)
        return if allowed.include?(vnode.unescaped)

        body.bad(vnode, "#{call}: #{vnode.unescaped.inspect} is not one of `#{key}: #{field['text']}` in #{of}",
                 word: vnode.unescaped, from: allowed)
      end
      enum = vnode.is_a?(Prism::LocalVariableReadNode) ? body.enums[vnode.name.to_s] : nil
      body.bad(vnode, "#{call}: `#{key}` is `#{key}: #{field['text']}` in #{of}; pass one of #{shown}, or a parameter declared with enum:") unless enum
      extra = enum.compact - allowed
      return if extra.empty?

      body.bad(vnode, "#{call}: `#{vnode.name}` allows #{extra.map(&:inspect).join(', ')} (its enum:), which `#{key}: #{field['text']}` in #{of} does not")
    end

    # The `file` a call names, refused with the declared names when there is none.
    def declared_file(body, sym, call)
      name = sym.unescaped
      files = body.flags["files"] || {}
      files[name] or
        body.bad(sym, "#{call}(:#{name}): no file has as: :#{name}#{files.empty? ? "; declare it with `file \"path\", as: :#{name}`" : " (declared: #{files.keys.join(', ')})"}",
                 word: name, from: files.keys)
    end

    def declared_entry(body, f, sym, call)
      e = sym.unescaped
      return e if f["entries"].include?(e)

      listed = f["entries"].empty? ? "it lists none; add entries: %i[#{e}] to the file" : f["entries"].join(", ")
      body.bad(sym, "#{call}(:#{f['name']}, :#{e}): not in the entries of :#{f['name']} (#{listed})", word: e, from: f["entries"])
    end

    # Records that a body named an entry; the first call's node is kept for W-FILE-ARGS-UNCHECKED.
    def mark_entry(body, f, e, node)
      (body.flags["used_files"] ||= {})[f["name"]] = true
      (body.flags["used_entries"] ||= {})["#{f['name']}.#{e}"] ||= node
    end

    # `progress` as a statement in a tool body: report how far along the call is. Only a tool body may send
    # one, and only when the client supplied a progress token (per MCP). It makes the tool fn async and it
    # can fail, so the body is wrapped in a Result closure like `raise` does.
    def progress(body, node, env)
      body.require_tool_body(node, "`progress` sends a progress notification, which only a tool body can do")
      body.bad(node, "progress does not take a block") if node.block
      args = body.call_args(node)
      kw = args.last.is_a?(Prism::KeywordHashNode) ? args.pop : nil
      body.bad(node, "progress takes one value argument, such as progress(1, total: 10)") unless args.size == 1
      body.note_use(context: true, async: "sends a progress notification")
      body.mark_fallible!
      value = progress_number(body, args[0], env, "progress value")
      given = body.content_keywords(node, kw, PROGRESS_SHAPE)
      total = given[:total] && progress_number(body, given[:total], env, "progress total:")
      message = given[:message] && progress_message(body, given[:message], env)
      call = +"rmcp::model::ProgressNotificationParam::new(__token, #{value})"
      call << ".with_total(#{total})" if total
      call << ".with_message(#{message})" if message
      ["if let Some(__token) = __ctx.meta.get_progress_token() {",
       "    __ctx.peer.notify_progress(#{call}).await.map_err(|e| format!(\"progress notification failed: {e}\"))?;",
       "}"]
    end

    def progress_number(body, node, env, what)
      e = body.expr(node, env)
      body.bad(node, "#{what} must be a number, got #{type_names.display(e[1])}") unless core::NUM.include?(e[1])
      e[1] == :f64 ? e[0] : "#{body.wrap(e)} as f64"
    end

    def progress_message(body, node, env)
      e = body.expr(node, env)
      body.bad(node, "progress message must be a string, got #{type_names.display(e[1])}") unless %i[str string].include?(e[1])
      e[1] == :str ? "#{e[0]}.to_string()" : e[0]
    end

    # `hide_tool(:name)` / `show_tool(:name)` as a statement in a tool body: change which tools the server
    # advertises. Only a tool body may, the name must be one of the tools this server compiles (the reader
    # checks it once the whole file is read), and clients are told with notifications/tools/list_changed, so
    # the tool fn is async and can fail like `progress`.
    def tool_visibility(body, node)
      body.require_tool_body(node, "`#{node.name}` hides or shows a tool, which only a tool body can do")
      body.bad(node, "`#{node.name}` does not take a block") if node.block
      args = body.call_args(node)
      body.bad(node, "`#{node.name}` takes one tool name, such as #{node.name}(:my_tool)") unless args.size == 1
      name_node = args[0]
      name =
        case name_node
        when Prism::SymbolNode, Prism::StringNode then name_node.unescaped
        else body.bad(name_node, "`#{node.name}` takes a symbol or string literal tool name, got #{body.nodename(name_node)}")
        end
      (body.flags["tool_visibility_refs"] ||= []) << { "name" => name, "node" => name_node, "builtin" => node.name.to_s }
      body.note_use(context: true, async: "hides or shows a tool", tool_visibility: true)
      body.mark_fallible!
      ["set_tool_hidden(#{RmcpDsl.rstr(name)}, #{TOOL_VISIBILITY_BUILTINS.fetch(node.name) ? "true" : "false"});",
       "__ctx.peer.notify_tool_list_changed().await.map_err(|e| format!(\"tools/list_changed notification failed: {e}\"))?;"]
    end

    # `log(level, message)` as a statement in a tool body: emit one MCP logging notification
    # (`notifications/message`). It is gated by `feature :logging`, only a tool body may send one, and it
    # makes the tool fn async and fallible like `progress`. SEP-2577 deprecates logging, so the emitted
    # call carries its own `#[allow(deprecated)]` (the generated crate stays warning-free).
    def log(body, node, env)
      body.bad(node, "declare `feature :logging` to use `log`") unless body.flags.dig("features", "logging")
      body.require_tool_body(node, "`log` sends a logging notification, which only a tool body can do")
      body.bad(node, "log does not take a block") if node.block
      args = body.call_args(node)
      body.bad(node, "log takes a level and a message: log(:info, \"message\")") unless args.size == 2
      level = log_level(body, args[0])
      message = log_message(body, args[1], env)
      body.note_use(context: true, async: "sends a log message", deprecated: true)
      body.mark_fallible!
      ["#[allow(deprecated)]",
       "__ctx.peer.notify_logging_message(rmcp::model::LoggingMessageNotificationParam::new(rmcp::model::LoggingLevel::#{level}, rmcp::serde_json::Value::String(#{message}))).await.map_err(|e| format!(\"logging notification failed: {e}\"))?;"]
    end

    # The level argument: a symbol or string literal naming one of the MCP logging levels.
    def log_level(body, node)
      name = case node
             when Prism::SymbolNode, Prism::StringNode then node.unescaped
             else body.bad(node, "log's level must be a symbol or string literal such as :info, got #{body.nodename(node)}")
             end
      LOG_LEVELS.fetch(name.to_sym) do
        body.bad(node, "`#{name}` is not an MCP logging level (use one of #{LOG_LEVELS.keys.join(', ')})",
                 word: name, from: LOG_LEVELS.keys.map(&:to_s))
      end
    end

    def log_message(body, node, env)
      e = body.expr(node, env)
      body.bad(node, "log's message must be a string, got #{type_names.display(e[1])}") unless %i[str string].include?(e[1])
      e[1] == :str ? "#{e[0]}.to_string()" : "#{e[0]}.clone()"
    end

    # `elicit(message, schema: {...})` in a tool body: ask the client for input and read its answer. It is a
    # server-to-client request, so the tool fn becomes async and needs the request context; a failed call is an
    # error result (fallible). The value has `.action` ("accept", "decline" or "cancel") and `.content`
    # (the client's JSON value, nil when it sent none), read with the same field syntax as a struct.
    def elicit(body, node, args, env)
      body.require_tool_body(node, "`elicit` asks the client for input, which only a tool body can do")
      kw = args.last.is_a?(Prism::KeywordHashNode) ? args.pop : nil
      body.bad(node, "elicit takes one argument, the message: elicit(\"What is your name?\", schema: { ... })") unless args.size == 1
      given = body.content_keywords(node, kw, ELICIT_SHAPE)
      message = elicit_message(body, args[0], env)
      schema = RmcpDsl::JsonLiteral.rust(elicit_schema(body, given[:schema]))
      body.note_use(context: true, async: "elicits input from the client", elicit: true)
      body.mark_fallible!
      request = "rmcp::model::ElicitRequestParams::FormElicitationParams { meta: None, message: #{message}, " \
                "requested_schema: rmcp::serde_json::from_value::<rmcp::model::ElicitationSchema>(rmcp::serde_json::json!(#{schema}))" \
                ".map_err(|e| format!(\"elicitation schema is not valid: {e}\"))? }"
      rust = <<~RS
        {
            let __elicit = __ctx.peer.create_elicitation(#{request}).await.map_err(|e| format!("elicitation failed: {e}"))?;
            (
                match __elicit.action { rmcp::model::ElicitationAction::Accept => "accept", rmcp::model::ElicitationAction::Decline => "decline", rmcp::model::ElicitationAction::Cancel => "cancel", _ => "unknown" }.to_string(),
                __elicit.content,
            )
        }
      RS
      [rust.chomp, :elicit_result, false]
    end

    def elicit_message(body, node, env)
      e = body.expr(node, env)
      body.bad(node, "elicit's message must be a string, got #{type_names.display(e[1])}") unless %i[str string].include?(e[1])
      e[1] == :str ? "#{e[0]}.to_string()" : "#{e[0]}.clone()"
    end

    def elicit_schema(body, node)
      body.bad(node, "the elicitation `schema:` must be a JSON object literal, such as { \"type\" => \"object\", \"properties\" => { ... } }, got #{body.nodename(node)}") unless node.is_a?(Prism::HashNode)
      RmcpDsl::JsonLiteral.object(node, body, what: "the elicitation `schema:`")
    end

    # `answer.action` and `answer.content` on what elicit returned (a Rust tuple, not a named struct). Declines
    # (nil) a call with arguments, which then falls to the body's ordinary method errors.
    def elicit_field(body, node, recv)
      return nil unless body.call_args(node).empty?

      case node.name
      when :action then ["#{body.wrap(recv)}.0.clone()", :string, true]
      when :content then ["#{body.wrap(recv)}.1.clone()", :ojson, true]
      else
        body.bad(node, "an elicitation result has `action` and `content`, not `#{node.name}`", word: node.name, from: %w[action content])
      end
    end

    # `roots()` in a tool body: ask the client for its roots (`roots/list`) and read the result. A
    # server-to-client request, so the tool fn becomes async and needs the request context; a failed
    # request (a client that did not declare the roots capability, say) is a normal error result
    # (fallible). Gated by `feature :roots`; SEP-2577 deprecates `list_roots`, so the emitted call
    # carries its own `#[allow(deprecated)]` on the `let` statement (the crate stays warning-free).
    def roots(body, node, args, _env)
      body.bad(node, "declare `feature :roots` to use `roots`") unless body.flags.dig("features", "roots")
      body.require_tool_body(node, "`roots` asks the client for its roots, which only a tool body can do")
      body.bad(node, "roots takes no arguments; write `roots()`") unless args.empty?
      body.note_use(context: true, async: "asks the client for its roots", deprecated: true)
      body.mark_fallible!
      ["{ #[allow(deprecated)] let __roots = __ctx.peer.list_roots().await.map_err(|e| format!(\"roots/list failed: {e}\"))?; __roots.roots }",
       :roots_result, false]
    end

    # Methods on the value `roots()` returns (a Vec<Root>): `length`/`size` and `empty?` read the list;
    # `each` and `map` iterate it, and each block parameter is a Root whose `uri` and nil-able `name` are
    # read with the usual struct-field syntax.
    def roots_method(body, node, recv, env)
      name = node.name
      args = body.call_args(node)
      case name
      when :length, :size
        body.bad(node, "`#{name}` takes no arguments") unless args.empty?
        ["(#{body.wrap(recv)}.len() as i64)", :i64, true]
      when :empty?
        body.bad(node, "`empty?` takes no arguments") unless args.empty?
        ["#{body.wrap(recv)}.is_empty()", :bool, true]
      when :each
        body.each_expr(node, recv, env)
      when :map
        map_roots(body, node, recv, env)
      else
        body.bad(node, "`roots` is a list of roots; it supports length/size, empty?, each and map, not `#{name}`",
                 word: name.to_s, from: %w[length size empty? each map])
      end
    end

    # `roots().map { |root| ... }`: a list of strings or integers, exactly like a list map.
    def map_roots(body, node, recv, env)
      blk = node.block
      body.bad(node, "`map` needs a literal { |root| ... } block") unless blk.is_a?(Prism::BlockNode)
      param = body.block_param(blk, env, "`map`", ROOT_TYPE)
      st = blk.body
      body.bad(blk, "empty map block") unless st.is_a?(Prism::StatementsNode)
      lets, e, t, = body.stmts(st, env.merge(param => ROOT_TYPE))
      value = "{ let #{param} = (*__e).clone(); #{(lets + [body.unparen(e)]).join(' ')} }"
      body.list_map(blk, value, t, "for __e in #{body.wrap(recv)}.iter()")
    end

    # `sample(prompt, max_tokens:, system:, temperature:, stop:)` in a tool body: ask the client for an LLM
    # completion (`sampling/createMessage`) and read its reply. A server-to-client request, so the tool fn
    # becomes async and needs the request context; a failed request (a client that did not declare the
    # sampling capability, say) is a normal error result (fallible). Gated by `feature :sampling`; SEP-2577
    # deprecates sampling, so the emitted call carries its own scoped `#[allow(deprecated)]`.
    def sample(body, node, args, env)
      body.bad(node, "declare `feature :sampling` to use `sample`") unless body.flags.dig("features", "sampling")
      body.require_tool_body(node, "`sample` asks the client for an LLM completion, which only a tool body can do")
      kw = args.last.is_a?(Prism::KeywordHashNode) ? args.pop : nil
      body.bad(node, "sample takes one argument, the prompt: sample(\"hello\", max_tokens: 64)") unless args.size == 1
      given = body.content_keywords(node, kw, SAMPLE_SHAPE)
      prompt = sample_text(body, args[0], env, "sample's prompt")
      request = "rmcp::model::CreateMessageRequestParams::new(vec![rmcp::model::SamplingMessage::new(" \
                "rmcp::model::Role::User, rmcp::model::SamplingMessageContentBlock::text(#{prompt}))], " \
                "#{sample_int(body, given.fetch(:max_tokens), env)})"
      request += ".with_system_prompt(#{sample_text(body, given[:system], env, "sample system:")})" if given[:system]
      request += ".with_temperature(#{sample_temperature(body, given[:temperature], env)})" if given[:temperature]
      request += ".with_stop_sequences(#{sample_stop(body, given[:stop], env)})" if given[:stop]
      body.note_use(context: true, async: "asks the client's LLM for a completion", deprecated: true)
      body.mark_fallible!
      rust = <<~RS
        {
            #[allow(deprecated)]
            let (__sample_text, __sample_model, __sample_stop, __sample_role) = {
                let __sample = __ctx.peer.create_message(#{request}).await.map_err(|e| format!("sampling/createMessage failed: {e}"))?;
                // Bind the tuple first: the content iterator is a temporary that borrows __sample,
                // so as a tail expression it would outlive it (E0597).
                let __sampled = (
                    __sample.message.content.iter().find_map(|b| b.as_text().map(|t| t.text.clone())),
                    __sample.model.clone(),
                    __sample.stop_reason.clone(),
                    match __sample.message.role { rmcp::model::Role::User => "user", rmcp::model::Role::Assistant => "assistant" }.to_string(),
                );
                __sampled
            };
            #[allow(dead_code)]
            struct __SampleResult { text: Option<String>, model: String, stop_reason: Option<String>, role: String }
            __SampleResult { text: __sample_text, model: __sample_model, stop_reason: __sample_stop, role: __sample_role }
        }
      RS
      [rust.chomp, SAMPLE_TYPE, false]
    end

    # A string argument of `sample`: a literal is promoted to String; an expression is cloned.
    def sample_text(body, node, env, what)
      e = body.expr(node, env)
      body.bad(node, "#{what} must be a string, got #{type_names.display(e[1])}") unless %i[str string].include?(e[1])
      e[1] == :str ? "#{e[0]}.to_string()" : "#{e[0]}.clone()"
    end

    # max_tokens: is the required u32 token budget; an integer expression is cast.
    def sample_int(body, node, env)
      e = body.expr(node, env)
      body.bad(node, "sample's max_tokens: must be an integer, got #{type_names.display(e[1])}") unless %i[int i32 i64].include?(e[1])
      "#{body.wrap(e)} as u32"
    end

    # temperature: is the optional generation temperature; a number expression is cast to f32.
    def sample_temperature(body, node, env)
      e = body.expr(node, env)
      body.bad(node, "sample's temperature: must be a number, got #{type_names.display(e[1])}") unless core::NUM.include?(e[1])
      "#{body.wrap(e)} as f32"
    end

    # stop: is the optional list of stop sequences, an array literal of string expressions.
    def sample_stop(body, node, env)
      body.bad(node, "sample's stop: must be a list of strings, such as [\"STOP\"]") unless node.is_a?(Prism::ArrayNode)
      seqs = node.elements.map { |el| sample_text(body, el, env, "each stop sequence") }
      "vec![#{seqs.join(', ')}]"
    end

    # Content blocks a tool can return instead of one string (the MCP tool result's `content`): text, image, audio,
    # resource_link and the two embedded resources. The body ends in one block or an array of them. Positional
    # arguments come first (kinds: :string is any string expression, :uri a string that is a URI when written out,
    # :data base64 text, :mime a MIME type written out); then the keywords the block allows. Every block takes
    # `audience:` and `priority:`, the annotations of the spec (the same as on a resource).
    ANNOTATION_KW = { audience: :audience, priority: :priority }.freeze
    CONTENT_SHAPE = {
      text: { pos: %i[string], kw: ANNOTATION_KW },
      image: { pos: %i[data mime], kw: ANNOTATION_KW },
      audio: { pos: %i[data mime], kw: ANNOTATION_KW },
      resource_link: { pos: %i[uri], kw: { name: :string, title: :string, description: :string, mime_type: :mime, size: :size }.merge(ANNOTATION_KW), required: %i[name] },
      embedded_text: { pos: %i[uri string], kw: { mime_type: :mime }.merge(ANNOTATION_KW) },
      embedded_blob: { pos: %i[uri data], kw: { mime_type: :mime }.merge(ANNOTATION_KW) }
    }.freeze
    MIME = %r{\A[A-Za-z0-9][A-Za-z0-9!#$&^_.+-]*/[A-Za-z0-9][A-Za-z0-9!#$&^_.+-]*\z}
    BASE64 = %r{\A(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?\z}
    URI_SCHEME = /\A[A-Za-z][A-Za-z0-9+.-]*:/
    # `text` and `blob` build a resource content (not a tool/prompt content block): a resource body may end
    # in one or an array of them, and they become the contents of the ReadResourceResult.
    RESOURCE_CONTENT = {
      text: { pos: %i[string], kw: { uri: :uri, mime_type: :mime } },
      blob: { pos: %i[data], kw: { uri: :uri, mime_type: :mime } }
    }.freeze

    # The call names a helper of the same name may take over (see content_builder): everything else a surface
    # registers is reserved against helpers.
    OVERRIDABLE = (CONTENT_SHAPE.keys + RESOURCE_CONTENT.keys).uniq.freeze

    # How the value tags the calls above return read in `check --types` (installed into RmcpDsl::TypeNames).
    TYPE_NAMES = { elicit_result: "Elicitation result", roots_result: "T::Array[Root]" }.freeze

    def resource_body?(body) = body.tool.to_s.start_with?("resource ")

    # One of text, blob, image, audio, resource_link, embedded_text and embedded_blob. A helper of the same name wins
    # (nil: the body goes on to the helper); `text` and `blob` in a resource body build a resource content, `text` in a
    # tool or prompt is a content block, and only `blob` is resource-only.
    def content_builder(body, node, args, env)
      name = node.name
      return nil if body.helper?(name)

      if RESOURCE_CONTENT.key?(name)
        return resource_content(body, node, args, env) if resource_body?(body)

        body.bad(node, "`blob` builds a resource content, which only a resource body can return") if name == :blob
      end
      content_call(body, node, args, env)
    end

    # text(s, uri:, mime_type:) and blob(base64, uri:, mime_type:): one content of a resource read. A literal
    # uri, MIME type or base64 string is checked here; the uri defaults to the uri being read and the MIME type
    # to the resource's `mime_type:` (text keeps text/plain and blob stays none when the resource has none).
    def resource_content(body, node, args, env)
      name = node.name
      shape = RESOURCE_CONTENT.fetch(name)
      kw = args.last.is_a?(Prism::KeywordHashNode) ? args.pop : nil
      unless args.size == shape[:pos].size
        body.bad(node, "#{name} takes #{shape[:pos].size} positional argument(s) (#{shape[:pos].join(', ')}), got #{args.size}")
      end
      given = body.content_keywords(node, kw, shape)
      parts = args.zip(shape[:pos]).map { |arg, kind| content_arg(body, arg, kind, env, name) }
      opts = given.to_h { |key, value| [key, content_arg(body, value, shape[:kw].fetch(key), env, "#{name} #{key}:")] }
      body.note_use(read_uri: true) unless opts[:uri]
      uri = opts[:uri] || "uri"
      mime = if opts[:mime_type]
               ".with_mime_type(#{opts[:mime_type]})"
             elsif body.mime_type
               ".with_mime_type(#{RmcpDsl.rstr(body.mime_type)})"
             else
               ""
             end
      ["rmcp::model::ResourceContents::#{name}(#{parts[0]}, #{uri})#{mime}", :rcontent, true]
    end

    def content_call(body, node, args, env)
      name = node.name
      unless body.tool.to_s.start_with?("tool ", "prompt ")
        body.bad(node, "`#{name}` builds a content block, which only a tool body or a prompt message can return (a resource body returns a string, text(...) or blob(...))")
      end
      shape = CONTENT_SHAPE.fetch(name)
      kw = args.last.is_a?(Prism::KeywordHashNode) ? args.pop : nil
      unless args.size == shape[:pos].size
        body.bad(node, "#{name} takes #{shape[:pos].size} positional argument(s) (#{shape[:pos].join(', ')}), got #{args.size}")
      end
      given = body.content_keywords(node, kw, shape)
      parts = args.zip(shape[:pos]).map { |arg, kind| content_arg(body, arg, kind, env, name) }
      opts = given.to_h { |key, value| [key, content_arg(body, value, shape[:kw].fetch(key), env, "#{name} #{key}:")] }
      annotations = content_annotations(opts[:audience], opts[:priority])
      with = ->(chain) { chain + (annotations ? ".with_annotations(#{annotations})" : "") }
      rust =
        case name
        when :text then annotations ? "rmcp::model::ContentBlock::Text(#{with.call("rmcp::model::TextContent::new(#{parts[0]})")})" : "rmcp::model::ContentBlock::text(#{parts[0]})"
        when :image then "rmcp::model::ContentBlock::Image(#{with.call("rmcp::model::ImageContent::new(#{parts[0]}, #{parts[1]})")})"
        when :audio then "rmcp::model::ContentBlock::Audio(#{with.call("rmcp::model::AudioContent::new(#{parts[0]}, #{parts[1]})")})"
        when :resource_link
          link = "rmcp::model::Resource::new(#{parts[0]}, #{opts[:name]})"
          %i[title description mime_type].each { |k| link += ".with_#{k}(#{opts[k]})" if opts[k] }
          link += ".with_size(#{opts[:size]})" if opts[:size]
          "rmcp::model::ContentBlock::resource_link(#{annotations ? "#{link}.with_annotations(#{annotations})" : link})"
        else
          make = name == :embedded_text ? "text" : "blob"
          inner = "rmcp::model::ResourceContents::#{make}(#{parts[1]}, #{parts[0]})#{".with_mime_type(#{opts[:mime_type]})" if opts[:mime_type]}"
          "rmcp::model::ContentBlock::Resource(#{with.call("rmcp::model::EmbeddedResource::new(#{inner})")})"
        end
      [rust, :block, true]
    end

    # One argument of a content block, as Rust. A literal is checked here (MIME type, base64, URI scheme, annotation
    # values); an expression only has to be a string.
    def content_arg(body, node, kind, env, what)
      case kind
      when :mime
        body.bad(node, "#{what}: the MIME type is written out, such as \"image/png\"") unless node.is_a?(Prism::StringNode)
        body.bad(node, "#{what}: `#{node.unescaped}` is not a MIME type (type/subtype, such as image/png)") unless node.unescaped.match?(MIME)
        RmcpDsl.rstr(node.unescaped)
      when :size
        ok = node.is_a?(Prism::IntegerNode) && node.value >= 0
        body.bad(node, "#{what}: the size is a number of bytes written out, zero or more") unless ok
        "#{node.value}u64"
      when :audience
        ok = node.is_a?(Prism::ArrayNode) && !node.elements.empty? && node.elements.all? { |el| el.is_a?(Prism::SymbolNode) && %w[user assistant].include?(el.unescaped) }
        body.bad(node, "#{what}: a list of :user and/or :assistant, such as [:user]") unless ok
        node.elements.map(&:unescaped).uniq
      when :priority
        ok = (node.is_a?(Prism::IntegerNode) || node.is_a?(Prism::FloatNode)) && (0..1).cover?(node.value)
        body.bad(node, "#{what}: a number from 0 to 1 written out (1 is the most important)") unless ok
        node.value.to_f
      else
        text_arg(body, node, kind, env, what)
      end
    end

    def text_arg(body, node, kind, env, what)
      if node.is_a?(Prism::StringNode)
        literal = node.unescaped
        body.bad(node, "#{what}: `#{literal.length > 24 ? "#{literal[0, 24]}..." : literal}` is not base64 text (A-Z a-z 0-9 + /, padded with =)") if kind == :data && !literal.match?(BASE64)
        body.bad(node, "#{what}: `#{literal}` is not a URI (it needs a scheme, such as file:///a.txt or notekit://guide)") if kind == :uri && !literal.match?(URI_SCHEME)
        return "#{RmcpDsl.rstr(literal)}.to_string()"
      end
      e = body.expr(node, env)
      body.bad(node, "#{what}: needs a string, got #{type_names.display(e[1])}") unless %i[string str].include?(e[1])
      return "#{e[0]}.to_string()" if e[1] == :str

      # a local or parameter is read again later, so the block takes a copy
      node.is_a?(Prism::LocalVariableReadNode) ? "#{body.wrap(e)}.clone()" : e[0]
    end

    def content_annotations(audience, priority)
      return nil unless audience || priority

      ann = "rmcp::model::Annotations::default()"
      ann += ".with_audience(vec![#{audience.map { |a| "rmcp::model::Role::#{a.capitalize}" }.join(', ')}])" if audience
      ann += ".with_priority(#{priority})" if priority
      ann
    end

    # result(:Name, field: value, ...) builds a tool's structured result. Every field is given exactly once and
    # each value has to fit its field's type, so a result can never be missing or mistyped.
    def result(body, n, args, env)
      body.bad(n, "result(:Name, field: value, ...) starts with the output's name") unless args[0].is_a?(Prism::SymbolNode)
      sname = args[0].unescaped
      outputs = body.outputs
      st = outputs.find { |o| o["name"] == sname } or
        body.bad(args[0], "unknown output `#{sname}`; declare it with `output :#{sname} do ... end`" \
                          "#{outputs.empty? ? '' : " (declared outputs: #{outputs.map { |o| o['name'] }.join(', ')})"}", word: sname, from: outputs.map { |o| o["name"] })
      names = st["fields"].map { |f| f["name"] }
      kw = args.size == 2 && args[1].is_a?(Prism::KeywordHashNode) ? args[1].elements : nil
      body.bad(n, "result(:#{sname}, ...) takes one keyword argument for each field: #{names.join(', ')}") unless kw
      given = {}
      kw.each do |el|
        body.bad(el, "unsupported #{body.nodename(el)} in result(:#{sname}, ...) (use `field: value`)") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
        key = el.key.unescaped
        body.bad(el, "#{sname} has no field `#{key}` (it has: #{names.join(', ')})", word: key, from: names) unless names.include?(key)
        body.bad(el, "duplicate `#{key}:`") if given.key?(key)
        given[key] = el.value
      end
      missing = names - given.keys
      body.bad(n, "result(:#{sname}) is missing #{missing.map { |x| "`#{x}:`" }.join(', ')}") unless missing.empty?
      parts = st["fields"].map do |f|
        node = given.fetch(f["name"])
        code, type, = body.expr(node, env)
        want = body.field_type(f)
        fits = body.coerce(code, type, want) or
          body.bad(node, "`#{f['name']}:` of #{sname} needs #{want == :string ? 'a string' : want}, got #{type}")
        # a local or parameter is read again later, so the struct takes a copy
        fits = "#{fits}.clone()" if node.is_a?(Prism::LocalVariableReadNode) && (%i[string strs i64s].include?(want) || core::MAPS.key?(want))
        "#{f['name']}: #{fits}"
      end
      ["#{sname} { #{parts.join(', ')} }", :"struct:#{sname}", true]
    end

    # The registrations. A handler is called as handler.call(body, node, env) (a value handler also gets the
    # receiver's [rust, type, atomic]); each reports the line it is written on as its origin. A call handler may
    # decline with nil when a helper of that name was declared (body.helper?), so the body goes on to the helper, as it
    # did when these names were resolved after helpers.
    CALLS = {
      result: R2rCore::BodySurface.handler { |body, n, env| result(body, n, body.call_args(n), env) },
      setting: R2rCore::BodySurface.handler { |body, n, _env| setting(body, n, body.call_args(n)) },
      file_text: R2rCore::BodySurface.handler { |body, n, _env| file_text(body, n, body.call_args(n)) },
      file_path: R2rCore::BodySurface.handler { |body, n, _env| file_path(body, n, body.call_args(n)) },
      entry: R2rCore::BodySurface.handler { |body, n, _env| entry(body, n, body.call_args(n)) },
      entry_args: R2rCore::BodySurface.handler { |body, n, env| entry_args(body, n, body.call_args(n), env) },
      elicit: R2rCore::BodySurface.handler { |body, n, env| elicit(body, n, body.call_args(n), env) },
      roots: R2rCore::BodySurface.handler { |body, n, env| roots(body, n, body.call_args(n), env) },
      sample: R2rCore::BodySurface.handler { |body, n, env| sample(body, n, body.call_args(n), env) },
      text: R2rCore::BodySurface.handler { |body, n, env| content_builder(body, n, body.call_args(n), env) },
      blob: R2rCore::BodySurface.handler { |body, n, env| content_builder(body, n, body.call_args(n), env) },
      image: R2rCore::BodySurface.handler { |body, n, env| content_builder(body, n, body.call_args(n), env) },
      audio: R2rCore::BodySurface.handler { |body, n, env| content_builder(body, n, body.call_args(n), env) },
      resource_link: R2rCore::BodySurface.handler { |body, n, env| content_builder(body, n, body.call_args(n), env) },
      embedded_text: R2rCore::BodySurface.handler { |body, n, env| content_builder(body, n, body.call_args(n), env) },
      embedded_blob: R2rCore::BodySurface.handler { |body, n, env| content_builder(body, n, body.call_args(n), env) }
    }.freeze

    # A bare call on its own line before the body's last expression, lowered to emitted lines. The order here is
    # the order the "only ... may precede the last expression" message lists them in.
    STATEMENTS = {
      progress: R2rCore::BodySurface.handler { |body, n, env| progress(body, n, env) },
      log: R2rCore::BodySurface.handler { |body, n, env| log(body, n, env) },
      hide_tool: R2rCore::BodySurface.handler { |body, n, _env| tool_visibility(body, n) },
      show_tool: R2rCore::BodySurface.handler { |body, n, _env| tool_visibility(body, n) }
    }.freeze

    # Methods on a value the calls above return, by the type tag they return it under: called as
    # (body, call_node, env, [rust, type, atomic] of the receiver); nil means "not mine", and the body goes on.
    VALUES = {
      elicit_result: R2rCore::BodySurface.handler { |body, n, _env, recv| elicit_field(body, n, recv) },
      roots_result: R2rCore::BodySurface.handler { |body, n, env, recv| roots_method(body, n, recv, env) }
    }.freeze

    # A value tag that is a list the `each` statement may loop over, and the type of its elements.
    LISTS = { roots_result: ROOT_TYPE }.freeze

    # The structs the values above carry, so the body's field reader reads their fields.
    STRUCTS = [ROOT_STRUCT, SAMPLE_STRUCT].freeze
  end
end
