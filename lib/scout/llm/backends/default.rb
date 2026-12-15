require 'scout'
require 'securerandom'
require_relative '../chat'
require_relative 'serialization'

module LLM
  # Shared implementation for all LLM backends.
  #
  # This file used to expose its API by doing `extend Backend` in each backend
  # module. That worked for simple overrides, but other backends (notably
  # OpenWebUI) started *copying* singleton methods from another backend.
  # Copying/binding singleton methods breaks Ruby's internal dispatch because
  # internal calls stay bound to the original receiver.
  #
  # The supported/idiomatic way to share backend logic while allowing overrides
  # is to keep the shared implementation as a module, and compose backends by
  # building their singleton-method lookup chain:
  #
  #   class << self
  #     prepend BackendSpecificMethods   # overrides
  #     include Backend::ClassMethods    # shared implementation
  #   end
  #
  # With this arrangement, shared methods (like `ask`) can call overridable
  # methods (like `query` / `format_tool_call`) and Ruby will correctly dispatch
  # to the backend override.
  module Backend
    class BackendException
      attr_accessor :chat
    end

    module ClassMethods
      include Serialization

      #{{{ CLIENT

      def client(options)
        url, key, model, api_version, log_errors, request_timeout = IndiferentHash.process_options options,
          :url, :key, :model, :api_version, :log_errors, :request_timeout,
          log_errors: true, request_timeout: 12000, api_version: 'v1'

        Object::OpenAI::Client.new(api_version: api_version, access_token: key, log_errors: log_errors, uri_base: url, request_timeout: request_timeout.to_i)
      end

      def client_options(options)
        url, key, model, api_version, tag, default_model, log_errors, request_timeout = IndiferentHash.process_options options,
          :url, :key, :model, :api_version, :tag, :default_model, :log_errors, :request_timeout,
          tag: self::TAG, default_model: self::DEFAULT_MODEL, log_errors: true, request_timeout: 1200

        url ||= Scout::Config.get(:url, "#{tag}_ask", :ask, tag, env: "#{tag.upcase}_URL")
        key ||= LLM.get_url_config(:key, url, "#{tag}_ask", :ask, tag, env: "#{tag.upcase}_KEY")
        model ||= LLM.get_url_config(:model, url, :openai_ask, :ask, :openai, env: "#{tag.upcase}_MODEL,MODEL", default: default_model)

        { url: url, key: key, model: model, api_version: api_version, request_timeout: request_timeout }.reject { |_k, v| v.nil? }
      end

      def extra_options(options, messages = nil)
        format = IndiferentHash.process_options options, :format

        reasoning_options = IndiferentHash.pull_keys options, :reasoning
        reasoning_options = reasoning_options[:reasoning] if reasoning_options.include?(:reasoning)
        options[:reasoning] = reasoning_options if reasoning_options.any?

        text_options = IndiferentHash.pull_keys options, :text
        text_options = reasoning_options[:text] if reasoning_options.include?(:text)
        text_options = text_options[:text] if text_options && text_options.include?(:text)
        options[:text] = text_options if text_options.any?

        options[:text] = process_format format if format

        options
      end

      def prepare_client(options, messages = nil)
        client_options = client_options(options)

        client = IndiferentHash.process_options options, :client

        if client.nil?
          Log.debug "Client options: #{client_options.inspect}"

          client = self.client(options.merge(client_options))
        else
          Log.debug "Reusing client: #{Log.fingerprint client}"
        end

        options[:model] ||= client_options[:model]

        extra_options(options, messages)

        client
      end

      def query(client, messages, tools = [], parameters = {})
        formatted_tools = self.format_tool_definitions tools

        messages = extract_tools(messages, formatted_tools)

        parameters[:tools] = formatted_tools if formatted_tools.any?
        parameters[:input] = messages

        parameters = parameters.except(:previous_response_id) if FalseClass === parameters[:previous_response_id]
        parameters = parameters.except(:previous_response_id) if parameters[:previous_response].to_s == 'false'
        Misc.insist([0.5, 2, 10, 60]) do
          client.responses.create(parameters: parameters.except(:previous_response))
        end
      end

      #{{{ FORMAT

      def process_format(format)
        case format
        when :json, :json_object, 'json', 'json_object'
          { format: { type: 'json_object' } }
        when String, Symbol
          { format: { type: format } }
        when Hash
          IndiferentHash.setup format

          if format.include?('format')
            format
          elsif format['type'] == 'json_schema'
            { format: format }
          else

            if !format.include?('properties')
              format = IndiferentHash.setup({ properties: format })
            end

            properties = format['properties']
            new_properties = {}
            properties.each do |name, info|
              case info
              when Symbol, String
                new_properties[name] = { type: info }
              when Array
                new_properties[name] = { type: info[0], description: info[1], default: info[2] }
              else
                new_properties[name] = info
              end
            end
            format['properties'] = new_properties

            required = format['properties'].reject { |_p, i| i[:default] }.collect { |p, _i| p }

            name = format.include?('name') ? format.delete('name') : 'response'

            format['type'] ||= 'object'
            format[:additionalProperties] = required.empty? ? { type: :string } : false
            format[:required] = required
            { format: { name: name,
                        type: 'json_schema',
                        schema: format } }
          end
        end
      end

      #{{{ MEDIA

      def encode_image(path)
        path = path.find if Path === path
        file_content = File.binread(path)

        case extension = path.split('.').last.downcase
        when 'jpg', 'jpeg'
          mime = 'image/jpeg'
        when 'png'
          mime = 'image/png'
        else
          mime = 'image/extension'
        end

        base64_string = Base64.strict_encode64(file_content)

        "data:#{mime};base64,#{base64_string}"
      end

      def encode_pdf(path)
        file_content = File.binread(path)
        base64_string = Base64.strict_encode64(file_content)

        "data:application/pdf;base64,#{base64_string}"
      end

      def format_other(message)
        role = message[:role]

        case role.to_s
        when 'image'
          path = message[:content]
          path = Chat.find_file path
          if Open.remote?(path)
            { role: :user, content: { type: :input_image, image_url: path } }
          elsif Open.exists?(path)
            path = encode_image(path)
            { role: :user, content: [{ type: :input_image, image_url: path }] }
          else
            raise "Image does not exist in #{path}"
          end
        when 'pdf'
          path = original_path = message[:content]
          if Open.remote?(path)
            { role: :user, content: { type: :input_file, file_url: path } }
          elsif Open.exists?(path)
            data = encode_pdf(path)
            { role: :user, content: [{ type: :input_file, file_data: data, filename: File.basename(path) }] }
          else
            raise "PDF does not exist in #{path}"
          end
        when 'websearch'
          { role: :tool, content: { type: 'web_search_preview' } }
        when 'previous_response_id'
          nil
        else
          # ScoutCoder: format_messages output IS the provider request payload.
          # Parsed/produced non-tool messages carry only {role, content} today,
          # but strategy-injected bookkeeping flags (e.g. the compaction record's
          # `compacted: true`) must never reach the wire: forward a copy with
          # the two standard fields only, like format_tool_call/output rebuilds.
          IndiferentHash.setup({ role: message[:role], content: message[:content] })
        end
      end

      #{{{ TOOLS

      def format_tool_definitions(tools)
        return [] if tools.nil?

        tools.values.collect do |obj, definition|
          definition = obj if Hash === obj
          definition

          next definition if definition.keys.collect{|k| k.to_s } == ['type']

          definition = case definition[:function]
                       when Hash
                         definition.merge(definition.delete :function)
                       else
                         definition
                       end

          definition = IndiferentHash.add_defaults definition, type: :function

          definition[:parameters].delete :defaults if definition[:parameters]

          definition
        end
      end

      def format_tool_call(message)
        info = JSON.parse(message[:content])
        IndiferentHash.setup info
        name = info[:name] || IndiferentHash.dig(info, :function, :name)
        IndiferentHash.setup info
        id = last_id = info[:id] || "fc_#{rand(1000).to_s}"
        id = id.sub(/^fc_/, '')
        arguments_json = (info[:arguments] || {}.to_json)
        arguments_json = arguments_json.to_json unless String === arguments_json

        IndiferentHash.setup({
          'type' => 'function_call',
          'status' => 'completed',
          'name' => name,
          'arguments' => arguments_json,
          'call_id' => id
        })
      end

      def format_tool_output(message, last_id = nil)
        info = JSON.parse(message[:content])
        info = IndiferentHash.setup info
        id = info[:id] || last_id
        raise "No id #{Log.fingerprint message}" if id.nil?

        id = id.sub(/^fc_/, '')
        {
          'type' => 'function_call_output',
          'output' => info[:content],
          'call_id' => id
        }
      end

      def format_messages(messages)
        messages = IndiferentHash.setup(messages)

        last_id = nil
        messages = messages.collect do |message|
          if message[:role] == 'function_call'
            format_tool_call(message)
          elsif message[:role] == 'function_call_output'
            m = format_tool_output(message, last_id)
            last_id = m[:call_id]
            m
          else
            format_other(message)
          end
        end.flatten.compact
      end

      def extract_tools(messages, tools = [])
        messages.collect do |message|
          if message[:role].to_s == 'tool'
            tools << message[:content]
            nil
          else
            message
          end
        end.compact
      end

      def tools(messages, options)
        tools = options.delete :tools

        case tools
        when Array
          tools = tools.inject({}) do |acc, definition|
            next definition unless Hash === definition
            IndiferentHash.setup definition
            name = definition.dig('name') || definition.dig('function', 'name')
            if name
              acc.merge(name => definition)
            else
              acc.merge(definition[:type] => definition)
            end
          end
        when nil
          tools = {}
        end

        tools.merge!(LLM.tools messages)
        tools.merge!(LLM.associations messages)

        tools
      end

      #{{{ Processing

      def messages(question, options)
        messages = LLM.chat(question)

        options.merge! LLM.options messages

        if options.delete :websearch
          messages << { role: 'websearch', content: true }
        end

        messages
      end

      def chain_tools(messages, output, tools, options = {}, &block)
        previous_response_id = options[:previous_response_id]

        return output if output.empty?

        raise "Output format unknown #{output}" unless (Hash === output.last) && output.last.include?(:role)

        if output.last[:role] == 'function_call_output'
          begin
            case previous_response_id
            when String
              results = output.select { |m| m[:role].to_s == 'function_call_output' }
              output + ask(results, options.except(:tool_choice).merge(return_messages: true, previous_response_id: previous_response_id), &block)
            else
              output + ask(messages + output, options.except(:tool_choice).merge(return_messages: true), &block)
            end
          rescue Exception
            raise $!
          end
        else
          output
        end
      end

      def parse_tool_call(info)
        arguments, call_id, id, name = IndiferentHash.process_options info.dup, :arguments, :call_id, :id, :name
        arguments = begin
                      JSON.parse arguments
                    rescue
                      Log.debug 'Parsing call error. Tool call:' + "\n" + JSON.pretty_generate(info)
                    end if String === arguments
                    { name: name, arguments: arguments, id: call_id || id }
      end

      def process_response(messages, response, tools, options, &block)
        tool_calls = response['output'].collect do |output|
          case output['type']
          when 'function_call', 'mcp_call'
            self.parse_tool_call(output.dup)
          end
        end.compact

        save_file = options[:save_file]
        tool_call_outputs = LLM.process_calls(tools, tool_calls, save_file: save_file, request_context: options[:request_context], annotations: options[:tool_annotations], &block)

        output = response['output'].collect do |output|
          case output['type']
          when 'message'
            output['content'].collect do |content|
              case content['type']
              when 'output_text'
                IndiferentHash.setup({ role: 'assistant', content: content['text'] })
              end
            end
          when 'reasoning'
            next
          when 'function_call', 'mcp_call'
            [tool_call_outputs.shift, tool_call_outputs.shift]
          when 'image_generation_call'
            {role: 'image', content: output}
          when 'web_search_call'
            next
          else
            eee response
            eee output
            raise
          end
        end.compact.flatten.collect { |o| IndiferentHash.setup o }

        options[:previous_response_id] = response['id'] unless options[:previous_response].to_s == 'false' || FalseClass === options[:previous_response_id]

        output
      end

      def update_meta(response, current_meta = nil)
        current_meta = {} if current_meta.nil?
        IndiferentHash.setup current_meta

        # Extract normalised token fields from the provider usage hash.
        # Chat.normalize_usage handles all known backend response formats
        # (OpenAI Chat, Responses API, GLM, Anthropic) and returns a flat
        # hash keyed by the short names defined in Chat::TOKEN_KEYS.
        tokens = Chat.normalize_usage(response.dig('usage')).reject { |_name, value| value.nil? }

        # Keep the provider values for this request separate from aggregate
        # values.  In particular, do not add the running thread/session total
        # to the chat total: doing that on every request produces the observed
        # triangular (and, after aggregation, worse) growth.
        meta = IndiferentHash.setup(tokens.dup)
        # A lineage digest identifies copied conversational history, not an
        # actual backend request. Persist a request identity so provenance can
        # distinguish two genuinely repeated, otherwise identical inferences.
        meta['inference_id'] = SecureRandom.uuid
        meta['provider_response_id'] = response['id'] if response['id']
        meta['model'] = response['model'] if response['model']
        tokens.each do |name, value|
          session_name = name + '_s'
          Thread.current[session_name] = Thread.current[session_name].to_i + value.to_i
          meta[session_name] = Thread.current[session_name]
        end

        Chat::TOKEN_KEYS.each do |name|
          meta["#{name}_c"] = current_meta["#{name}_c"].to_i + tokens[name].to_i
        end

        Log.medium "Meta: #{Log.fingerprint meta}"

        meta
      end

      def reasoning(response, current_meta = nil)
        return unless Hash === response

        readable = lambda { |value| String === value && !value.strip.empty? }
        parts = []

        if Array === response['output']
          response['output'].each do |item|
            next unless Hash === item && item['type'] == 'reasoning'
            next unless Array === item['summary']

            item['summary'].each do |summary|
              next unless Hash === summary && summary['type'] == 'summary_text'
              parts << summary['text'] if readable.call(summary['text'])
            end
          end
        elsif Array === response['choices']
          choice = response['choices'].first
          message = choice['message'] if Hash === choice
          return unless Hash === message

          # Prefer the plain field so duplicated reasoning_details are not
          # displayed twice. Keep the legacy reasoning_content spelling.
          text = [message['reasoning_content'], message['reasoning']].find(&readable)
          if text
            parts << text
          elsif Array === message['reasoning_details']
            message['reasoning_details'].each do |detail|
              next unless Hash === detail
              text = case detail['type']
                     when 'reasoning.summary' then detail['summary']
                     when 'reasoning.text' then detail['text']
                     end
              parts << text if readable.call(text)
            end
          end
        end

        return if parts.empty?

        parts.join("\n").gsub("\n", ' ')
      end


      def upload_messages(server, messages, options)
        id = Misc.digest(messages)
        messages.unshift({role: 'backend', content: self::TAG})
        TmpFile.with_file [messages, options].to_json do |file|
          CMD.cmd("scp #{file} #{server}:.scout/var/query/#{ id }.json")
        end
        id
      end

      def gather_response(server, id)
        TmpFile.with_file do |file|
          begin
            CMD.cmd("scp #{server}:.scout/var/query/response/#{ id }.json #{ file }")
            JSON.parse(Open.read(file))
          rescue
            sleep 1
            retry
          end
        end
      end

      def save_to_file(messages, options, save_file, exception: nil)
        Open.write save_file Chat.print(messages) if exception
        Open.write save_file + ".options", options.except(:messages, :tools).to_json
        Open.write save_file + ".meta", current_meta.to_json
        Log.warn "Messages and options saved in #{save_file}"
        e.extend LLM::Backend::BackendException
        e.chat tmpfile
      end

      def ask(question, options = {}, &block)
        original_options = options.dup
        request_context = options.delete(:request_context)

        return_messages, return_response, return_tool_calls, log_response, current_meta, relay, process, prompt_strategies, save_file = IndiferentHash.process_options options, 
          :return_messages, :return_response, :return_tool_calls, :log_response, :current_meta, :relay, :process, :prompt_strategies, :save_file,
          return_messages: false, log_response: true

        messages = self.messages question, options

        # Local allowance; extract after messages() merges chat options.
        # Never pass this harness option to the provider.
        inference_limit = IndiferentHash.process_options options, :inference_limit
        unless inference_limit.nil?
          inference_limit = Integer(inference_limit.to_s, 10, exception: false)
          raise ParameterException, 'inference_limit must be a positive integer' unless inference_limit && inference_limit > 0

          # A resumable checkpoint must retain its pending tool results.
          # Chat.clear/follow cut history at previous_response_id.
          if String === options[:previous_response_id]
            unless options[:previous_response].to_s == 'false'
              raise ParameterException, 'Use previous_response: false for bounded inference with a server-managed response id'
            end
            options.delete(:previous_response_id)
            original_options.delete(:previous_response_id)
            messages = Chat.clean(messages, 'previous_response_id')
          end
        end

        # {{{ Infer role and conversation from save_file
        if String === save_file
          parts = save_file.split(/\.files\//)
          agent_chat_file = parts.pop
          main_chat_file = parts * '.files/'
          if Open.exists?(main_chat_file+'.info')
            main_chat_job = Step.load(main_chat_file)
            job_name = main_chat_job.clean_name == 'Default' ? main_chat_file.split('_').last[0..5] : main_chat_job.clean_name
            main_chat_file = [[main_chat_job.workflow, main_chat_job.task_name].compact.collect{|p| p.to_s}*'/', job_name].compact * ' '
          else
            main_chat_file = File.basename(main_chat_file)
          end

          parts = agent_chat_file.split('/').reject{|p| p.end_with?('.society') }.reject{|p| p == 'agent.chat' }
          agent_chat_file = parts * '/'

          tag = [main_chat_file, agent_chat_file].compact * ' '
          pre_message = Log.color(:blue, tag + ' ')
        else
          pre_message = ''
        end

        scope = reasoning_scope(options)
        projection = serialization_prompt(messages, scope, options)
        # Tool declarations are part of the request, not part of the
        # history: extract them before the prompt strategies, so a strategy
        # projects the capabilities the model is offered as well as the
        # messages it is shown. The extraction consumes the declaration
        # messages (tool:, kb:, mcp:, introduce:, association:).
        tools = tools(projection, options)
        # Strategies operate on request-local copies: shared definition
        # sources (the MCP server cache, the agent's tool registry) keep
        # their canonical schema.
        effective_tools = Chat.local_tool_definitions(tools)
        resolved_strategies = prompt_strategies.nil? ? Chat.prompt_strategy_list(options) : prompt_strategies
        prompt = Chat.prepare_prompt(projection, resolved_strategies, options, tools: effective_tools, save_file: save_file)
        # Behavioural annotations are the properties the strategies added
        # to the projected definitions; dispatch strips them from the
        # model's arguments before execution.
        annotations = Chat.tool_annotations(tools, effective_tools)
        Log.medium pre_message + "Prompt strategies: #{resolved_strategies.inspect}; " \
                                 "tool annotations: #{annotations.values.flatten.tally.inspect} (#{annotations.size}/#{effective_tools.size} tools)"
        # Execution keeps the canonical schemas: strategies project the
        # model-facing representation, not the execution contract.
        # Strategy-invented tools (projection only) use their projected
        # definition for execution too, since they have no canonical form.
        execution_tools = Chat.execution_tool_definitions(tools, effective_tools)
        formatted_prompt = serialize_prompt(prompt)
        Log.medium pre_message + "Tools: #{Log.fingerprint effective_tools.keys}" if effective_tools

        request_context = RequestContext.augment(request_context, backend: (self::TAG rescue nil), model: options[:model])

        # {{{ Send job package to remote server for processing
        if relay
          id = upload_messages(relay,  formatted_prompt, options)
          response = gather_response(relay, id)
          IndiferentHash.setup(response)
        else
          client = prepare_client options, messages

          response = begin
                       Log.medium pre_message + "Calling #{self}: #{Log.fingerprint(options.except(:tools))}}"
                       query(client, formatted_prompt, effective_tools, options)
                     rescue Exception => e
                       Log.debug 'Asking error. Options: ' + "\n" + JSON.pretty_generate(options.except(:tools))
                       begin
                         tmpfile = TmpFile.tmp_file 
                         Open.write save_file + ".error", Chat.print(messages) if save_file
                         Open.write tmpfile + ".chat", Chat.print(messages)
                         Open.write tmpfile + ".options", options.except(:messages, :tools).to_json
                         Open.write tmpfile + ".meta", current_meta.to_json
                         Log.warn "Messages and options saved in #{tmpfile}"
                         e.extend LLM::Backend::BackendException
                         e.chat tmpfile
                       rescue
                       end

                       raise e
                     ensure
                       Open.write save_file, Chat.print(messages) if save_file
                     end
        end

        timestamp = Chat.timestamp

        if process
          Scout.var.query.response[process].set_extension(:json).write response.to_json
          return response
        end

        Log.debug pre_message + "Response: #{Log.fingerprint response}"

        raise 'No response' if response.nil?

        reasoning = reasoning response
        Log.medium pre_message + "Reasoning:\n" + Log.color(:cyan, reasoning) if reasoning

        replay = capture_reasoning(response)
        if log_response
          meta = self.update_meta response, current_meta
          meta['reas'] = reasoning if reasoning
          meta['timestamp'] = timestamp
        end
        round_meta = meta || {}
        messages_with_meta = messages
        if round_meta.any?
          messages_with_meta = Chat.setup(messages + [{role: :meta, content: Chat.serialize_meta(round_meta)}])
        end


        response_options = options.merge(save_file: save_file, request_context: request_context, tool_annotations: annotations)
        output = begin
                   return response if return_response
                   process_response messages, response, execution_tools, response_options, &block
                 rescue Exception => e

                   Log.debug pre_message + 'Processing response error. Options: ' + "\n" + JSON.pretty_generate(options.except(:tools))
                   begin
                     tmpfile = TmpFile.tmp_file 
                     previous_response_id_error = options.delete
                     if previous_response_id_error
                       message.unshift IndiferentHash.setup({role: :previous_response_id, content: previous_response_id_error})
                     end
                     Open.write save_file + ".error", Chat.print(messages_with_meta) if save_file
                     Open.write tmpfile + ".chat", Chat.print(messages)
                     Open.write tmpfile + ".options", options.except(:messages, :tools).to_json
                     Open.write tmpfile + ".meta", current_meta.to_json
                     Log.warn "Messages and options saved in #{tmpfile}"
                     e.extend LLM::Backend::BackendException
                     e.chat tmpfile
                   rescue
                   end
                   raise e
                 ensure
                   Open.write save_file, Chat.print(messages_with_meta) if save_file
                 end


        if replay
          packet = [scope, round_signature(output), replay]
          round_meta['reasoning_replay'] = Base64.urlsafe_encode64(packet.to_json, padding: false)
          messages_with_meta = Chat.setup(messages + [{role: :meta, content: Chat.serialize_meta(round_meta)}])
        elsif !log_response && messages.any? { |m| m[:role].to_s == 'meta' }
          # Retain the boundary between two unlogged recursive calls so the
          # second one's output cannot become part of the preceding round.
          messages_with_meta = Chat.setup(messages + [{role: :meta, content: 'replay_boundary=true'}])
        end
        return output if return_tool_calls
        # ScoutCoder: IndiferentHash.process_options deletes the keys it
        # extracts, so anything pulled out of `options` at the top of `ask`
        # that must still hold on tool-call re-entry (here prompt_strategies,
        # like save_file, relay, client, current_meta) has to be re-merged
        # into the options passed to chain_tools; otherwise the recursive
        # `ask` re-reads a nil and silently falls back to defaults.
        if String === options[:previous_response_id] && options[:previous_response].to_s != 'false'
          original_options[:previous_response_id] = options[:previous_response_id] = response_options[:previous_response_id]
        end
        # process_response has already executed the complete tool batch.
        # Only the recursive request consumes another inference round.
        limit_reached = inference_limit == 1 && output.last && output.last[:role].to_s == 'function_call_output'
        if limit_reached
          meta = round_meta
          meta['inference_limit_reached'] = true
          Log.medium pre_message + Chat::INFERENCE_LIMIT_MESSAGE
        else
          original_options[:inference_limit] = inference_limit - 1 if inference_limit
          output = chain_tools messages_with_meta, output, tools, original_options.merge(client: client, tools: tools, log_response: log_response, current_meta: meta, relay: relay, save_file: save_file, prompt_strategies: prompt_strategies, request_context: request_context), &block
        end

        if (log_response || limit_reached) && meta && meta.any?
          # The meta is about to become the first message of a segment that
          # runs until the next meta (a chained tool-call ask, whose own meta
          # was already unshifted inside `output` by the recursive call) or
          # the end of the response.  A reasoning-only request produces no
          # message at all, so its meta covers zero messages: `output` is
          # empty, or starts with the nested meta.  Such rounds are real cost
          # (~7% of prompt tokens in one measured agent log) with nothing to
          # show for it, so mark them explicitly instead of leaving a bare
          # meta for the reader to puzzle over.  `Chat.trace_indices` derives
          # the same fact independently; the marker only makes the persisted
          # meta self-explanatory and is inert for accounting.
          #
          # ScoutCoder: orphan is only meaningful for the meta that opens a
          # segment. Chained tool calls recurse into `ask`, and their metas
          # were already unshifted onto `output` before this point, so the
          # first message of `output` decides: an empty list, or one starting
          # with the nested meta, means this round covered nothing. Do not
          # recompute this from `trace_indices` here: that helper sees the
          # whole chat (parent copies included) and does not exist on this
          # path.
          meta['orphan'] = true if output.empty? || output.first[:role].to_s == 'meta'

          output.unshift({role: :meta, content: Chat.serialize_meta(meta)})
        end

        if output.last && output.last[:role].to_s != 'previous_response_id' && String === options[:previous_response_id]
          output << { role: :previous_response_id, content: options[:previous_response_id] }
        end

        # The ensure above saved the input prefix, not this final round.
        # Persist the assembled transcript for bounded calls before returning.
        Open.write save_file, Chat.print(messages + output) if save_file && inference_limit

        if return_messages
          Chat.setup output
        else
          return Chat::INFERENCE_LIMIT_MESSAGE if Chat.inference_limit_reached?(output)
          output = Chat.clean(output)
          return '' if output.nil? || output.empty?
          Chat.purge(output).reject { |m| m[:role].to_s == 'meta' }.last&.[]('content') || ''
        end
      end

      def image(question, options = {}, &block)
        messages = self.messages question, options

        parameters = IndiferentHash.pull_keys options, :image

        client = prepare_client options, messages

        options[:prompt] = messages.last[:content]
        response = client.images.generate(parameters: options)
        base64_image = begin
                         response.dig('data', 0, 'b64_json')
                       rescue
                         Log.warn 'Image error: ' + "\n" + JSON.pretty_generate(messages)
                         raise $!
                       end
      end


      def embed_query(client, text, parameters = {})
        parameters[:text] = text
        response = client.embeddings(parameters: parameters)
        raise response['error']['message'] if response.include? 'error'
        response.dig('data', 0, 'embedding')
      end

      def embed(text, options = {})
        client = prepare_client options
        embed_query client, text, options
      end
    end

    # Backwards-compatibility with the old pattern (`extend Backend`).
    #
    # We now recommend composing backends by manipulating their singleton class
    # directly, but keeping these hooks makes the transition incremental.
    def self.extended(base)
      base.singleton_class.include(ClassMethods)
    end

    def self.included(base)
      base.extend(ClassMethods)
    end
  end

end
