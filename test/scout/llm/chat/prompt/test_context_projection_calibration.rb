require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')
require 'scout/llm/chat/prompt'
require 'scout/llm/backends/serialization'

class TestContextProjectionCalibration < Test::Unit::TestCase
  P = Chat::ContextProjection
  OPTIONS = {context_tokens: 131_072, input_target: 95_000, epoch_rounds: 20,
             max_chars: 512, calibration_window: 4, trace: false}.freeze

  # Exercise the real shared serializer without a provider or tool registry.
  class Serializer
    include LLM::Backend::Serialization
    def format_messages(rows)
      rows.map { |m| {role: m[:role], content: m[:content]} }
    end
    def format_tool_output(row)
      {role: row[:role], content: row[:content]}
    end
  end

  def marker(id, pt, **fields)
    {role: :meta, content: Chat.serialize_meta({inference_id: id, pt: pt, model: 'test-model'}.merge(fields))}
  end

  def packet(i, chars = 6000)
    [{role: :function_call, content: {id: i.to_s, name: 'generic', arguments: {}}.to_json},
     {role: :function_call_output, content: {id: i.to_s, content: 'x'*chars}.to_json}]
  end

  def replay(history, **opts)
    P.reconstruct(Serializer.new.serialization_prompt(history, 'scope', {}), **OPTIONS.merge(opts))
  end

  def test_metadata_boundary_and_native_reasoning
    serializer = Serializer.new
    pair = packet('one', 400)
    initial = [{role: :user, content: 'start'}]
    pre = replay(initial)
    pt = pre[:planner].total + 18_000
    state = [[0, {'type'=>'reasoning', 'encrypted_content'=>'opaque'}]]
    encoded = Base64.urlsafe_encode64(['scope', serializer.round_signature(pair), state].to_json, padding: false)
    history = initial + [marker('i1', pt, reasoning_replay: encoded), *pair]
    prepared = serializer.serialization_prompt(history, 'scope', {})
    assert_equal 'meta', prepared[1][:role].to_s
    assert_equal 1, prepared[2][:_round]
    assert_equal 2, prepared[2][:_round_size]
    assert_equal state, prepared[2][:_reasoning]
    result = replay(history)
    obs = result[:calibration].last_observation
    assert_equal pre[:planner].total, obs[:projected_history_est]
    assert_equal 18_000, obs[:residual]
    assert_equal 18_000, result[:policy][:overhead]
    assert_equal 10_000, result[:policy][:safety]
    wire = serializer.serialize_prompt(prepared)
    assert_not_include wire.to_json, 'inference_id'
    assert_not_include wire.to_json, 'reasoning_replay'
    assert_equal state.first.last, wire[1]
  end

  def test_invalid_duplicate_foreign_and_legacy_samples
    history = [{role: :user, content: 'start'}, marker('one', 18_000), *packet(1),
               marker('one', 123_456), *packet(2), marker('bad', 'unknown'), *packet(3),
               marker('legacy', 99_000, projection_sample: 'old/measurement'), *packet(4),
               {role: :meta, content: 'job=Other/ask/job.chat'}, marker('foreign', 100_000), *packet(5),
               {role: :user, content: 'local next'}, marker('two', 22_000), *packet(6)]
    result = replay(history)
    summary = result[:calibration].summary(result[:planner].events.size)
    assert_equal 2, summary[:observations]
    assert_equal [:duplicate, :foreign, :invalid_usage, :legacy_policy], summary[:skipped].select { |_, n| n > 0 }.keys.sort
    assert_equal %w[one two], summary[:selected_inference_ids]
  end

  def test_consecutive_meta_and_terminal_observation
    history = [{role: :user, content: 'start'}]
    size = replay(history)[:planner].total
    history += [marker('empty', size + 12_000), marker('next', size + 14_000)]
    result = replay(history)
    assert_equal 2, result[:calibration].summary(0)[:observations]
    assert_equal [12_000, 14_000], result[:calibration].summary(0)[:selected_residuals]
    assert_equal 13_000, result[:policy][:overhead]
    assert_equal size, result[:planner].total
    assert_equal 0, result[:planner].scheduler[:inference_rounds]
  end

  def test_ambiguous_interleaved_boundary_not_calibrated
    a, b = packet('cross')
    history = [{role: :user, content: 'start'}, marker('one', 15_000), a,
               marker('unaligned', 16_000), b]
    result = replay(history)
    assert_equal 1, result[:calibration].summary(0)[:observations]
    assert_equal 1, result[:calibration].summary(0)[:skipped][:unaligned]
  end

  def test_generation_locality_and_causal_long_reconstruction
    history = [{role: :user, content: 'start'}]
    previous = replay(history)
    last_events = []
    last_view = previous[:planner].finish
    transitions = 0
    110.times do |i|
      old_gen = previous[:planner].events.size
      residual = 16_000 + old_gen * 1200 - i % 4 * 500
      actual = previous[:planner].total + residual
      history += [marker("i#{i}", actual), *packet(i, 6000 + i % 5 * 300)]
      # Reconstruct a fresh copy each time, not an incrementally updated planner.
      reloaded = Marshal.load(Marshal.dump(history))
      current = replay(reloaded)
      planner, cal = current.values_at(:planner, :calibration)
      assert_equal residual, cal.last_observation[:residual]
      assert_equal previous[:planner].total, cal.last_observation[:projected_history_est]
      assert_equal last_events, planner.events.take(last_events.size)
      assert_operator planner.total, :<=, current[:policy][:capacity]
      view = planner.finish
      if old_gen == planner.events.size
        assert_equal last_view, view.take(last_view.size)
      else
        transitions += 1
        assert_equal old_gen, cal.selected(planner.events.size).last[:generation]
      end
      used = cal.selected(planner.events.size)
      assert_operator used.size, :<=, 4
      assert_equal 1, used.map { |s| s[:generation] }.uniq.size
      if cal.last_observation[:generation] == old_gen && old_gen > 0
        assert_equal old_gen, used.last[:generation]
      end
      # A counterfactual later pt may change future planning, not the events
      # that were committed before that measurement was available.
      if i == 80
        alternate = history.dup
        alternate[-3] = marker("i#{i}", actual + 5000)
        changed = replay(alternate)
        assert_equal last_events, changed[:planner].events.take(last_events.size)
        assert_equal residual + 5000, changed[:calibration].last_observation[:residual]
      end
      previous, last_events, last_view = current, planner.events.dup, view
    end
    assert_operator transitions, :>=, 3
    assert_equal 110, previous[:calibration].summary(previous[:planner].events.size)[:observations]
  end

  def test_uncertainty_floor_and_positive_residual_spread
    history = [{role: :user, content: 'start'}]
    [10_000, 10_000, 30_000].each_with_index do |residual, i|
      current = replay(history)
      history += [marker("safety#{i}", current[:planner].total + residual), *packet(i, 200)]
    end
    p = replay(history)[:policy]
    assert_equal 10_000, p[:overhead]
    assert_equal 20_000, p[:safety]
    assert_equal 131_072 - 8192 - 20_000 - 10_000, p[:capacity]
    assert_equal 95_000 - 10_000, p[:operating]
  end

  def test_fixed_mode_and_model_change
    history = [{role: :user, content: 'start'}, marker('one', 19_000), *packet(1),
               marker('two', 24_000, model: 'other-model'), *packet(2)]
    fixed = replay(history, calibration_window: 0)
    assert_equal P.policy(**OPTIONS.merge(calibration_window: 0))[:overhead], fixed[:policy][:overhead]
    assert_equal 0, fixed[:calibration].summary(0)[:observations]
    learned = replay(history)
    assert_equal ['two'], learned[:calibration].summary(0)[:selected_inference_ids]
    assert_equal 1, learned[:calibration].summary(0)[:skipped][:model_transition]
  end

  def test_dispatch_does_not_depend_on_option_tool_registry
    serializer = Serializer.new
    history = [{role: :user, content: 'start'}, marker('one', 18_000), *packet(1),
               marker('two', 21_000), *packet(2), {role: :user, content: 'continue'}]
    rows = serializer.serialization_prompt(history, 'scope', {})
    opts = OPTIONS.transform_keys { |k| "tool_compactation_#{k}".to_sym }
    a = Chat.prepare_prompt(rows, 'context_projection', opts.merge(tools: {ask: [proc {}, {name: 'ask'}]}))
    b = Chat.prepare_prompt(rows, 'context_projection', opts.merge(tools: {ask: [proc {}, {name: 'ask'}],
                                                                        lookup: [Object.new, {name: 'lookup'}]}))
    assert_equal a, b
    assert_equal serializer.serialize_prompt(a), serializer.serialize_prompt(b)
    assert_not_include serializer.serialize_prompt(a).to_json, 'inference_id'
  end
end
