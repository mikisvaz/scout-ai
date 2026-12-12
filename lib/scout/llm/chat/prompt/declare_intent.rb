module Chat
  # declare_intent: a behavioural intervention, not a capability.
  #
  # Projects a short `intent` parameter onto every tool definition of the
  # request, asking the model to state in one sentence what it is trying to
  # achieve with each call. The parameter is an annotation of the
  # model-facing schema, not part of the tool's execution contract:
  #
  #   * canonical definitions keep their original schema, so MCP server
  #     schemas, agent tool registries and job digests are unaffected;
  #   * the backend computes the difference between canonical and projected
  #     definitions (LLM.tool_annotations) and dispatch strips the
  #     annotation from the call arguments before execution
  #     (LLM.process_calls, `annotations:`);
  #   * the recorded tool call keeps the model's original arguments, so
  #     provenance and context retention (ContextProjection::Retention
  #     keeps `intent` ahead of other arguments) continue to work.
  #
  # The strategy receives the request-local tool definitions the backend
  # assembled for this inference (see Backend::ClassMethods#ask) and mutates
  # them in place; it returns the prompt unchanged, so the intervention
  # lives entirely in the tool schema. It runs first in the default list;
  # note that context_projection does not currently see the tool
  # definitions at all (its budget for the tool registry is a separate,
  # calibrated estimate) - the ordering simply keeps the projected schema
  # available to any strategy that needs it.
  #
  # Schema safety: the strategy only decorates conventional function-tool
  # object schemas. It leaves a tool alone when
  #   * a genuine `intent` parameter already exists (its meaning,
  #     description and required status are preserved untouched),
  #   * the parameter schema is not an ordinary object schema (a different
  #     JSON-Schema type, or a composition schema with $ref/oneOf/anyOf/
  #     allOf - MCP servers may publish such schemas), or
  #   * the definition is a provider-native tool (a top-level type other
  #     than 'function'/'custom'), whose schema the provider owns.
  # A definition without any parameter schema gets a minimal object schema
  # carrying only the intent property.
  INTENT_PROPERTY = 'intent'
  INTENT_DESCRIPTION = 'Short sentence describing why you are running this command'
  CONVENTIONAL_TOOL_TYPES = %w(function custom)
  COMPOSITION_KEYS = %i[$ref oneOf anyOf allOf]

  # Preserve older direct callers; prompt strategies opt in via tools:.
  def self.declare_intent(prompt, legacy_tools = nil, tools: nil)
    tools ||= legacy_tools || {}
    tools.each_value do |entry|
      definition = Array === entry ? entry[1] : entry
      next unless Hash === definition

      # Definitions come from Ruby constructors (symbol keys) or provider
      # JSON (string keys); normalize access without forking a schema that
      # already exists under the other spelling.
      definition = IndiferentHash.setup(definition)

      tool_type = schema_lookup(definition, :type)
      next if tool_type && !CONVENTIONAL_TOOL_TYPES.include?(tool_type.to_s)

      function = definition[:function]
      function = definition unless Hash === function
      function = IndiferentHash.setup(function)

      parameters = function[:parameters]
      if Hash === parameters
        schema_type = schema_lookup(parameters, :type)
        next if schema_type && schema_type.to_s != 'object'
        next if COMPOSITION_KEYS.any? { |k| schema_lookup(parameters, k) }

        properties = schema_lookup(parameters, :properties)
        properties = parameters[:properties] = {} unless Hash === properties
      else
        parameters = function[:parameters] = { type: 'object', properties: {} }
        properties = parameters[:properties]
      end
      properties = IndiferentHash.setup(properties)

      next if properties.key?(:intent) || properties.key?(INTENT_PROPERTY)

      # Keep the key style of the schema we extend: provider-JSON schemas
      # use string keys, Ruby-built ones use symbols.
      if properties.empty? || properties.keys.any? { |k| !(String === k) }
        key = :intent
      else
        key = INTENT_PROPERTY
      end
      properties[key] = { type: 'string', description: INTENT_DESCRIPTION }

      required = schema_lookup(parameters, :required)
      required = parameters[:required] = [] unless Array === required
      required << key unless required.map(&:to_s).include?(INTENT_PROPERTY)
    end
    prompt
  end
end
