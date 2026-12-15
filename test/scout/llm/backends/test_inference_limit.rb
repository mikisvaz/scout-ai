require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')
require 'scout/llm/backends/glm'
require 'scout/llm/backends/responses'

class TestInferenceLimit < Test::Unit::TestCase
  def call(id)
    {'id' => id, 'type' => 'function', 'function' => {'name' => 'lookup', 'arguments' => '{}'}}
  end

  def round(*ids)
    {'choices' => [{'message' => {'role' => 'assistant', 'content' => 'checking',
      'reasoning_content' => 'inspect the result', 'tool_calls' => ids.map { |id| call(id) }}}]}
  end

  def final
    {'choices' => [{'message' => {'role' => 'assistant', 'content' => 'done'}}]}
  end

  def options(client, executed, **extra)
    {backend: :glm, client: client, model: 'test-model', return_messages: true,
      persist: false, prompt_strategies: 'none',
      tools: {'lookup' => [proc { executed << 'lookup'; 'tool answer' },
        {name: 'lookup', parameters: {type: 'object'}}]}}.merge(extra)
  end

  def roles(messages)
    messages.map { |m| m[:role].to_s }
  end

  def test_parallel_calls_count_as_one_round_and_saved_checkpoint_resumes
    client = FakeOpenAIChatClient.new(round('one', 'two'), round('three'), final)
    executed = []
    TmpFile.with_file do |file|
      chat = LLM.chat('user: start')
      delta = LLM.ask(chat, options(client, executed, inference_limit: '1', save_file: file))
      assert_equal 1, client.calls.length
      assert_equal 2, executed.length
      assert_equal 2, roles(delta).count('function_call_output')
      assert_equal 'function_call_output', roles(delta).last
      assert Chat.inference_limit_reached?(delta)
      assert_equal Chat::INFERENCE_LIMIT_MESSAGE, Chat.setup(delta).answer
      assert_nil client.calls.first[:inference_limit]
      assert !delta.any? { |m| m[:role].to_s == 'assistant' && m[:content] == Chat::INFERENCE_LIMIT_MESSAGE }

      # Reload the real checkpoint, without adding a user or assistant message.
      saved = LLM.chat(file)
      assert Chat.inference_limit_reached?(saved)
      assert_equal 2, roles(saved).count('function_call_output')
      more = LLM.ask(saved, options(client, executed, inference_limit: 2, save_file: file))
      assert_equal 3, client.calls.length
      assert_equal 3, executed.length, 'old tool calls must not execute again'
      assert_equal 'done', Chat.setup(more).answer
      assert !Chat.inference_limit_reached?(more)
      sent = JSON.parse(client.calls[1][:messages].to_json)
      assert_equal %w[user assistant tool tool], sent.map { |m| m['role'] }
      assert_equal 'inspect the result', sent[1]['reasoning_content']
      assert_equal %w[one two], sent[1]['tool_calls'].map { |c| c['id'] }
      assert_not_include sent.to_json, 'inference_limit_reached'
      assert_equal 'done', LLM.chat(file).answer
    end
  end

  def test_agent_chat_saves_and_resumes_without_a_new_user_turn
    client = FakeOpenAIChatClient.new(round('one'), final)
    executed = []
    TmpFile.with_file do |file|
      agent = LLM.agent
      agent.save_file = file
      agent.user('start')
      answer = agent.chat(options(client, executed, inference_limit: 1, return_messages: false))
      assert_equal Chat::INFERENCE_LIMIT_MESSAGE, answer
      assert Chat.inference_limit_reached?(agent.current_chat)
      assert Chat.inference_limit_reached?(LLM.chat(file))
      assert_equal 1, client.calls.length
      assert_equal 1, executed.length
      answer = agent.chat(options(client, executed, inference_limit: 1, return_messages: false))
      assert_equal 'done', answer
      assert_equal 2, client.calls.length
      assert_equal 1, executed.length
      assert_equal 'done', LLM.chat(file).answer
      assert !Chat.inference_limit_reached?(agent.current_chat)
    end
  end

  def test_decrement_across_recursive_rounds
    client = FakeOpenAIChatClient.new(round('one'), round('two'), final)
    executed = []
    delta = LLM.ask('user: start', options(client, executed, inference_limit: 2))
    assert_equal 2, client.calls.length
    assert_equal 2, executed.length
    assert_equal 2, roles(delta).count('function_call_output')
    assert Chat.inference_limit_reached?(delta)
    client.calls.each { |params| assert !params.key?(:inference_limit) }
  end

  def test_natural_finish_and_unlimited_default
    [nil, 2, 10].each do |limit|
      client = FakeOpenAIChatClient.new(round('one'), final)
      executed = []
      opts = options(client, executed)
      opts[:inference_limit] = limit unless limit.nil?
      delta = LLM.ask('user: start', opts)
      assert_equal 2, client.calls.length
      assert_equal 1, executed.length
      assert_equal 'done', Chat.setup(delta).answer
      assert !Chat.inference_limit_reached?(delta)
    end
  end

  def test_text_return_and_unlogged_checkpoint
    client = FakeOpenAIChatClient.new(round('one'))
    executed = []
    answer = LLM.ask('user: start', options(client, executed, inference_limit: 1,
      return_messages: false, log_response: false))
    assert_equal Chat::INFERENCE_LIMIT_MESSAGE, answer
    assert_equal 1, client.calls.length
    assert_equal 1, executed.length
  end

  def test_chat_directive
    client = FakeOpenAIChatClient.new(round('one'), final)
    executed = []
    delta = LLM.ask("option: inference_limit 1\n\nuser: start", options(client, executed))
    assert_equal 1, client.calls.length
    assert Chat.inference_limit_reached?(delta)
    assert !client.calls.first.key?(:inference_limit)
  end

  def test_invalid_limit_never_queries
    [0, -1, 'bad', 1.5].each do |limit|
      client = FakeOpenAIChatClient.new(final)
      assert_raise(ParameterException) do
        LLM.ask('user: start', options(client, [], inference_limit: limit))
      end
      assert_empty client.calls
    end
  end

  def test_responses_full_replay_and_server_managed_guard
    first = {'id' => 'r1', 'output' => [
      {'type' => 'reasoning', 'id' => 'rs_1', 'summary' => [], 'encrypted_content' => 'one=='},
      {'type' => 'function_call', 'name' => 'lookup', 'arguments' => '{}', 'call_id' => 'one'}]}
    last = {'id' => 'r2', 'output' => [{'type' => 'message', 'content' => [{'type' => 'output_text', 'text' => 'done'}]}]}
    client = FakeResponsesClient.new(first, last)
    executed = []
    opts = options(client, executed, backend: :responses, inference_limit: 1)
    assert_raise(ParameterException) { LLM.ask('user: start', opts.merge(previous_response_id: 'r0')) }
    assert_empty client.calls
    chat = LLM.chat('user: start')
    chat.concat(LLM.ask(chat, opts.merge(previous_response: false)))
    assert Chat.inference_limit_reached?(chat)
    delta = LLM.ask(Chat.print(chat), options(client, executed, backend: :responses,
      inference_limit: 1, previous_response: false))
    assert_equal 'done', Chat.setup(delta).answer
    assert_equal 2, client.calls.length
    assert_equal 1, executed.length
    wire = JSON.parse(client.calls.last[:input].to_json)
    assert_equal %w[user reasoning function_call function_call_output], wire.map { |m| m['type'] || m['role'] }
    assert !client.calls.last.key?(:inference_limit)
  end
end
