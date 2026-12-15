require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')
require 'scout/llm/chat/prompt'

class TestContextProjectionEpochs < Test::Unit::TestCase
  P = Chat::ContextProjection

  def policy(**options)
    P.policy(**{context_tokens: 131_072, input_target: 95_000, request_overhead_tokens: 18_000,
               epoch_rounds: 20, receipt_mode: 'legacy', receipt_retirement: false, trace: false}.merge(options))
  end

  def packet(i, chars: 5800, opaque: false)
    call = {role: :function_call, content: {id: i.to_s, name: 'generic', arguments: {}}.to_json,
            _round: i, _round_size: 2,
            _reasoning: opaque ? [[0, {'type'=>'thinking','signature'=>'signature'}]] : {'reasoning_content'=>'r'*350}}
    out = {role: :function_call_output, content: {id: i.to_s, content: 'x'*chars}.to_json, _round: i}
    [call, out]
  end

  def test_separate_operating_target_and_physical_guard
    a = policy
    b = policy(input_target: 70_000)
    assert_equal a[:capacity], b[:capacity]
    assert_equal 95_000 - 18_000, a[:operating]
    assert_equal 70_000 - 18_000, b[:operating]
    assert_equal 131_072, a.values_at(:capacity,:reserve,:overhead,:safety,:bias).sum
    assert_equal 131_072 - a[:reserve] - a[:safety], a[:input_ceiling]
    adaptive = policy(epoch_rounds: 0)
    assert_equal 95_000 - 18_000 - adaptive[:safety], adaptive[:capacity]
    assert_equal 10_000, a[:safety]
    assert_equal 2622, adaptive[:safety]
    assert_raise(ArgumentError) { policy(epoch_rounds: -1) }
  end

  def test_soft_target_can_be_exceeded_without_forcing_rewrite
    p = policy(input_target: 35_000)
    planner = P::Planner.new(p)
    groups = (1..15).map { |i| P.rounds(packet(i)).first }
    groups.each { |r| planner.append(r) }
    assert_operator planner.total, :>, p[:operating]
    assert_operator planner.total, :<, p[:capacity]
    assert_equal 0, planner.reviews
    assert_equal 20, planner.scheduler[:next_review]
    assert_equal groups.flat_map(&:raw), planner.finish
  end

  def test_long_replay_preserves_prefix_and_recovers_full_epochs
    # Vary history growth and overhead, and include signed historical packets.
    # Rebuild from scratch at every prefix, as the real projector does.
    packets = (1..180).map { |i| packet(i, chars: 4500 + i % 7 * 400, opaque: i % 13 == 0) }
    previous_events = []
    previous_view = []
    previous_settled = []
    previous_frontier = 0
    last = nil
    180.times do |i|
      groups = packets.take(i+1).map { |rows| P.rounds(rows).first }
      planner = P::Planner.new(policy(max_chars: 512))
      groups.each_with_index do |r, j|
        planner.update_policy(policy(max_chars: 512, safety_margin: 2622 + (j % 5) * 250))
        planner.append(r)
      end
      view = planner.finish
      assert_equal previous_events, planner.events.take(previous_events.size)
      assert_equal previous_settled, view.take(previous_settled.size)
      assert_operator planner.frontier, :>=, previous_frontier
      assert_equal groups.last.raw, view.last(2)
      assert_operator planner.total, :<=, policy(max_chars: 512, safety_margin: 2622 + (i % 5) * 250)[:capacity]
      if previous_events == planner.events
        assert_equal previous_view, view.take(previous_view.size)
      else
        assert_operator planner.events.drop(previous_events.size).count { |e| e[:kind] == 'settle' }, :<=, 1
      end
      previous_events, previous_view, previous_frontier = planner.events, view, planner.frontier
      previous_settled = groups.take(planner.frontier).flat_map(&:view)
      last = planner
    end
    settlements = last.events.select { |e| e[:kind] == 'settle' }
    assert_operator settlements.size, :>=, 4
    assert(settlements.none? { |e| e[:emergency] }, settlements.inspect)
    assert(settlements.each_cons(2).all? { |a,b| b[:inference_rounds] - a[:inference_rounds] >= 20 }, settlements.inspect)
    # The recovery target is an optimization objective, not a strict invariant:
    # an ordinary settlement may legitimately fall short when the protected
    # recent working-set boundary prevents further recovery. The shortfall
    # must be accounted accurately, the recent working set must not be relaxed
    # to chase the target and the result must respect capacity.
    assert(settlements.all? { |e| e[:recovery_shortfall] == [e[:after] - e[:target], 0].max }, settlements.inspect)
    assert(settlements.none? { |e| e[:recent_relaxed] }, settlements.inspect)
    assert(settlements.all? { |e| e[:headroom_after] >= 0 }, settlements.inspect)
  end

  # An emergency settlement that cannot reach its recovery targets inside the
  # recent working-set boundary, but whose partial recovery already fits the
  # physical guard, must not cross the recent boundary.
  def test_acceptable_partial_recovery_does_not_relax_recent_working_set
    controlled = lambda do |capacity|
      P.policy(context_tokens: 70_000, receipt_mode: 'legacy', receipt_retirement: false).merge(
        capacity: capacity, trigger: (capacity * 0.95).floor,
        recover: (capacity * 0.65).floor, emergency_recover: (capacity * 0.80).floor,
        hard: (capacity * 0.98).floor, gain: (capacity * 0.20).ceil,
        recent_rounds: 2, recent_tokens: 0, reasoning: capacity, chars: 128, trace: false,
        epoch_rounds: 20)
    end

    groups = (1..4).map { |i| P.rounds(packet(i, chars: 3000)).first }
    total = groups.sum(&:cost)
    capacity = (total * 0.5).floor

    planner = P::Planner.new(controlled.call(1_000_000))
    groups[0...-1].each { |r| planner.append(r) }
    planner.update_policy(controlled.call(capacity))
    planner.append(groups.last)

    settle = planner.events.find { |e| e[:kind] == 'settle' }
    assert settle, 'expected a settlement'
    assert settle[:emergency]
    # The recovery is partial: the target was not reached...
    assert_operator settle[:recovery_shortfall], :>, 0
    # ...but acceptable: the recovered history fits the physical guard...
    assert_operator settle[:after], :<=, capacity
    # ...so the recent working-set boundary was never crossed to chase it.
    assert_equal false, settle[:recent_relaxed]
    assert_operator planner.total, :<=, capacity
    # The protected recent round keeps its raw shape in the view even though
    # the emergency settle would have reclaimed more by settling it.
    assert_equal groups[2].raw, planner.finish[3..4]
  end

  def test_early_emergency_recovery_resets_epoch_clock
    p = policy(input_target: 95_000, recent_rounds: 2, recent_tokens: 0, max_chars: 128)
    planner = P::Planner.new(p)
    # A sudden burst of large results before the first normal boundary.
    groups = (1..19).map { |i| P.rounds(packet(i, chars: 21_000)).first }
    groups.each { |r| planner.append(r) }
    assert_operator planner.reviews, :>, 0
    event = planner.events.find { |e| e[:kind] == 'settle' }
    assert_equal true, event[:emergency]
    assert_operator event[:inference_rounds], :<, 20
    assert_operator planner.scheduler[:next_review], :>, 20
    assert_operator planner.total, :<=, p[:capacity]
    assert_equal groups.last.raw, planner.finish.last(2)
  end

  def test_capacity_breach_is_visible_on_larger_provider
    d = P::Diagnostics
    logs = []
    old = Log.method(:medium)
    Log.define_singleton_method(:medium) { |s| logs << s.to_s }
    d.usage({}, {inference_id: 'epoch-test', prompt_tokens: 130_000, completion_tokens: 2000,
                 cached_tokens: 120_000, input_est: 120_000, configured_context: 131_072,
                 output_reserve: 8192, input_ceiling: 120_258})
    usage = JSON.parse(logs.last.split('Context projection usage: ', 2).last)
    assert_equal true, usage['reserve_breach']
    assert_equal true, usage['context_breach']
    assert_equal true, usage['estimated_safety_ceiling_breach']
    assert_equal 132_000, usage['actual_plus_completion']
    assert_equal 138_192, usage['actual_plus_reserve']
  ensure
    Log.define_singleton_method(:medium, old) if old
  end
end
