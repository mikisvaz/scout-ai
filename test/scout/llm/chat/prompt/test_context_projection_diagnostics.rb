require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')
require 'scout/llm/chat/prompt'

class TestContextProjectionDiagnostics < Test::Unit::TestCase
  P = Chat::ContextProjection
  D = P::Diagnostics

  def test_prefix_comparison
    a = {role: 'system', content: 'stable'}
    b = {role: 'assistant', content: 'answer', reasoning_content: 'old'}
    c = {role: 'user', content: 'next'}
    previous = D.snapshot([a,b])
    appended = D.compare(previous, D.snapshot([a,b,c]))
    assert_equal 'append', appended[:change]
    assert_equal 2, appended[:common_messages]
    changed = D.compare(previous, D.snapshot([a,b.merge(reasoning_content: 'new'),c]))
    assert_equal 'rewrite', changed[:change]
    assert_equal 1, changed[:first_changed_index]
    assert_equal ['reasoning_content'], changed[:changed_fields]
    assert_equal a.to_json.bytesize, changed[:common_message_json_bytes]
    assert_equal 'truncate', D.compare(previous, D.snapshot([a]))[:change]
    assert(D.compare(D.snapshot({input: [a], instructions: 'x'}),
                     D.snapshot({input: [a], instructions: 'y'}))[:envelope_changed])
  end

  def test_projected_prefix_and_retrospective_usage
    rows = [{role: :user, content: 'test'}]
    old_env = ENV['SCOUT_CONTEXT_PROJECTION_DIAGNOSTICS']
    ENV['SCOUT_CONTEXT_PROJECTION_DIAGNOSTICS'] = '1'
    prior = Log.method(:medium)
    logs = []
    Log.define_singleton_method(:medium) { |s| logs << s.to_s }
    key = "test-diagnostics-#{object_id}"
    plan = {events: [{kind: 'settle', at_round: 1}]}
    D.observe(key, rows, plan)
    observation = {inference_id: 'test-1', prompt_tokens: 110, cached_tokens: 80,
                   completion_tokens: 10, input_est: 100, configured_context: 1000,
                   output_reserve: 100, input_ceiling: 800, calibration_eligible: true}
    D.observe(key, rows, plan, observation)
    prefix = JSON.parse(logs.find_all { |s| s.include?('Context projection prefix: ') }.last.split('Context projection prefix: ', 2).last)
    assert_equal 'projected_history', prefix['stage']
    assert_nil prefix['tools_changed']
    assert_nil prefix['serialized']
    assert_equal 0, prefix['new_events_count']
    assert_equal 1, prefix['common_events']
    usage = JSON.parse(logs.last.split('Context projection usage: ', 2).last)
    assert_equal 'retrospective', usage['stage']
    assert_equal 30, usage['uncached_tokens']
    assert_equal(-10, usage['estimate_error'])
    assert_equal 'test-1', usage['inference_id']
    D.observe(key, rows, plan, observation)
    assert_equal 1, logs.count { |s| s.include?('Context projection usage: ') }
    assert_not_include logs.join, '"content":"test"'
  ensure
    ENV['SCOUT_CONTEXT_PROJECTION_DIAGNOSTICS'] = old_env
    Log.define_singleton_method(:medium, prior) if prior
  end

  def test_projection_is_unchanged_and_preview_is_observable
    rows = (1..30).flat_map do |i|
      [{role: :function_call, content: {id: i.to_s, name: 'test', arguments: {}}.to_json},
       {role: :function_call_output, content: {id: i.to_s, content: 'x'*3400}.to_json}]
    end
    options = {context_tokens: 8192}
    old_env = ENV['SCOUT_CONTEXT_PROJECTION_DIAGNOSTICS']
    ENV['SCOUT_CONTEXT_PROJECTION_DIAGNOSTICS'] = '0'
    baseline = P.project(rows, **options)
    ENV['SCOUT_CONTEXT_PROJECTION_DIAGNOSTICS'] = '1'
    assert_equal baseline, P.project(rows, **options)
    replay = P.reconstruct(rows, **options)
    assert_operator replay[:planner].reviews, :>, 0
    assert_operator replay[:groups].sum(&:cost) - replay[:planner].total, :>, 0
    big = [{role: :function_call, content: {id: 'big', name: 'test', arguments: {}}.to_json},
           {role: :function_call_output, content: {id: 'big', content: 'x'*90000}.to_json}]
    replay = P.reconstruct(big, **options)
    assert(replay[:planner].events.any? { |event| event[:kind] == 'preview' && event[:reclaimed] > 0 })
  ensure
    ENV['SCOUT_CONTEXT_PROJECTION_DIAGNOSTICS'] = old_env
  end
end
