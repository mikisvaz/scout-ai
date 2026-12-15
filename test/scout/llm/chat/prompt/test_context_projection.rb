require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')
require 'scout/llm/chat/prompt'

class TestContextProjection < Test::Unit::TestCase
  P = Chat::ContextProjection
  def pair(i, body = 'a' * 3400)
    call = {name: 'arbitrary_operation', arguments: {intent: "action #{i}"}, id: i.to_s}
    output = {id: i.to_s, content: body}
    [{role: :function_call, content: call.to_json}, {role: :function_call_output, content: output.to_json}]
  end

  def project(messages, **options)
    Chat.context_projection(messages, **{context_tokens: 32_768, receipt_mode: 'legacy',
                                         receipt_retirement: false}.merge(options))
  end

  def test_dispatch_and_isolation
    messages = [*pair(1), {role: :assistant, content: 'answer'}]
    canonical = Marshal.dump(messages)
    assert_equal messages, Chat.prepare_prompt(messages, [:context_projection], {tool_compactation_context_tokens: 32768})
    assert_equal canonical, Marshal.dump(messages)
    assert_raise(ArgumentError) { Chat.prepare_prompt(messages, 'context_projection', {tool_compactation_context_tokens: 0}) }
  end

  def test_receipts_recency_replay_and_monotonicity
    messages = []
    previous = []
    90.times do |i|
      body = {id: i == 22 ? 'C-002' : "R-#{i}", revision: 2, changed: true, text: 'z'*3400}.to_json
      messages.concat(pair(i,body))
      view = project(messages)
      assert_equal messages.last(12), view.last(12) if i >= 6
      checkpoint = view.select { |m| m[:compacted] }
      assert_equal previous, checkpoint.take(previous.size)
      previous = checkpoint
    end
    assert(previous.any? { |m| m[:content].include?('"id":"C-002","revision":2') })
    assert_equal 1, project(messages).count { |m| m == P::NOTICE }
  end

  def test_opaque_latest_packet_and_parallel_calls
    a,b = pair(1)
    c,d = pair(2)
    raw = [a,c,d,b].map { |m| m.merge(_round: 3) }
    raw[0] = raw.first.merge(_round_size: 4, _reasoning: [[0,{'type'=>'thinking','signature'=>'signature'}]])
    assert_equal [4], P.rounds(raw).map { |r| r.raw.size }
    view = project((3..44).flat_map { |i| pair(i) } + raw)
    assert_equal raw, view.last(4)
    warnings = []
    old = Log.method(:warn)
    Log.define_singleton_method(:warn) { |s| warnings << s.to_s }
    begin
      overflow = project(raw, context_tokens: 1024)
      assert_equal raw, overflow
      assert(warnings.any? { |s| s.include?('Context projection needs') })
    ensure
      Log.define_singleton_method(:warn, old) if old
    end
  end

  def test_reasoning_is_separate_from_visible_text
    msgs = (1..18).map { |i| {role: 'assistant', content: "answer #{i}", reasoning_content: 'x'*5000} }
    view = project(msgs, reasoning_tokens: 0, context_tokens: 8192, recent_rounds: 1)
    assert_equal msgs.map { |m| m[:content] }, view.reject { |m| m == P::NOTICE }.map { |m| m[:content] }
    assert_equal msgs.last, view.last
    assert(view.any? { |m| m[:role]=='assistant' && !m.key?(:reasoning_content) })
  end

  def test_emergency_preview_and_unmatched_calls
    a,b = pair('giant','L' + 'x'*90000 + 'R')
    view = project([a,b], context_tokens: 4096)
    assert_equal a, view.first
    assert_include view.last[:content], '[Output excerpt]'
    assert_equal 'R', JSON.parse(view.last[:content])['content'][-1]
    dangling = {role: :function_call, content: '{"id":"pending"}'}
    assert_equal dangling, project((1..45).flat_map { |i| pair(i) }+[dangling]).last
  end

  def test_scaling
    [4096,8192,32768,65536,100000,200000,262144,400000,1000000].each do |window|
      p = P.policy(context_tokens: window)
      assert_equal window, p.values_at(:capacity,:reserve,:overhead,:safety).sum
      assert_operator p[:recent_tokens], :<, p[:recover]
      assert_operator p[:recover], :<, p[:trigger]
      assert_operator p[:trigger], :<, p[:capacity]
    end
  end
  def test_retrospective_usage_through_glm_and_saved_chat
    require 'scout/llm/backends/glm'
    reply = {'choices' => [{'message' => {'role' => 'assistant', 'content' => 'answer'}}],
             'usage' => {'prompt_tokens' => 1300, 'completion_tokens' => 3}}
    client = FakeOpenAIChatClient.new(reply, reply)
    options = {backend: :glm, model: 'test-model', client: client, return_messages: true,
               persist: false, prompt_strategies: 'context_projection', tool_compactation_context_tokens: 8192}
    history = LLM.ask('user: start', options.dup)
    sample = history.find { |m| m[:role].to_s == 'meta' }
    assert_not_nil sample
    assert_equal 1300, Chat.parse_meta(sample[:content])[:pt]
    assert_not_include sample[:content], 'projection_sample='
    transcript = Chat.print([{role: :user, content: 'start'}] + history + [{role: :user, content: 'next'}])
    events = []
    prior = Log.method(:medium)
    begin
      Log.define_singleton_method(:medium) { |s| events << s.to_s }
      LLM.ask(transcript, options.dup)
    ensure
      Log.define_singleton_method(:medium, prior)
    end
    assert(events.any? { |s| s.include?('Context projection:') && s.include?('samples=1') })
    assert_not_include client.calls.last[:messages].to_json, 'projection_sample'
    assert_not_include client.calls.last[:messages].to_json, 'inference_id'
    assert_equal %w[user assistant user], client.calls.last[:messages].map { |m| (m[:role] || m['role']).to_s }
  end

  def test_calibration_through_tool_recursion_and_resumption
    require 'scout/llm/backends/glm'
    call = {'id'=>'lookup-1', 'type'=>'function', 'function'=>{'name'=>'lookup', 'arguments'=>'{}'}}
    tool_reply = {'choices'=>[{'message'=>{'role'=>'assistant', 'tool_calls'=>[call],
                                          'reasoning_content'=>'checking'}}],
                  'usage'=>{'prompt_tokens'=>1800, 'completion_tokens'=>30}}
    reply = {'choices'=>[{'message'=>{'role'=>'assistant', 'content'=>'answer'}}],
             'usage'=>{'prompt_tokens'=>2000, 'completion_tokens'=>3}}
    client = FakeOpenAIChatClient.new(tool_reply, reply, reply)
    options = {backend: :glm, model: 'test-model', client: client, return_messages: true,
               persist: false, prompt_strategies: 'context_projection', tool_compactation_context_tokens: 32_768}
    tools = lambda { { 'lookup' => [proc { 'tool answer' }, {name: 'lookup', parameters: {type: 'object'}}] } }
    logs = []
    old_env = ENV['SCOUT_CONTEXT_PROJECTION_DIAGNOSTICS']
    ENV['SCOUT_CONTEXT_PROJECTION_DIAGNOSTICS'] = '1'
    prior = Log.method(:medium)
    Log.define_singleton_method(:medium) { |s| logs << s.to_s }
    first = LLM.ask('user: start', options.merge(tools: tools.call))
    transcript = Chat.print([{role: :user, content: 'start'}] + first + [{role: :user, content: 'continue'}])
    LLM.ask(transcript, options.merge(tools: tools.call))
    plans = logs.filter_map do |line|
      JSON.parse(line.split('Context projection plan: ', 2).last) if line.include?('Context projection plan: ')
    end
    assert_equal [0, 1, 2], plans.map { |plan| plan['calibration']['observations'] }
    assert_equal [0, 1, 2], plans.map { |plan| plan['samples'] }
    assert_not_include client.calls.last[:messages].to_json, 'projection_sample'
    assert_not_include client.calls.last[:messages].to_json, 'inference_id'
  ensure
    ENV['SCOUT_CONTEXT_PROJECTION_DIAGNOSTICS'] = old_env
    Log.define_singleton_method(:medium, prior) if prior
  end

  def test_meta_groups_interleaved_parallel_calls_without_native_reasoning
    a,b = pair(1)
    c,d = pair(2)
    raw = [{role: :meta, content: 'pt=1400'},a,b,c,d]
    assert_equal [5], P.rounds(raw).map { |r| r.raw.size }
    assert_equal [4], P.rounds(raw.drop(1), P.ownership(raw)).map { |r| r.raw.size }
  end

  def test_independent_textual_replay_after_tool_settlement
    a,b = pair('h', {id: 'H-001', revision: 2, evidence: 'z'*3400}.to_json)
    rows = [a.merge(_round: 3, _round_size: 2, _reasoning: {'reasoning_content'=>'audit'}),
            b.merge(_round: 3)]
    result = P.shorten(P.rounds(rows).first, true, 256)
    assert_equal rows.first, result.first
    assert_equal 3, result.last[:_round]
    receipt = JSON.parse(result.last[:content])['content']
    assert_include receipt, '"id":"H-001","revision":2'
  end

  def test_large_result_preserves_recent_calls_and_signed_active_packet_is_exact
    history = (1..4).flat_map { |i| pair(i, 'x'*500) }
    output = project(history + pair('giant', 'x'*80000), context_tokens: 8192)
    assert_equal history, output.take(history.size)
    assert_include output.last[:content], '[Output excerpt]'
    opaque = pair('active', 'z'*400).map { |m| m.merge(_round: 8) }
    opaque.first.merge!(_reasoning: [[0, {'type'=>'redacted_thinking','data'=>'signed'}]], _round_size: 2)
    view = project((1..70).flat_map { |i| pair(i) } + opaque)
    assert_equal opaque, view.last(2)
  end

  def test_receipt_reports_failed_action_and_job
    a,b = pair('failure', {exception: 'stale revision', debug: 'x'*5000}.to_json)
    envelope = JSON.parse(b[:content]).merge('step' => '/jobs/42')
    receipt = P.receipt(JSON.parse(a[:content]), envelope, 256)
    assert_include receipt[:content], 'stale revision'
    assert_include receipt[:content], '/jobs/42'
    assert_equal :user, receipt[:role]
  end

end
