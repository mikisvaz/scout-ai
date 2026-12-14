require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')
require 'scout/llm/chat/prompt'

class TestContextProjectionCalibrationRecovery < Test::Unit::TestCase
  P = Chat::ContextProjection
  OPTIONS = {context_tokens: 130_000, epoch_rounds: 20, calibration_window: 4, trace: false}.freeze

  def setup
    # Keep the synthetic policy independent of endpoint and global settings.
    @saved_env = P::ENV_PARAMETERS.values.to_h { |key| [key, ENV.delete(key)] }
    @setting = Chat::ToolCompaction.method(:setting)
    Chat::ToolCompaction.define_singleton_method(:setting) { |_key, fallback| fallback }
  end

  def teardown
    Chat::ToolCompaction.define_singleton_method(:setting, @setting)
    @saved_env.each { |key, value| ENV[key] = value }
  end

  def replay(history, **opts)
    P.reconstruct(history, **OPTIONS.merge(opts))
  end

  def initial_history
    [{role: :user, content: 'investigate'}]
  end

  def append_observation(history, previous, id, residual, chars: 100)
    history << {role: :meta, content: Chat.serialize_meta(inference_id: id,
      pt: previous[:planner].total + residual, model: 'test-model')}
    history << {role: :function_call, content: {id: id, name: 'generic', arguments: {}}.to_json}
    history << {role: :function_call_output, content: {id: id, content: 'x' * chars}.to_json}
  end

  def test_invalid_learned_capacity_keeps_last_valid_policy_and_recovers
    history = initial_history
    base = replay(history)
    append_observation(history, base, 'normal', 18_000)
    normal = replay(history)
    assert_equal 18_000, normal[:policy][:overhead]
    append_observation(history, normal, 'outlier', 180_000)
    rejected = replay(history)
    assert_equal normal[:policy], rejected[:policy]
    cal = rejected[:calibration]
    assert_equal false, cal.last_observation[:adjustment_accepted]
    assert_equal 180_000, cal.last_observation[:residual]
    assert_equal 'outlier', cal.current_rejection[:inference_id]
    assert_equal 1, cal.summary(0)[:rejected_adjustments]
    assert_equal normal[:policy][:capacity], cal.current_rejection.dig(:retained, :capacity)
    assert_equal [18_000, 180_000], cal.current_rejection[:selected_residuals]
    assert_equal normal[:policy][:capacity], rejected[:planner].scheduler[:history_headroom] + rejected[:planner].total
    # The outlier remains in the rolling sample window. Once it expires,
    # learning resumes, rather than permanently disabling calibration.
    current = rejected
    4.times do |i|
      append_observation(history, current, "recovery-#{i}", 20_000)
      current = replay(history)
      assert_equal normal[:policy], current[:policy] if i < 3
    end
    assert_equal 20_000, current[:policy][:overhead]
    assert_equal true, current[:calibration].last_observation[:adjustment_accepted]
    assert_nil current[:calibration].current_rejection
    summary = current[:calibration].summary(current[:planner].events.size)
    assert_equal 6, summary[:observations]
    assert_equal 4, summary[:rejected_adjustments]
    assert_equal false, summary[:adjustment_pending]
    assert_equal 'recovery-2', summary.dig(:last_rejected_adjustment, :inference_id)
    assert_equal %w[recovery-0 recovery-1 recovery-2 recovery-3], summary[:selected_inference_ids]
  end

  def test_exact_zero_capacity_on_first_measurement_is_rejected
    history = initial_history
    base = replay(history)
    residual = base[:policy][:input_ceiling]
    append_observation(history, base, 'zero', residual)
    current = replay(history)
    assert_equal base[:policy], current[:policy]
    assert_equal false, current[:calibration].last_observation[:adjustment_accepted]
    assert_equal residual, current[:calibration].current_rejection.dig(:proposed, :overhead)
    assert_equal history.reject { |row| row[:role] == :meta }, current[:planner].finish
  end

  def test_fixed_overhead_can_reject_infeasible_learned_uncertainty
    history = initial_history
    opts = {request_overhead_tokens: 17_000}
    base = replay(history, **opts)
    append_observation(history, base, 'spike', 180_000)
    result = replay(history, **opts)
    assert_equal base[:policy], result[:policy]
    assert_equal 17_000, result[:calibration].current_rejection.dig(:proposed, :overhead)
    assert_equal 163_000, result[:calibration].current_rejection.dig(:proposed, :safety)
  end

  def test_adaptive_hard_input_target_is_respected
    opts = {context_tokens: 32_768, epoch_rounds: 0, input_target: 12_000}
    history = initial_history
    base = replay(history, **opts)
    append_observation(history, base, 'spike', 15_000)
    result = replay(history, **opts)
    assert_equal base[:policy], result[:policy]
    assert_equal false, result[:calibration].last_observation[:adjustment_accepted]
  end

  def test_explicit_working_set_budgets_are_clamped_and_restored
    opts = {recent_tokens: 60_000, reasoning_tokens: 55_000}
    history = initial_history
    base = replay(history, **opts)
    append_observation(history, base, 'shrink', 80_000)
    current = replay(history, **opts)
    assert_equal 31_808, current[:policy][:capacity]
    assert_equal 31_808, current[:policy][:recent_tokens]
    assert_equal 31_808, current[:policy][:reasoning]
    assert_equal base[:policy][:input_target], current[:policy][:input_target]
    assert_equal true, current[:calibration].last_observation[:adjustment_accepted]
    4.times do |i|
      append_observation(history, current, "normal-#{i}", 18_000)
      current = replay(history, **opts)
    end
    assert_equal 60_000, current[:policy][:recent_tokens]
    assert_equal 55_000, current[:policy][:reasoning]
    assert_equal 0, current[:calibration].summary(current[:planner].events.size)[:rejected_adjustments]
  end

  def test_invalid_initial_configuration_still_raises
    assert_raise(ArgumentError) { P.compute_policy(context_tokens: 130_000, request_overhead_tokens: 130_000) }
    assert_raise(ArgumentError) { P.compute_policy(context_tokens: 130_000, recent_tokens: 130_000) }
    assert_raise(ArgumentError) { P.compute_policy(context_tokens: 130_000, reasoning_tokens: -1) }
    assert_raise(ArgumentError) { replay(initial_history, safety_margin: 130_000) }
    assert_raise(ArgumentError) { replay(initial_history, receipt_mode: 'invalid') }
  end

  def test_reconstructs_chronologically_across_settlements_and_rejections
    opts = {context_tokens: 32_768, epoch_rounds: 8, recent_rounds: 2,
            recent_tokens: 1000, reasoning_tokens: 0}
    history = initial_history
    previous = replay(history, **opts)
    rejections = 0
    100.times do |i|
      residual = [35, 75].include?(i) ? 60_000 : 2500
      append_observation(history, previous, "round-#{i}", residual, chars: 5500)
      original = Marshal.dump(history)
      current = replay(Marshal.load(original), **opts)
      planner, cal = current.values_at(:planner, :calibration)
      assert_equal previous[:planner].events, planner.events.take(previous[:planner].events.size)
      assert_equal previous[:planner].total, cal.last_observation[:projected_history_est]
      assert_equal residual, cal.last_observation[:residual]
      assert_equal original, Marshal.dump(history)
      assert_equal planner.total, P.size(planner.finish)
      assert_operator planner.total, :<=, current[:policy][:capacity]
      if [35, 75].include?(i)
        assert_equal false, cal.last_observation[:adjustment_accepted]
        assert_equal previous[:policy], current[:policy]
      end
      rejections = cal.summary(planner.events.size)[:rejected_adjustments]
      previous = current
    end
    assert_operator rejections, :>=, 2
    assert_operator previous[:planner].events.count { |event| event[:kind] == 'settle' }, :>, 2
    assert_nil previous[:calibration].current_rejection
    again = replay(history, **opts)
    assert_equal previous[:policy], again[:policy]
    assert_equal previous[:planner].events, again[:planner].events
    assert_equal previous[:planner].finish, again[:planner].finish
    assert_equal previous[:calibration].summary(previous[:planner].events.size),
                 again[:calibration].summary(again[:planner].events.size)
  end

  def test_project_warns_once_about_outstanding_rejection_not_each_historical_attempt
    history = initial_history
    previous = replay(history)
    3.times do |i|
      append_observation(history, previous, "outlier-#{i}", 180_000)
      previous = replay(history)
    end
    warnings = []
    prior = Log.method(:warn)
    diagnostics = ENV['SCOUT_CONTEXT_PROJECTION_DIAGNOSTICS']
    begin
      ENV['SCOUT_CONTEXT_PROJECTION_DIAGNOSTICS'] = '0'
      Log.define_singleton_method(:warn) { |message| warnings << message.to_s }
      assert_equal previous[:planner].finish, P.project(history, **OPTIONS)
      assert_equal 1, warnings.count { |message| message.include?('calibration adjustment rejected') }
      assert_include warnings.first, 'outlier-2'
      warnings.clear
      4.times do |i|
        append_observation(history, previous, "recovered-#{i}", 18_000)
        previous = replay(history)
      end
      P.project(history, **OPTIONS)
      assert_equal [], warnings.grep(/calibration adjustment rejected/)
    ensure
      Log.define_singleton_method(:warn, prior)
      ENV['SCOUT_CONTEXT_PROJECTION_DIAGNOSTICS'] = diagnostics
    end
  end
end
