require_relative 'prompt/shorten_tools'
require_relative 'prompt/epoch_tool_compactation'
require_relative 'prompt/context_projection'
require_relative 'prompt/inbox'

module Chat

  REGISTERED_STRATEGIES = {}
  DEFAULT_CONTEXT_STRATEGY = %w(context_projection inbox)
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

  # The inbox takes the chat path. Only the pairwise strategy receives the
  # optional sizing policy. Registered strategies and Procs take the prompt.
  def self.prepare_prompt(prompt, prompt_strategies = nil, options={}, save_file: nil)
    return prompt_strategies.call(prompt) if Proc === prompt_strategies
    prompt_strategies = Scout::Config.get(:prompt_strategies, :chat, :scout_ai, env:'PROMPT_STRATEGY', default: DEFAULT_CONTEXT_STRATEGY) if prompt_strategies.nil?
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
                 feedback = yield(prompt, projection) if block_given?
                 ContextProjection.project(prompt, feedback: feedback, **projection)
               when 'epoch_tool_compactation', :epoch_tool_compactation
                 tool_compaction = IndiferentHash.pull_keys options, :tool_compactation
                 tool_compaction.keys_to_sym!
                 Chat.epoch_tool_compactation(prompt, **tool_compaction)
               when 'inbox'
                 Chat.inbox(prompt, save_file: save_file)
               when 'none'
                 prompt
               else
                 strategy_proc = REGISTERED_STRATEGIES[strategy]
                 if strategy_proc
                   strategy_proc.call(prompt)
                 else
                   Chat.send(strategy.to_sym, prompt)
                 end
               end
    end
    return prompt
  end
end
