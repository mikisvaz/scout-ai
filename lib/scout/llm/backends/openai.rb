require_relative 'default'
require 'openai'

module LLM
  # OpenAI Chat Completions backend.
  #
  # Implemented as a module exposing singleton methods (`LLM::OpenAI.ask`, etc).
  # We compose the backend by:
  #   - prepending OpenAIMethods into the singleton class (overrides)
  #   - including Backend::ClassMethods into the singleton class (shared logic)
  module OpenAIMethods
    include Backend::AssistantReasoning

    def capture_reasoning(response)
      assistant_reasoning(response.dig('choices', 0, 'message'))
    end

    def query(client, messages, tools = [], parameters = {})
      parameters[:messages] = messages
      parameters[:tools] = format_tool_definitions(tools) if tools && tools.any?

      Misc.insist([0.5, 2, 10, 60]) do
        client.chat(parameters: parameters)
      end
    end

    def format_tool_definitions(tools)
      tools.values.collect do |obj, definition|
        definition = obj if Hash === obj
        definition

        definition = case definition[:function]
                     when Hash
                       definition
                     else
                       { type: :function, function: definition }
                     end

        definition = IndiferentHash.add_defaults definition, type: :function

        definition[:parameters].delete :defaults if definition[:parameters]

        definition
      end
    end

    def format_tool_call(message)
      tool_call = IndiferentHash.setup(JSON.parse(message[:content]))
      function = tool_call['function'] || {}
      arguments = tool_call['arguments'] || function['arguments'] || {}
      arguments = arguments.to_json unless String === arguments
      call = { id: tool_call['id'] || tool_call['call_id'], type: 'function',
               function: { name: tool_call['name'] || function['name'], arguments: arguments } }
      { role: 'assistant', tool_calls: [call] }
    end

    def format_tool_output(message, last_id = nil)
      info = JSON.parse(message[:content])
      { 'role' => 'tool', 'tool_call_id' => info['call_id'] || info['id'] || last_id,
        'content' => info['content'] }
    rescue JSON::ParserError
      { 'role' => 'tool', 'tool_call_id' => last_id, 'content' => message[:content] }
    end

    # Tool-calls in the Chat Completions API are shaped like:
    #   {"id":"call_...", "type":"function", "function": {"name":"...", "arguments":"{...}"}}
    def parse_tool_call(info)
      IndiferentHash.setup(info)

      function = info['function'] || info[:function] || {}
      IndiferentHash.setup(function)

      name = function[:name] || info[:name]
      id = info[:id] || info['id'] || info[:call_id] || info['call_id']

      arguments = function[:arguments] || info[:arguments] || info['arguments'] || '{}'
      arguments = begin
                    JSON.parse(arguments)
                  rescue
                    arguments
                  end if String === arguments

      { arguments: arguments, id: id, name: name }
    end

    def process_response(messages, response, tools, options, &block)
      raise Exception, response['error'] if response['error']

      message = response.dig('choices', 0, 'message')

      tool_calls = response.dig('choices', 0, 'tool_calls') ||
        response.dig('choices', 0, 'message', 'tool_calls')

      if tool_calls && tool_calls.any?
        tool_calls = tool_calls.collect { |tool_call| parse_tool_call(tool_call) }
        output = LLM.process_calls(tools, tool_calls, save_file: options[:save_file], request_context: options[:request_context], annotations: options[:tool_annotations], &block)
        if capture_reasoning(response) && !message['content'].to_s.empty?
          output.unshift(IndiferentHash.setup(role: 'assistant', content: message['content']))
        end
        output
      else
        [IndiferentHash.setup(message)]
      end
    end
  end

  module OpenAI
    TAG = 'openai'
    DEFAULT_MODEL = 'gpt-5-nano'

    class << self
      prepend OpenAIMethods
      include Backend::ClassMethods
    end
  end
end
