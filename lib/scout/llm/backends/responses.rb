require_relative 'default'
require 'openai'

module LLM
  # OpenAI Responses API backend.
  #
  # This backend uses the default shared implementation in Backend::ClassMethods,
  # which targets the `client.responses.create` endpoint.
  module ResponsesMethods
    def query(client, messages, tools = [], parameters = {})
      include_fields = Array(parameters[:include]) | ['reasoning.encrypted_content']
      super(client, messages, tools, parameters.merge(include: include_fields))
    end
  end

  module Responses
    TAG = 'responses'
    DEFAULT_MODEL = 'gpt-5-nano'

    class << self
      prepend ResponsesMethods
      include Backend::ClassMethods
    end
  end
end
