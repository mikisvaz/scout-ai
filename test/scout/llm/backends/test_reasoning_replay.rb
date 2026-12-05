require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')
require 'scout/llm/backends/responses'
require 'scout/llm/backends/glm'
require 'scout/llm/backends/openwebui'
require 'scout/llm/backends/vllm'
require 'scout/llm/backends/ollama'
require 'scout/llm/backends/anthropic'

class TestReasoningReplay < Test::Unit::TestCase
  TRACE = "first line\nuser: a=\"b\" \\ second line".freeze

  def chat_response(fields)
    {'choices' => [{'message' => {'role' => 'assistant'}.merge(fields)}]}
  end

  def tool(id)
    {'id' => id, 'type' => 'function', 'function' => {'name' => 'lookup', 'arguments' => '{}'}}
  end

  def tool_options(client)
    { client: client, model: 'test-model', return_messages: true, persist: false,
      tools: { 'lookup' => [proc { 'tool answer' }, {name: 'lookup', parameters: {type: 'object'}}] } }
  end

  def test_glm_recursion_and_persisted_chat
    initial = chat_response('tool_calls' => [tool('one'), tool('two')], 'content' => 'checking', 'reasoning_content' => TRACE)
    final = chat_response('content' => 'done', 'reasoning_content' => 'finish')
    client = FakeOpenAIChatClient.new(initial, final)
    options = tool_options(client)
    reply = LLM.ask('user: start', options.merge(backend: :glm))
    sent = JSON.parse(client.calls.last[:messages].to_json)
    assert_equal %w[user assistant tool tool], sent.map { |m| m['role'] }
    assert_equal TRACE, sent[1]['reasoning_content']
    assert_equal 'checking', sent[1]['content']
    assert_equal %w[one two], sent[1]['tool_calls'].map { |c| c['id'] }

    transcript = Chat.print(reply + [{role: 'user', content: 'next'}])
    LLM.ask(transcript, options.merge(backend: :glm))
    next_turn = JSON.parse(client.calls.last[:messages].to_json)
    assert_equal [TRACE, 'finish'], next_turn.filter_map { |m| m['reasoning_content'] }
    assert_not_include next_turn.to_json, '_round'
    assert_not_include next_turn.to_json, 'reasoning_replay'

    LLM.ask(transcript, options.merge(backend: :glm, model: 'another-model'))
    assert_not_include client.calls.last[:messages].to_json, 'reasoning_content'
    LLM.ask(transcript.sub('checking', 'edited answer'), options.merge(backend: :glm))
    edited = JSON.parse(client.calls.last[:messages].to_json)
    assert_equal ['finish'], edited.filter_map { |m| m['reasoning_content'] }

    LLM.ask(transcript, options.merge(backend: :openai))
    assert_not_include client.calls.last[:messages].to_json, 'reasoning_content'
  end

  def test_chat_compatible_fields_are_returned_losslessly
    details = [{'type' => 'reasoning.encrypted', 'data' => 'opaque=='}]
    [LLM::OpenAI, LLM::OpenWebUI].each do |backend|
      state = backend.capture_reasoning(chat_response('reasoning_details' => details))
      answer = backend.serialize_round([{role: 'assistant', content: 'answer'}], state).first
      assert_equal details, answer['reasoning_details']
    end
    assert_nil LLM::OpenAI.capture_reasoning(chat_response('content' => 'answer'))
  end

  def test_responses_interleaved_items_and_encrypted_only_state
    encrypted = {'type' => 'reasoning', 'id' => 'rs_1', 'summary' => [], 'encrypted_content' => 'one=='}
    second = encrypted.merge('id' => 'rs_2', 'encrypted_content' => 'two==')
    answer = {'type' => 'message', 'content' => [{'type' => 'output_text', 'text' => 'checking'}]}
    call = {'type' => 'function_call', 'name' => 'lookup', 'arguments' => '{}', 'call_id' => 'call_1'}
    first = {'output' => [encrypted, answer, second, call], 'id' => 'resp_first'}
    final = {'output' => [answer], 'id' => 'resp_last'}
    client = FakeResponsesClient.new(first, final)
    LLM::Responses.ask('user: start', tool_options(client).merge(previous_response: false, include: ['other'], log_response: false))
    params = client.calls.last
    wire = JSON.parse(params[:input].to_json)
    assert_equal ['other', 'reasoning.encrypted_content'], params[:include]
    assert_equal [encrypted, second], wire.select { |i| i['type'] == 'reasoning' }
    assert_equal %w[user reasoning assistant reasoning function_call function_call_output], wire.map { |m| m['type'] || m['role'] }
  end

  def test_anthropic_signed_and_redacted_blocks_with_tool_results
    signed = {'type' => 'thinking', 'thinking' => '', 'signature' => 'opaque=='}
    redacted = {'type' => 'redacted_thinking', 'data' => 'cipher=='}
    answer = {'type' => 'text', 'text' => 'checking'}
    call = {'type' => 'tool_use', 'id' => 'one', 'name' => 'lookup', 'input' => {}}
    first = {'content' => [signed, answer, redacted, call, call.merge('id' => 'two')]}
    client = FakeAnthropicClient.new(first, {'content' => [answer]})
    LLM::Anthropic.ask('user: start', tool_options(client))
    assistant, results = JSON.parse(client.calls.last[:messages].to_json).last(2)
    assert_equal first['content'].map { |b| b['type'] }, assistant['content'].map { |b| b['type'] }
    assert_equal [signed, redacted], assistant['content'].values_at(0, 2)
    assert_equal ['tool answer', 'tool answer'], results['content'].map { |r| r['content'] }
  end

  def test_epoch_removes_reasoning_with_its_tool_pair
    backend = LLM::GLM
    messages = 18.times.flat_map do |i|
      pair = [{role: 'function_call', content: {id: i.to_s, name: 'lookup', arguments: {}}.to_json},
       {role: 'function_call_output', content: {id: i.to_s, content: 'x' * 1400}.to_json}]
      packet = ['scope', backend.round_signature(pair), {'reasoning_content' => TRACE}]
      encoded = Base64.urlsafe_encode64(packet.to_json, padding: false)
      [{role: 'meta', content: Chat.serialize_meta(reasoning_replay: encoded)}, *pair]
    end
    projection = backend.serialization_prompt(messages, 'scope', {})
    compact = Chat.epoch_tool_compactation(projection, context_tokens: 8000, output_reserve: 1000, initial_tool_tokens: 1500)
    wire = JSON.parse(backend.serialize_prompt(compact).to_json)
    calls = wire.select { |m| m['tool_calls'] }
    assert_operator calls.size, :<, 18
    assert_operator calls.size, :>, 0
    assert_equal calls.size, wire.count { |m| m['reasoning_content'] == TRACE }
    assert_not_include wire.to_json, '_round'
    assert_not_include wire.to_json, 'reasoning_replay'
  end

  def test_native_ollama_and_local_template
    require 'scout/llm/backends/huggingface'
    answer = {'role' => 'assistant', 'content' => 'ok', 'thinking' => TRACE}
    client = FakeOllamaClient.new([{'message' => answer}], [{'message' => answer}])
    reply = LLM::OLlama.ask('user: start', tool_options(client))
    LLM::OLlama.ask(Chat.print(reply + [{role: 'user', content: 'next'}]), tool_options(client))
    sent = JSON.parse(client.calls.last[:messages].to_json)
    assert_equal TRACE, sent.first['thinking']
    assert_equal 'ok', sent.first['content']

    backend = LLM::Huggingface
    state = backend.capture_reasoning({'message' => answer})
    assert_equal TRACE, backend.serialize_round([{role: 'assistant', content: 'ok'}], state).first['thinking']
  end

  def test_bedrock_native_tool_call_and_later_bout
    require 'scout/llm/backends/bedrock'
    thinking = {'type' => 'thinking', 'thinking' => TRACE, 'signature' => 'opaque'}
    call = {'type' => 'tool_use', 'id' => 'one', 'name' => 'lookup', 'input' => {}}
    answer = {'type' => 'text', 'text' => 'ok'}
    client = FakeBedrockClient.new({'content' => [thinking, call]}, {'content' => [thinking, answer]})
    options = tool_options(client).merge(model: 'anthropic.claude-test', model_thinking: {type: 'enabled', budget_tokens: 1024})
    reply = LLM.ask('user: start', options.merge(backend: :bedrock))
    assert_equal thinking, client.calls.last[:body]['messages'][-2]['content'].first
    assert_equal 'tool answer', client.calls.last[:body]['messages'].last['content'].first['content']
    LLM.ask(Chat.print(reply + [{role: 'user', content: 'next'}]), options.merge(backend: :bedrock))
    assert_equal thinking, client.calls.last[:body]['messages'][-2]['content'].first
  end

  def test_server_managed_responses_chain
    reasoning = {'type' => 'reasoning', 'id' => 'rs_1', 'summary' => []}
    call = {'type' => 'function_call', 'name' => 'lookup', 'arguments' => '{}', 'call_id' => 'one'}
    answer = {'type' => 'message', 'content' => [{'type' => 'output_text', 'text' => 'ok'}]}
    client = FakeResponsesClient.new({'id' => 'r1', 'output' => [reasoning, call]}, {'id' => 'r2', 'output' => [answer]})
    reply = LLM::Responses.ask('user: next', tool_options(client).merge(previous_response_id: 'r0'))
    assert_equal 'r1', client.calls.last[:previous_response_id]
    assert_equal ['function_call_output'], client.calls.last[:input].map { |i| i['type'] }
    assert_equal 'r2', reply.last[:content]
  end

  def test_orphan_and_legacy_glm
    item = {'type' => 'reasoning', 'encrypted_content' => 'cipher', 'summary' => []}
    client = FakeResponsesClient.new({'output' => [item]})
    opts = tool_options(client).merge(previous_response: false)
    reply = LLM::Responses.ask('user: start', opts)
    LLM::Responses.ask(Chat.print(reply + [{role: 'user', content: 'continue'}]), tool_options(client))
    assert_equal item, client.calls.last[:input].first

    messages = [{role: 'meta', content: 'model=glm-4.7 reas=old trace'}, {role: 'assistant', content: 'answer'}]
    projection = LLM::GLM.serialization_prompt(messages, 'scope', {model: 'glm-4.7'})
    assert_equal 'old trace', LLM::GLM.serialize_prompt(projection).first['reasoning_content']
  end
end
