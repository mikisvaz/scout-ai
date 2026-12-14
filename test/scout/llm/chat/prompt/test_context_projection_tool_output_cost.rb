require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')
require 'scout/llm/chat/prompt/context_projection'

class TestContextProjectionToolOutputCost < Test::Unit::TestCase
  P = Chat::ContextProjection

  def output(body, **fields)
    {role: :function_call_output,
     content: {name: 'generic_tool', id: 'call-1', content: body}.merge(fields).to_json}
  end

  def call
    {role: :function_call,
     content: {name: 'generic_tool', id: 'call-1', arguments: {}}.to_json}
  end

  def child_meta
    Array.new(625) { |i| {pt: 80_000, ct: 1000, inference_id: "child-#{i}", reasoning: 'r' * 1900} }
  end

  def planner(rows)
    policy = P.compute_policy(context_tokens: 130_000, trace: false, calibration_window: 0)
    result = P::Planner.new(policy)
    P.rounds(rows).each { |round| result.append(round) }
    [result, policy]
  end

  def test_outer_metadata_does_not_change_cost_or_categories
    plain = output('Scientific handoff')
    decorated = output('Scientific handoff', meta: child_meta, step: '/jobs/child',
                       start_timestamp: 'start', timestamp: 'end', stack: ['internal trace'])
    assert_operator decorated[:content].bytesize, :>, 1_000_000
    assert_equal P.message_size(plain), P.message_size(decorated)
    assert_equal P::Diagnostics.breakdown([plain]), P::Diagnostics.breakdown([decorated])
    assert_equal P.message_size(decorated), P.message_size(decorated.transform_keys(&:to_s))
    assert_equal P.message_size(decorated), P.message_size(decorated.merge(content: JSON.parse(decorated[:content])))
  end

  def test_model_facing_result_and_protocol_fields_are_counted
    plain = output('Scientific handoff')
    large = output(JSON.generate(meta: 'm' * 100_000), meta: child_meta)
    assert_operator P.message_size(large) - P.message_size(plain), :>, 28_000
    assert_operator P.message_size(output('Scientific handoff', name: 'n' * 3500)), :>, P.message_size(plain) + 900
    assert_operator P.message_size(output('Scientific handoff', id: 'i' * 3500)), :>, P.message_size(plain) + 900
  end

  def test_reasoning_replay_and_non_output_messages_are_unchanged
    plain = output('Scientific handoff')
    replay = plain.merge(_reasoning: {reasoning_content: 'r' * 3500})
    assert_operator P.message_size(replay) - P.message_size(plain), :>, 900
    assert_equal 0, P.message_size(role: :meta, content: 'r' * 3500)
    assistant = {role: :assistant, content: plain[:content]}
    decorated = assistant.merge(content: output('Scientific handoff', meta: child_meta)[:content])
    assert_operator P.message_size(decorated) - P.message_size(assistant), :>, 300_000
  end

  def test_unrecognized_envelope_is_counted_conservatively
    malformed = {role: :function_call_output, content: '{' + 'x' * 3500}
    no_body = {role: :function_call_output, content: JSON.generate(id: 'call-1', meta: 'x' * 3500)}
    unidentified = {role: :function_call_output, content: JSON.generate(content: 'small', meta: 'x' * 3500)}
    [malformed, no_body, unidentified].each { |row| assert_operator P.message_size(row), :>, 1000 }
  end

  def test_long_delegation_does_not_trigger_false_capacity_pressure
    prefix = [{role: :user, content: 'a' * 200_000}, call]
    plain = prefix + [output('Scientific handoff ' * 200)]
    decorated = prefix + [output('Scientific handoff ' * 200, meta: child_meta)]
    original = Marshal.dump(decorated)
    baseline, = planner(plain)
    result, policy = planner(decorated)
    assert_operator result.total, :<, policy[:capacity]
    assert_equal baseline.total, result.total
    assert_equal baseline.events, result.events
    assert_empty result.events
    assert_equal decorated, result.finish
    assert_equal Marshal.dump(decorated), original
    assert_equal P.size(result.finish), result.total
    replay, = planner(decorated)
    assert_equal result.events, replay.events
    assert_equal result.finish, replay.finish
  end

  def test_genuine_large_active_output_is_still_previewed
    rows = [{role: :user, content: 'investigate'}, call,
            output('x' * 450_000, meta: child_meta)]
    original = Marshal.dump(rows)
    result, policy = planner(rows)
    assert result.events.any? { |event| event[:kind] == 'preview' }
    assert_operator result.total, :<, policy[:capacity]
    assert_equal P.size(result.finish), result.total
    assert_equal original, Marshal.dump(rows)
    assert_equal child_meta.map { |m| m.transform_keys(&:to_s) }, JSON.parse(result.finish.last[:content])['meta']
  end
end
