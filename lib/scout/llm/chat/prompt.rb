require_relative 'prompt/shorten_tools'
require_relative 'prompt/epoch_tool_compactation'
require_relative 'prompt/context_projection'
require_relative 'prompt/inbox'
require_relative 'prompt/declare_intent'

module Chat

  REGISTERED_STRATEGIES = {}
  DEFAULT_CONTEXT_STRATEGY = %w(declare_intent context_projection inbox)
  DEFAULT_SHORT_STRING_LENGTH = 200
  DEFAULT_SHORT_JSON_LENGTH = 2000
  COMPACTATION_MESSAGE='CONTEXT-COMPACTED'

  # --- Shared utility used by all strategies ---

  def self.shorten_string(string, size = DEFAULT_SHORT_STRING_LENGTH, step: nil)
    new = Log.truncate_string(string, size)
    if new.length < string.length
      new_array = [COMPACTATION_MESSAGE, 'Historical account compacted for context efficiency; it does not faithfully represent what happened',  "Original content length: #{string.length}"]
      if step
        new_array << "Full output found in job: #{step}"
      end
      new_array << 'Do not execute, copy or otherwise use this string as-is.'
      new_array << "Preview: <<#{new}>>"
      new = "[#{new_array * ' - '}]"
    end
    new
  end

  # --- Prompt strategy dispatcher ---

  # Prompt strategies shape the request presented to the model: the message
  # history AND the assembled tool definitions. `tools` is the request-local
  # hash the backend extracted from the chat before running the strategies
  # (see Backend::ClassMethods#ask); strategies may read it or project it,
  # mutating the definitions in place (declare_intent adds behavioural
  # parameters to the model-facing schema). The backend then computes the
  # difference between the canonical and the projected definitions and
  # keeps the annotations out of execution.
  #
  # The inbox takes the chat path. A strategy opts into the tool definitions
  # by declaring an explicit `tools:` parameter (see strategy_accepts_tools);
  # strategies with any other parameter shape are called with the prompt
  # only, exactly as before tools were available.
  def self.prepare_prompt(prompt, prompt_strategies = nil, options={}, tools: nil, save_file: nil)
    return apply_strategy(prompt_strategies, prompt, tools) if Proc === prompt_strategies
    prompt_strategies = prompt_strategy_list(options) if prompt_strategies.nil?
    prompt_strategies = prompt_strategies.split(',') if String === prompt_strategies
    prompt_strategies.each do |strategy|
      prompt = case strategy
               when 'shorten_tools'
                 Chat.shorten_tools(prompt)
               when 'shorten_tools_epoch'
                 Chat.shorten_tools_epoch(prompt)
               when 'shorten_tools_epoch_increment'
                 Chat.shorten_tools_epoch_increment(prompt)
               when 'context_projection', :context_projection
                 projection = IndiferentHash.pull_keys options, :tool_compactation
                 projection.keys_to_sym!
                 requested_output = %i[max_output_tokens max_completion_tokens max_tokens].filter_map { |k| options[k] }.map(&:to_i).max
                 if requested_output && !projection.key?(:output_reserve)
                   defaults = ContextProjection.policy(**projection)
                   projection[:output_reserve] = [requested_output, defaults[:reserve]].max
                 end
                 ContextProjection.project(prompt, save_file: save_file, **projection)
               when 'epoch_tool_compactation', :epoch_tool_compactation
                 tool_compaction = IndiferentHash.pull_keys options, :tool_compactation
                 tool_compaction.keys_to_sym!
                 Chat.epoch_tool_compactation(prompt, **tool_compaction)
               when 'inbox'
                 Chat.inbox(prompt, save_file: save_file)
               when 'declare_intent'
                 Chat.declare_intent(prompt, tools)
               when 'none'
                 prompt
               else
                 strategy_proc = REGISTERED_STRATEGIES[strategy]
                 if strategy_proc
                   apply_strategy(strategy_proc, prompt, tools)
                 else
                   strategy_method = Chat.method(strategy.to_sym)
                   if strategy_accepts_tools(strategy_method)
                     Chat.send(strategy.to_sym, prompt, tools: tools)
                   else
                     Chat.send(strategy.to_sym, prompt)
                   end
                 end
               end
    end
    return prompt
  end

  # The effective strategy list for a request: the explicit option, then
  # the Scout::Config/env fallback, then the default. Exposed separately so
  # the ask cache digest can distinguish requests prepared under different
  # strategy configurations (LLM.ask), and so prepare_prompt and the digest
  # can never resolve different lists.
  def self.prompt_strategy_list(options)
    options = IndiferentHash.setup(options) if options
    list = options[:prompt_strategies] if options
    return list unless list.nil?
    Scout::Config.get(:prompt_strategies, :chat, :scout_ai, env: 'PROMPT_STRATEGY', default: DEFAULT_CONTEXT_STRATEGY)
  end

  # A strategy opts into the request's tool definitions by declaring an
  # explicit `tools:` keyword parameter. Ruby arity is not a reliable signal
  # here: (prompt, threshold = 100) or (prompt, **options) accept other
  # parameter shapes, and a positional second parameter for some other
  # purpose must not receive the tools hash. Both Procs and Methods expose
  # #parameters in the same shape.
  def self.strategy_accepts_tools(strategy)
    strategy.parameters.any? { |type, name| %i[key keyreq].include?(type) && name == :tools }
  end

  # Strategy invocation under the `tools:` contract: strategies that opt in
  # receive the request-local tool definitions; every other parameter shape
  # is called with the prompt only, exactly as before tools were available.
  def self.apply_strategy(strategy, prompt, tools)
    if strategy_accepts_tools(strategy)
      strategy.call(prompt, tools: tools)
    else
      strategy.call(prompt)
    end
  end
end
