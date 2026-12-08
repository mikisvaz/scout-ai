require_relative 'default'
require 'ollama-ai'

module LLM
  module OLlamaMethods
    include Backend::AssistantReasoning

    def reasoning_fields
      %w[thinking]
    end

    def capture_reasoning(response)
      fields = response.filter_map { |part| assistant_reasoning(part['message']) }
      { 'thinking' => fields.map { |f| f['thinking'] }.join } unless fields.empty?
    end

    def extra_options(options, messages = nil)
      format = IndiferentHash.process_options options, :format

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

      Ollama.new(
        credentials: {
          address: url,
          bearer_token: key
        }
      )
    end

    def query(client, messages, tools = [], parameters = {})
      parameters[:stream] = false
      parameters[:tools] = format_tool_definitions(tools) if tools && tools.any?
      parameters[:messages] = messages

      begin
        client.chat(parameters)
      rescue
        Log.debug 'Input parameters: ' + "\n" + JSON.pretty_generate(parameters)
        raise $!
      end
    end

    def embed_query(client, text, parameters = {})
      parameters[:input] = text

      begin
        embeddings = client.request('api/embed', parameters)
      rescue
        Log.debug 'Input parameters: ' + "\n" + JSON.pretty_generate(parameters)
        raise $!
      end

      Array === text ? embeddings.first['embeddings'] : embeddings.first['embeddings'].first
    end

    def parse_tool_call(info)
      arguments, name = IndiferentHash.process_options info['function'], :arguments, :name
      id = info[:id] || name + '_' + Misc.digest(arguments)
      { arguments: arguments, id: id, name: name }
    end

    def process_response(messages, responses, tools, options, &block)
      output = responses.collect do |response|

        message = IndiferentHash.setup response['message']
        tool_calls = response.dig('tool_calls') ||
          response.dig('message', 'tool_calls')

        next if message[:role] == 'assistant' && message[:content].empty? && tool_calls.nil?

        if tool_calls && tool_calls.any?
          tool_calls = tool_calls.collect { |tool_call| parse_tool_call(tool_call) }
          output = LLM.process_calls tools, tool_calls, save_file: options[:save_file], request_context: options[:request_context], annotations: options[:tool_annotations], &block
          if message[:thinking] && !message[:content].to_s.empty?
            output.unshift(IndiferentHash.setup(role: 'assistant', content: message[:content]))
          end
          output
        else
          [message]
        end
      end.flatten.compact

      output
    end

    def format_tool_definitions(tools)
      tools.values.collect do |obj, definition|
        definition = obj if Hash === obj
        definition = IndiferentHash.setup definition

        definition = case definition[:function]
                     when Hash
                       definition
                     else
                       { type: :function, function: definition }
                     end

        definition = IndiferentHash.add_defaults definition, type: :function

        definition
      end
    end

    def format_tool_call(message)
      tool_call = JSON.parse(message[:content])
      arguments = tool_call.delete('arguments') || {}
      id = tool_call.delete('id')
      name = tool_call.delete('name')
      tool_call['type'] = 'function'
      tool_call['function'] ||= {}
      tool_call['function']['name'] ||= name
      tool_call['function']['arguments'] ||= arguments
      { role: 'assistant', tool_calls: [tool_call] }
    end

    def format_tool_output(message, last_id = nil)
      info = JSON.parse(message[:content])
      id = info.delete('id') || ''
      info['role'] = 'tool'
      info
    end

    # ScoutCoder: Backend::ClassMethods#ask assigns into the meta hash
    # (meta['timestamp'] = ...) right after update_meta, so a backend override
    # MUST return a Hash; returning nil crashes the request when log_response
    # is on (the default). Ollama does not report OpenAI-style usage here, so an
    # empty hash keeps the request working.
    def update_meta(response, current_meta = nil)
      {}
    end

    def reasoning(response, current_meta = nil)
      capture_reasoning(response)&.fetch('thinking')&.tr("\n", ' ')
    end

  end

  module OLlama
    TAG = 'ollama'
    DEFAULT_MODEL = 'llama3.1'

    class << self
      prepend OLlamaMethods
      include Backend::ClassMethods
    end
  end
end
