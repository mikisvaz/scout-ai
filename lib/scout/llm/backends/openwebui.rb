require 'openai'
require 'rest-client'
require_relative 'openai'

module LLM
  # OpenWebUI backend.
  #
  # OpenWebUI exposes an OpenAI-compatible Chat Completions API, but it is not
  # accessed through the OpenAI ruby client.
  #
  # Historically we copied singleton methods from `LLM::OpenAI` via hooks.
  # That binds `self` to the original module and breaks internal dispatch.
  #
  # Instead, we reuse behaviour by including `OpenAIMethods` in our own methods
  # module, and compose via `prepend`.
  module OpenWebUIMethods
    include OpenAIMethods

    def reasoning_fields
      super + %w[thinking]
    end

    def client(options, messages = nil)
      url, key, model, request_timeout = IndiferentHash.process_options options,
        :url, :key, :model, :request_timeout, 
        request_timeout: 12000

      {
        base_url: url,
        key: key,
        model: model,
        method: :post,
        request_timeout: request_timeout,
        action: 'chat/completions'
      }
    end

    def query(client, messages, tools = [], parameters = {})
      base_url, key, model, method, action, timeout = IndiferentHash.process_options client.dup, :base_url, :key, :model, :method, :action, :request_timeout
      url = File.join(base_url, action.to_s)

      parameters = parameters.dup
      parameters[:model] ||= model
      parameters[:tools] = format_tool_definitions(tools) if tools && tools.any?
      parameters[:messages] = messages
      payload = parameters.to_json

      Log.low "OpenWebUI payload: " \
        "bytes=#{payload.bytesize} " \
        "messages=#{messages.size} " \
        "message_bytes=#{messages.to_json.bytesize} " \
        "tools_bytes=#{parameters[:tools].to_json.bytesize} " \
        "sha256=#{Digest::SHA256.hexdigest(payload)}"

      headers = IndiferentHash.setup({ 'Authorization' => "Bearer #{key}", 'Content-Type' => 'application/json'})
      Misc.insist([0.5, 2, 10, 30, 60]) do
        response = case method.to_sym
                   when :post
                     request_options = {
                       method: :post,
                       url: url,
                       payload: payload,
                       headers: headers
                     }

                     request_options[:timeout] = timeout.to_i if timeout
                     request_options[:open_timeout] = timeout.to_i if timeout
                     request_options[:read_timeout] = timeout.to_i if timeout
                     request_options[:verify_ssl] = false
                     begin
                       RestClient::Request.execute(**request_options)
                     rescue RestClient::ExceptionWithResponse => e
                       Log.warn "OpenWebUI HTTP #{e.response.code}"
                       Log.warn "OpenWebUI error: #{e.response.body}"
                       Open.write('/tmp/payload.json', payload)
                       raise e
                     end
                   else
                     raise 'Get not supported'
                   end

        if response.body.nil? || response.body == 'null'
          raise "No response body: #{JSON.pretty_generate(response)}"
        else
          JSON.parse(response.body)
        end
      end
    end

    def parse_tool_call(info)
      IndiferentHash.setup info
      arguments, name = IndiferentHash.process_options info['function'], :arguments, :name
      arguments = JSON.parse arguments
      id = info[:id] || name + '_' + Misc.digest(arguments)
      { arguments: arguments, id: id, name: name }
    end
  end

  module OpenWebUI
    TAG = 'openwebui'
    DEFAULT_MODEL = 'llama3.1'

    class << self
      prepend OpenWebUIMethods
      include Backend::ClassMethods
    end
  end
end
