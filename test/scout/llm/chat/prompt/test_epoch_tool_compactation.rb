  require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')
  require File.expand_path(__FILE__).sub(%r(.*/test/), '').sub(/test_(.*)\.rb/,'\\1')

  require 'scout/llm/chat/prompt/epoch_tool_compactation'
  class TestEpochToolCompactation < Test::Unit::TestCase

  # Legacy epoch tool compaction regression suite.
  #
  # epoch_tool_compactation is a maintenance-only strategy superseded by context
  # projection as the default context management mechanism. These tests
  # cover the supported behaviour of the current implementation: explicit
  # strategy selection and dispatch, configuration precedence and
  # validation, explicit disablement, preservation of canonical inputs,
  # deterministic reconstruction, protocol-safe handling of parallel,
  # unmatched and malformed tool interactions and retention of recovery
  # information when compaction occurs.

  # --- fixtures ------------------------------------------------------------

  def call_message(name, arguments, id)
    {role: 'function_call',
     content: {name: name, arguments: arguments, id: id}.to_json}
  end

  def output_message(id, content, step: nil)
    hash = {name: 'tool', content: content, id: id}
    hash[:step] = step if step

    {role: 'function_call_output', content: hash.to_json}
  end

  def base_history
    messages = [{role: 'user', content: 'start'}]

    60.times do |f|
      id = "calls_#{f}"

      name, arguments =
        case f
        when 9  then ['repeated_tools', {'q' => 'repeat-me'}]
        when 49 then ['repeated_tools', {'q' => 'repeat-me'}]
        else ["tools_#{f}", {'n' => f}]
        end

      content =
        case f
        when 9  then 'r' * 500
        when 49 then 'repeat result'
        when 14 then 'z' * 500
        when 19 then 'x' * 5000
        else "ok #{f}"
        end

      messages << call_message(name, arguments, id)
      messages << output_message(id, content,
                                 step: (f == 19 ? 'ScoutCoder/help_list_repo_documents/Default_71d0305e' : nil))
    end

    messages
  end

  def parsed(message)
    Chat.epoch_increment_parse_tool_json(message[:content])
  end

  def call_index(messages, id)
    messages.index do |m|
      m[:role].to_s == 'function_call' && parsed(m) && parsed(m)['id'] == id
    end
  end

  def records(result)
    result.select { |msg| msg[:compacted] }
  end

  def call_ids(result)
    result.select { |msg| msg[:role].to_s == 'function_call' }
          .collect { |msg| parsed(msg)['id'] }
  end

  def contents_containing(result, text)
    result.select { |msg| msg[:content].to_s.include?(text) }
  end

  # --- 1. explicit strategy selection and dispatch -------------------------

  def test_prepare_prompt_dispatches_epoch_strategy_with_flat_options
    result = Chat.prepare_prompt(base_history, ['epoch_tool_compactation'],
                                 {tool_compactation_context_tokens: 12_000})

    assert !records(result).empty?,
           'strategy not applied through prepare_prompt'
  end

  def test_prepare_prompt_keeps_prompt_untouched_when_nothing_to_compact
    history = [
      {role: 'user', content: 'hi'},
      call_message('tools_1', {'n' => 1}, 'calls_1'),
      output_message('calls_1', 'ok')
    ]

    result = Chat.prepare_prompt(history, ['epoch_tool_compactation'])

    assert_equal history, result
  end

  # --- 2. configuration precedence and validation --------------------------

  def test_policy_resolves_explicit_settings_with_defaults
    policy = Chat::ToolCompaction.policy(context_tokens: 12_000)

    assert_equal 12_000, policy[:context_tokens]
    assert_equal 24, policy[:full]
    assert_nil policy[:initial_size]
    assert_equal 0.6, policy[:immediate_share]
    assert_equal 800, policy[:max_chars]
  end

  def test_policy_rejects_unknown_settings
    e = assert_raise(ArgumentError) do
      Chat::ToolCompaction.policy(unknown_option: 1)
    end

    assert_match(/unknown/i, e.message)
  end

  def test_policy_rejects_context_tokens_below_hard_floor
    assert_raise(ArgumentError) do
      Chat::ToolCompaction.policy(context_tokens: 1)
    end
  end

  def test_policy_rejects_max_chars_below_32
    assert_raise(ArgumentError) do
      Chat::ToolCompaction.policy(context_tokens: 8_000, max_chars: 16)
    end
  end

  # --- 3. explicit strategy disablement -----------------------------------

  def test_disablement_returns_input_unchanged
    history = [
      {role: 'user', content: 'hi'},
      call_message('tools_1', {'n' => 1}, 'calls_1'),
      output_message('calls_1', 'ok' * 500)
    ]

    result = Chat.epoch_tool_compactation(history,
                         context_tokens: 12_000,
                         initial_size: 0)

    assert_equal history, result
  end

  # --- 4. preservation of canonical input messages ------------------------

  def test_canonical_input_messages_are_preserved
    history = base_history
    snapshot = Marshal.load(Marshal.dump(history))

    Chat.epoch_tool_compactation(history, context_tokens: 12_000)

    assert_equal snapshot, history
  end

  # --- 5. deterministic reconstruction --------------------------------------

  def test_transform_is_deterministic
    first = Chat.epoch_tool_compactation(base_history, context_tokens: 12_000)
    second = Chat.epoch_tool_compactation(base_history, context_tokens: 12_000)

    assert_equal first.collect { |m| [m[:role], m[:content]] },
                 second.collect { |m| [m[:role], m[:content]] }
  end

  # --- 6. protocol-safe handling of parallel, unmatched and malformed -----

  def test_orphans_and_malformed_messages_are_untouched
    input = base_history

    malformed_call = {role: 'function_call', content: 'not json at all'}
    malformed_output = {role: 'function_call_output', content: 'also not json'}
    orphan_call = call_message('orphan_tools', {'a' => 1}, 'calls_orphan')
    orphan_output = output_message('calls_unknown_id', 'orphan output')

    input << {role: 'assistant', content: 'separator'}
    input << malformed_call
    input << malformed_output
    input << orphan_call
    input << orphan_output

    result = Chat.epoch_tool_compactation(input, context_tokens: 12_000)

    [malformed_call, malformed_output, orphan_call, orphan_output].each do |m|
      assert result.include?(m), "message modified or removed: #{m[:role]}"
    end
  end

  def test_parallel_batch_is_kept_together_or_dropped_together
    batch = [call_message('alpha', {'q' => 1}, 'alpha_calls'),
             call_message('beta', {'q' => 2}, 'beta_calls'),
             output_message('alpha_calls', 'a' * 5_000),
             output_message('beta_calls', 'b' * 5_000)]

    input = [{role: 'user', content: 'start'}, *batch]

    result = Chat.epoch_tool_compactation(input, context_tokens: 12_000)

    batch_ids = %w[alpha_calls beta_calls]
    present = batch_ids.all? { |id| call_ids(result).include?(id) }
    absent = batch_ids.none? { |id| call_ids(result).include?(id) }

    assert present || absent,
           'parallel calls split: some batch members kept, others lost'
  end

  def test_surviving_calls_are_immediately_followed_by_their_output
    result = Chat.epoch_tool_compactation(base_history, context_tokens: 12_000)

    result.each_with_index do |msg, index|
      next unless msg[:role].to_s == 'function_call'

      following = result[index + 1]

      assert following, "call at #{index} has no following message"
      assert_equal 'function_call_output', following[:role].to_s,
                   "message after call at #{index} is not its output"
      assert_equal parsed(msg)['id'], parsed(following)['id'],
                   "output after call at #{index} has a different id"
      assert !following[:compacted], 'record inserted inside a pair'
    end
  end

  # --- 7. retention of recovery information -------------------------------

  def test_record_contents_name_id_sizes_and_job_pointer
    result = Chat.epoch_tool_compactation(base_history, context_tokens: 12_000)
    records = records(result)

    assert_equal 1, records.size
    text = records.first[:content]

    assert text.include?('Tool: tools_19')
    assert text.include?('Call id: calls_19')
    assert_match(/Original sizes: arguments \d+ chars, output 5000 chars/, text)
    assert text.include?('ScoutCoder/help_list_repo_documents')
  end

  def test_max_chars_caps_record_content
    small = Chat.epoch_tool_compactation(base_history, context_tokens: 12_000,
                        max_chars: 120)
    large = Chat.epoch_tool_compactation(base_history, context_tokens: 12_000,
                        max_chars: 800)

    assert_equal 1, records(small).size
    assert_equal 1, records(large).size
    assert records(small).first[:content].length <= 120
    assert records(large).first[:content].length <= 800
  end
end
