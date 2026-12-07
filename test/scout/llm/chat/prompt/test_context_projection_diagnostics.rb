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

  def test_request_events_usage_and_schema_changes
    rows = [{role: :user, content: 'test'}]
    old_env = ENV['SCOUT_CONTEXT_PROJECTION_DIAGNOSTICS']
    ENV['SCOUT_CONTEXT_PROJECTION_DIAGNOSTICS'] = '1'
    prior = Log.method(:medium)
    logs = []
    Log.define_singleton_method(:medium) { |s| logs << s.to_s }
    key = "test-diagnostics-#{object_id}"
    events = [{kind: 'settle', at_round: 1}]
    trace = D.request('scope', key, rows, rows, {a: 1}, {input_est: 100, events: events})
    D.usage(trace, {'pt'=>110, 'cct'=>80}, {'usage'=>{}}, calibration_eligible: true)
    trace = D.request('scope', key, rows, rows, {a: 2}, {input_est: 100, events: events})
    prefix = JSON.parse(logs.last.split('Context projection prefix: ', 2).last)
    assert_equal true, prefix['tools_changed']
    assert_equal 0, prefix['new_events_count']
    assert_equal 1, prefix['common_events']
    assert_equal 80, prefix['previous_cached_tokens']
    D.usage(trace, {'pt'=>115, 'cct'=>20}, {'usage'=>{}})
    usage = JSON.parse(logs.last.split('Context projection usage: ', 2).last)
    assert_equal(-60, usage['cached_delta'])
    assert_equal 95, usage['uncached_tokens']
    assert_equal(-15, usage['estimate_error'])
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
    feedback = P::Feedback.new('scope', rows, rows, {}, options)
    assert_equal baseline, P.project(rows, feedback: feedback, **options)
    assert_operator feedback.diagnostics_plan[:rewrites], :>, 0
    assert_operator feedback.diagnostics_plan[:net_reclaimed_est], :>, 0
    big = [{role: :function_call, content: {id: 'big', name: 'test', arguments: {}}.to_json},
           {role: :function_call_output, content: {id: 'big', content: 'x'*90000}.to_json}]
    feedback = P::Feedback.new('scope', big, big, {}, options)
    P.project(big, feedback: feedback, **options)
    assert_operator feedback.diagnostics_plan[:previews], :>, 0
    assert(feedback.diagnostics_plan[:events].any? { |event| event[:kind] == 'preview' && event[:reclaimed] > 0 })
  ensure
    ENV['SCOUT_CONTEXT_PROJECTION_DIAGNOSTICS'] = old_env
  end
end
