require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')
require 'scout/llm/chat/prompt'

class TestContextProjectionRetirement < Test::Unit::TestCase
  P = Chat::ContextProjection
  R = P::ReceiptRetirement
  OPTIONS = {context_tokens: 32_768, input_target: 19_000, request_overhead_tokens: 4_000,
             epoch_rounds: 8, recent_rounds: 2, reasoning_tokens: 0,
             receipt_mode: 'bounded', receipt_bytes: 512, receipt_retirement: true}.freeze

  def packet(i, size = 4400, native: false)
    id = "call-%06d" % i
    rows = [{role: :function_call, content: {id: id, name: 'generic', arguments: {intent: "operation #{i}"}}.to_json},
            {role: :function_call_output, content: {id: id, content: 'x'*size, step: "/jobs/#{i}"}.to_json}]
    if native
      rows = rows.map { |m| m.merge(_round: i) }
      rows.first.merge!(_round_size: 2, _reasoning: [[0, {'type'=>'thinking','signature'=>'opaque'}]])
    end
    rows
  end

  def replay(history, **opts)
    P.reconstruct(history, **OPTIONS.merge(opts))
  end

  def test_flag_and_validation
    assert_equal false, P.policy(receipt_retirement: false)[:receipt_retirement]
    assert_equal true, P.policy(receipt_retirement: 'yes')[:receipt_retirement]
    assert_equal [0.25, 0.125], P.policy.values_at(:receipt_high_ratio, :receipt_low_ratio)
    assert_raise(ArgumentError) { P.policy(receipt_retirement: 'maybe') }
    assert_raise(ArgumentError) { P.policy(receipt_high_ratio: 0.1, receipt_low_ratio: 0.2) }
    assert_raise(ArgumentError) { P.policy(receipt_low_ratio: -0.1) }
    assert_raise(ArgumentError) { P.policy(receipt_high_ratio: 1) }
  end

  def test_long_replay_is_causal_and_keeps_working_capacity
    history = [{role: :user, content: 'investigate'}, {role: :system, content: 'retain these instructions'}]
    initial = history.dup
    previous = replay(history)
    previous_events = []
    previous_view = previous[:planner].finish
    receipts_retired = 0
    220.times do |i|
      actual = previous[:planner].total + 4000 + (i % 5) * 31
      history << {role: :meta, content: "pt=#{actual} ct=30 inference_id=i-#{i} model=test"}
      active = packet(i, 4400 + (i % 7) * 100, native: i % 13 == 0)
      history.concat(active)
      canonical = Marshal.dump(history)
      current = replay(history)
      planner, calibration = current.values_at(:planner, :calibration)
      view = planner.finish
      assert_equal canonical, Marshal.dump(history)
      assert_equal initial, view.take(initial.size)
      assert_equal active, view.last(active.size)
      assert_equal planner.total, P.size(view)
      assert_operator planner.total, :<=, current[:policy][:capacity]
      assert_equal previous_events, planner.events.take(previous_events.size)
      assert_equal previous[:planner].total, calibration.last_observation[:projected_history_est]
      assert_equal previous_events.size, calibration.last_observation[:generation]
      assert_equal i + 1, calibration.summary(planner.events.size)[:observations]
      new_events = planner.events.drop(previous_events.size)
      if new_events.empty?
        assert_equal previous_view, view.take(previous_view.size)
      end
      new_events.select { |e| e[:kind] == 'retire_receipts' }.each do |event|
        unless event[:emergency]
          assert(event[:inference_rounds] >= previous[:planner].scheduler[:next_review] ||
                 new_events.any? { |e| e[:kind] == 'settle' })
        end
        assert_operator event[:receipt_est_after], :<=, event[:target]
        assert_equal event[:before] - event[:after], event[:reclaimed]
        assert_operator event[:first_changed_round], :<, event[:frontier_after]
        assert_equal event[:frontier_before], event[:frontier_after]
        receipts_retired += event[:retired_count]
      end
      summary = planner.receipt_retirement_summary
      assert_equal receipts_retired, summary[:retired_count]
      assert_equal(receipts_retired.positive? ? 1 : 0, view.count { |m| m == R::ARCHIVE_NOTICE })
      if receipts_retired.positive?
        # The marker never changes or multiplies during later retirements.
        assert_equal R::ARCHIVE_NOTICE, view.find { |m| m == R::ARCHIVE_NOTICE }
      end
      if i == 150
        altered = history.dup
        altered[-3] = {role: :meta, content: "pt=#{actual + 1000} ct=30 inference_id=i-#{i} model=test"}
        counterfactual = replay(altered)
        assert_equal previous_events, counterfactual[:planner].events.take(previous_events.size)
      end
      previous, previous_events, previous_view = current, planner.events.dup, view
    end
    assert_operator receipts_retired, :>, 100
    assert_operator previous[:planner].receipt_retirement_summary[:retirements], :>, 3
    assert_operator previous[:planner].receipt_retirement_summary[:eligible_est], :<, previous[:policy][:capacity] * 0.35
    assert_equal 220, previous[:calibration].summary(previous_events.size)[:observations]
    # Save/reload at the logical conversation boundary (no process state).
    copy = JSON.parse(JSON.generate(history), symbolize_names: true)
    assert_equal previous_events, replay(copy)[:planner].events
  end

  def test_retirement_can_rescue_overflow_below_high_watermark
    # Force a known settled prefix without needing hundreds of calls.
    opts = OPTIONS.merge(receipt_high_ratio: 0.9, receipt_low_ratio: 0.8, calibration_window: 0)
    planner = P::Planner.new(P.policy(**opts))
    8.times { |i| planner.append(P.rounds(packet(i, 1600)).first) }
    planner.instance_variable_set(:@pressure, {boundary: 7, attempts: []})
    candidate = planner.settlement_plan(7, 0, emergency: false, urgent: false, relax_reasoning: true)
    planner.commit_settlement(candidate)
    summary = planner.receipt_retirement_summary
    assert_operator summary[:eligible_est], :>, 500
    prior = planner.events.dup
    # An opaque active group cannot be previewed; ordinary settlement can
    # reclaim the last old pair, but not the already settled receipts.
    active = packet(99, 14_000, native: true)
    # Exhaust all ordinary historical options first by settling that last pair.
    planner.instance_variable_set(:@pressure, {boundary: 8, attempts: []})
    planner.commit_settlement(planner.settlement_plan(8, 0, emergency: false, urgent: false, relax_reasoning: true))
    capacity = planner.total + P.size(active) - 500
    planner.update_policy(P.policy(**opts).merge(capacity: capacity))
    planner.append(P.rounds(active).first)
    assert_equal prior, planner.events.take(prior.size)
    event = planner.events.last
    assert_equal 'retire_receipts', event[:kind]
    assert_equal 'capacity', event[:reason]
    assert_equal true, event[:emergency]
    assert_operator planner.total, :<=, capacity
    assert_equal active, planner.finish.last(2)
    assert_equal P.size(planner.finish), planner.total
  end

  def test_only_generated_standalone_receipts_are_eligible
    raw = packet(1)
    receipt = P::Retention.receipt(*raw.map { |m| JSON.parse(m[:content]) }, 512)
    round = P.rounds(raw).first
    assert P::Planner.new(P.policy(**OPTIONS)).eligible_receipt?(round, receipt)
    planner = P::Planner.new(P.policy(**OPTIONS))
    assert !planner.eligible_receipt?(round, receipt.merge(role: :function_call_output))
    assert !planner.eligible_receipt?(round, receipt.merge(_round: 1))
    assert !planner.eligible_receipt?(P.rounds(raw.take(1)).first, receipt)
    # Even canonical user text that imitates an existing receipt is protected.
    copied = receipt.dup
    round.raw << copied
    assert !planner.eligible_receipt?(round, receipt)
  end

  def test_fifo_marker_and_selective_representative_invalidation
    planner = P::Planner.new(P.policy(**OPTIONS.merge(receipt_mode: 'selective',
                                                       receipt_high_ratio: 0.04, receipt_low_ratio: 0.02)))
    6.times do |i|
      rows = packet(i, 3400)
      result = JSON.parse(rows.last[:content]).merge('start_timestamp'=>'start', 'timestamp'=>'end')
      rows.last[:content] = result.to_json
      planner.append(P.rounds(rows).first)
    end
    # Force two deterministic review opportunities with known settled receipts.
    planner.instance_variable_set(:@pressure, {boundary: 6, attempts: []})
    planner.commit_settlement(planner.settlement_plan(6, 0, emergency: false, urgent: false, relax_reasoning: true))
    before = planner.settled_receipts.map { |_, row, _| row }
    reps = planner.instance_variable_get(:@representatives)
    assert_equal 6, reps.size
    planner.update_policy(P.policy(**OPTIONS.merge(receipt_mode: 'selective',
                                                  receipt_high_ratio: 0.02, receipt_low_ratio: 0.01)))
    planner.review_receipts(boundary: false)
    assert_equal before, planner.settled_receipts.map { |_, row, _| row }
    planner.review_receipts(boundary: true)
    after = planner.settled_receipts.map { |_, row, _| row }
    assert_operator before.size, :>, after.size
    assert_equal before.last(after.size), after
    retired = (before - after).map { |r| JSON.parse(r[:content].delete_prefix(P::Retention::PREFIX))['call_id'] }
    assert_equal [], reps.values & retired
    assert_equal 1, planner.finish.count { |m| m == R::ARCHIVE_NOTICE }
    assert_equal P.size(planner.finish), planner.total
  end

  def test_bounded_receipts_alone_eventually_exhaust_capacity
    # Same workload in both cases; only secondary retirement changes. This
    # exercises accumulation, not actual provider tokenization or reasoning.
    opts = {context_tokens: 100_000, input_target: 80_000, epoch_rounds: 20,
            request_overhead_tokens: 16_000, receipt_mode: 'bounded', receipt_bytes: 512,
            reasoning_tokens: 0, calibration_window: 0}
    outcomes = [false, true].map do |retirement|
      policy = P.policy(**opts.merge(receipt_retirement: retirement))
      planner = P::Planner.new(policy)
      planner.append(P.rounds([{role: :user, content: 'investigate' + 'x'*20_000}]).first)
      completed = 0
      600.times do |i|
        rows = packet(i, 4000 + (i % 7)*300, native: true)
        rows.first[:_reasoning] = {'reasoning_content'=>'r'*1000}
        planner.append(P.rounds(rows).first)
        break if planner.total > policy[:capacity]
        completed += 1
      end
      [completed, planner]
    end
    assert_operator outcomes.first.first, :<, 600
    saturated = outcomes.first.last
    assert_equal saturated.total, P.size(saturated.finish)
    assert_equal 600, outcomes.last.first
    planner = outcomes.last.last
    assert_equal P.size(planner.finish), planner.total
    assert_operator planner.receipt_retirement_summary[:retirements], :>, 0
    assert_operator planner.receipt_retirement_summary[:eligible_est], :<=,
                    planner.receipt_retirement_summary[:high_watermark]
    emergency = ->(p) { p.events.count { |e| e[:kind] == 'settle' && e[:emergency] } }
    assert_operator emergency.call(planner), :<, emergency.call(outcomes.first.last)
  end

  def test_failure_logs_pressure_without_relaxing_capacity
    logs = []
    warnings = []
    old = Log.method(:medium)
    old_warn = Log.method(:warn)
    Log.define_singleton_method(:medium) { |s| logs << s.to_s }
    Log.define_singleton_method(:warn) { |s| warnings << s.to_s }
    policy = P.policy(**OPTIONS)
    planner = P::Planner.new(policy)
    rows = [{role: :user, content: 'x'*100_000}]
    planner.append(P.rounds(rows).first)
    assert_operator planner.total, :>, policy[:capacity]
    assert_equal rows, planner.finish
    assert(warnings.any? { |s| s.include?('Context projection needs') })
    failure = logs.find { |line| line.include?('Context projection capacity_failure: ') }
    assert_not_nil failure
    data = JSON.parse(failure.split('Context projection capacity_failure: ', 2).last)
    assert_equal planner.total, data['projected_history_est']
    assert_equal 0, data.dig('receipt_retirement', 'eligible_count')
    assert_not_nil data['last_pressure']
  ensure
    Log.define_singleton_method(:medium, old) if old
    Log.define_singleton_method(:warn, old_warn) if old_warn
  end
end
