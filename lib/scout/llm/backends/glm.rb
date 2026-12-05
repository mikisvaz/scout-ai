require_relative 'default'
require_relative 'openai'
require 'openai'

module LLM
  # GLM Chat Completions backend.
  #
  # Implemented as a module exposing singleton methods (`LLM::OpenAI.ask`, etc).
  # We compose the backend by:
  #   - prepending GLMAIMethods into the singleton class (overrides)
  #   - including Backend::ClassMethods into the singleton class (shared logic)
  module GLMAIMethods
    def reasoning_fields
      %w[reasoning_content]
    end

    def legacy_reasoning(meta, options)
      if meta[:reas] && meta[:model].to_s.match?(/\Aglm/i) && meta[:model] == options[:model]
        { 'reasoning_content' => meta[:reas].to_s }
      end
    end

    def format_other(message)
      role = message[:role]

      case role.to_s
      when 'image'
        path = message[:content]
        path = Chat.find_file path
        if Open.remote?(path)
          { role: :user, content: { type: :image_url, image_url: {url: path} } }
        elsif Open.exists?(path)
          path = encode_image(path)
          { role: :user, content: [{ type: :image_url, image_url: {url: path} }] }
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
        # ScoutCoder: keep the wire payload key-clean; see the matching branch
        # in Backend::ClassMethods#format_other (default.rb).
        IndiferentHash.setup({ role: message[:role], content: message[:content] })
      end
    end

    def image(question, options = {}, &block)
      messages = self.messages question, options

      parameters = IndiferentHash.pull_keys options, :image

      client = prepare_client options.merge(model: 'glm-image'), messages

      parameters = {
        model: options[:model],
        prompt: messages.last[:content],
        size: '1280x1280',
        quality: 'hd'
      }.merge(parameters)

      messages = client.images.generate(parameters: parameters)
      base64_image = begin
                       messages.select{|info| info[:role] == 'image' }.first['content']['result']
                     rescue
                       Log.warn 'Image error: ' + "\n" + JSON.pretty_generate(messages)
                       raise $!
                     end
    end

  end


  module GLM
    TAG = 'glm'
    DEFAULT_MODEL = 'glm-turbo'

    class << self
      prepend OpenAIMethods
      prepend GLMAIMethods
      include Backend::ClassMethods
    end
  end
end
