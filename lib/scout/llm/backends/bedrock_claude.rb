require_relative 'anthropic'

module LLM
  module Bedrock
    module ClaudeMessages
      TAG = 'bedrock'
      DEFAULT_MODEL = nil

      class << self
        include Backend::ClassMethods
        include AnthropicMethods

        def query(client, messages, tools = [], parameters = {})
          parameters = messages_parameters(messages, tools, parameters)
          model = parameters.delete(:model)
          parameters[:anthropic_version] ||= 'bedrock-2023-05-31'
          response = client.invoke_model(model_id: model, content_type: 'application/json', body: parameters.to_json)
          JSON.parse(response.body.string)
        end
      end
    end
  end
end
