require 'scout'
require_relative 'default'

module LLM
  module AnthropicMethods
    def capture_reasoning(response)
      positioned_reasoning(response['content']) do |block|
        case block['type']
        when 'thinking', 'redacted_thinking' then :reasoning
        when 'text', 'tool_use' then 1
        else 0
        end
      end
    end

    def reasoning(response, current_meta = nil)
      texts = Array(response['content']).filter_map { |b| b['thinking'] if b['type'] == 'thinking' }
      texts.join(' ').tr("\n", ' ') unless texts.empty?
    end

    def serialize_round(round, state)
      items, results = positioned_items(round, state, %w[thinking redacted_thinking])
      blocks = items.flat_map do |item|
        if (item[:role] || item['role']).to_s == 'assistant'
          content = item[:content]
          Array === content ? content : [{ type: 'text', text: content }]
        else
          [item]
        end
      end
      messages = [{ role: 'assistant', content: blocks }]
      messages << { role: 'user', content: results.flat_map { |r| r[:content] } } unless results.empty?
      messages
    end

    def extra_options(options, messages = nil)
      format, max_tokens = IndiferentHash.process_options options, :format, :max_tokens, max_tokens: 1000

      options[:max_tokens] = max_tokens

      case format.to_sym
      when :json, :json_object
        options[:response_format] = { type: 'json_object' }
      else
        options[:response_format] = { type: format }
      end if format
    end

    def client(options, messages = nil)
      url, key = IndiferentHash.process_options options,
        :url, :key

      # ScoutCoder: the anthropic gem (>= 1.x, e.g. 1.17.0) Client#initialize
      # accepts api_key: / auth_token: / base_url:, NOT access_token: (that
      # is ruby-openai's keyword). Passing access_token: raises
      # ArgumentError: unknown keyword. Verify kwargs against the installed
      # gem's lib/anthropic/client.rb when touching this.
      require 'anthropic'
      Object::Anthropic::Client.new(
        api_key: key,
        base_url: url
      )
    end

    def messages_parameters(messages, tools, parameters)
      system, conversation = messages.partition { |m| m[:role].to_s == 'system' }
      request = parameters.merge(messages: conversation)
      request[:system] = system.map { |m| m[:content] }.join("\n") unless system.empty?
      request[:tools] = format_tool_definitions(tools) if tools && tools.any?
      request
    end

    def query(client, messages, tools = [], parameters = {})
      request = messages_parameters(messages, tools, parameters)
      if client.method(:messages).arity.zero?
        JSON.parse(client.messages.create(**request).to_json)
      else
        client.messages(parameters: request)
      end
    end

    def format_tool_definitions(tools)
      tools.values.collect do |obj, info|
        info = obj if Hash === obj
        info = IndiferentHash.setup(info.dup)
        info = IndiferentHash.setup(info[:function].dup) if Hash === info[:function]
        info[:type] = 'custom' if info[:type].to_s == 'function'
        info[:input_schema] = info.delete('parameters') if info['parameters']
        info[:description] ||= ''
        info
      end
    end

    def format_tool_call(message)
      tool_call = IndiferentHash.setup(JSON.parse(message[:content]))
      arguments = tool_call.delete('arguments') || tool_call[:function].delete('arguments') || '{}'
      arguments = JSON.parse arguments if String === arguments
      name = tool_call[:name]
      id = tool_call.delete('call_id') || tool_call.delete('id') || tool_call.delete('tool_use_id')
      tool_call['id'] = id
      tool_call['type'] = 'tool_use'
      tool_call['name'] ||= name
      tool_call['input'] = arguments
      tool_call.delete :function
      { role: 'assistant', content: [tool_call] }
    end

    def format_tool_output(message, last_id = nil)
      info = JSON.parse(message[:content])
      id = info.delete('call_id') || info.delete('id') || info.delete('tool_use_id') || info[:function].delete('id')
      tool_output = { type: 'tool_result', tool_use_id: id, content: info['content'] }
      { role: 'user', content: [tool_output] }
    end

    def parse_tool_call(info)
      arguments, id, name = IndiferentHash.process_options info, :input, :id, :name
      { arguments: arguments, id: id, name: name }
    end

    def process_response(messages, response, tools, options, &block)
      IndiferentHash.setup response

      response[:content].collect do |output|
        IndiferentHash.setup output
        case output[:type].to_s
        when 'text'
          IndiferentHash.setup({ role: :assistant, content: output[:text] })
        when 'reasoning', 'thinking', 'redacted_thinking'
          next
        when 'tool_use'
          tool_call = parse_tool_call(output)
          LLM.process_calls(tools, [tool_call], save_file: options[:save_file], request_context: options[:request_context], annotations: options[:tool_annotations], &block)
        when 'web_search_call'
          next
        else
          eee response
          eee output
          raise
        end
      end.compact.flatten
    end

    def embed_query(client, text, options = {})
      raise 'Anthropic does not offer embeddings'
    end
  end

  module Anthropic
    TAG = 'anthropic'
    DEFAULT_MODEL = 'claude-sonnet-4-5'

    class << self
      prepend AnthropicMethods
      include Backend::ClassMethods
    end
  end
end
