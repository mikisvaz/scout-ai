require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')
require 'scout/llm/chat/prompt'

class TestContextProjectionSettlement < Test::Unit::TestCase
  P = Chat::ContextProjection

  def pair(id, chars, opaque: false)
    rows = [{role: :function_call, content: {id: id, name: 'test', arguments: {}}.to_json},
            {role: :function_call_output, content: {id: id, content: 'x' * chars}.to_json}]
    if opaque
      rows = rows.map { |m| m.merge(_round: id) }
      rows[0] = rows[0].merge(_round_size: 2, _reasoning: [[0, {'type'=>'thinking', 'signature'=>'signed'}]])
    end
    rows
  end

  def rounds(*packets)
    packets.map { |rows| P.rounds(rows).fetch(0) }
  end

  def controlled_policy(capacity, recent: 2)
    P.policy(context_tokens: 70_000, receipt_mode: 'legacy', receipt_retirement: false).merge(capacity: capacity, trigger: (capacity * 0.95).floor,
      recover: (capacity * 0.65).floor, emergency_recover: (capacity * 0.80).floor,
      hard: (capacity * 0.98).floor, gain: (capacity * 0.20).ceil,
      recent_rounds: recent, recent_tokens: 0, reasoning: capacity, chars: 128, trace: false)
  end

  def append_under_pressure(groups, capacity, recent: 2)
    planner = P::Planner.new(controlled_policy(1_000_000, recent: recent))
    groups[0...-1].each { |r| planner.append(r) }
    planner.update_policy(controlled_policy(capacity, recent: recent))
    planner.append(groups.last)
    planner
  end

  def test_70k_policy_and_unchanged_working_set
    p = P.policy(context_tokens: 70_000)
    cap = p[:capacity]
    assert_equal (cap * 0.95).floor, p[:trigger]
    assert_equal (cap * 0.65).floor, p[:recover]
    assert_equal (cap * 0.98).floor, p[:hard]
    assert_equal (cap * 0.80).floor, p[:emergency_recover]
    assert_equal (cap * 0.20).ceil, p[:gain]
    assert_equal 9, p[:recent_rounds]
    share = 0.30 - 0.10 * Math.log(70_000.0 / 32_768) / Math.log(100_000.0 / 32_768)
    assert_equal (cap * share).ceil, p[:recent_tokens]
    assert_equal cap / 5, p[:reasoning]
    assert_raise(ArgumentError) { P.policy(context_tokens: 70_000, emergency_recover_ratio: 1.0) }
    assert_equal (cap * 0.90).floor, P.policy(context_tokens: 70_000, trigger_ratio: 0.90)[:trigger]
  end

  def test_urgent_small_gain_is_deferred_without_mutating_the_prefix
    groups = rounds(pair('small', 800), pair('block', 400, opaque: true),
      [{role: :assistant, content: 'visible dialogue ' * 500}], pair('active', 300))
    total = groups.sum(&:cost)
    planner = append_under_pressure(groups, total + 5, recent: 1)
    assert_equal 0, planner.reviews
    assert_equal 0, planner.frontier
    assert_equal total, planner.total
    assert_equal groups.flat_map(&:raw), planner.finish
    assert(planner.pressure[:attempts].any? { |a| a[:urgent] && a[:candidate_gain].positive? })
    assert(planner.pressure[:attempts].none? { |a| a[:accepted] })
  end

  def test_emergency_clears_a_reasoning_blocker_in_one_epoch_with_headroom
    groups = rounds(pair('block', 1600, opaque: true),
      *(1..7).map { |i| pair(i.to_s, 3200) }, pair('active', 400))
    capacity = (groups.sum(&:cost) * 0.86).floor
    planner = append_under_pressure(groups, capacity)
    assert_equal 1, planner.reviews
    event = planner.events.fetch(0)
    assert_equal 'settle', event[:kind]
    assert_equal true, event[:emergency]
    assert_equal true, event[:reasoning_relaxed]
    assert_equal false, event[:recent_relaxed]
    assert_operator planner.total, :<=, (capacity * 0.80).floor
    assert_equal groups.last(2).flat_map(&:raw), planner.finish.last(4)
    assert_equal 1, planner.finish.count { |m| m == P::NOTICE }
    assert_equal 1, planner.pressure[:attempts].count { |a| a[:accepted] }
    assert(planner.pressure[:attempts].any? { |a| a[:blocked_round] == 0 })
  end

  def test_hard_pressure_can_batch_a_reasoning_blocker_but_not_break_recency
    groups = rounds(pair('block', 1600, opaque: true),
      *(1..7).map { |i| pair(i.to_s, 3200) }, pair('active', 400))
    capacity = groups.sum(&:cost) + 10
    planner = append_under_pressure(groups, capacity)
    assert_equal 1, planner.reviews
    event = planner.events.first
    assert_equal false, event[:emergency]
    assert_equal true, event[:urgent]
    assert_equal true, event[:reasoning_relaxed]
    assert_equal false, event[:recent_relaxed]
    assert_operator event[:reclaimed], :>=, (capacity * 0.20).ceil
    assert_equal groups.last(2).flat_map(&:raw), planner.finish.last(4)
  end

  def test_overflow_may_relax_soft_recency_but_preserves_the_active_packet
    groups = rounds(pair('older', 6000), pair('active', 3000, opaque: true))
    capacity = groups.last.cost + 550
    planner = append_under_pressure(groups, capacity, recent: 2)
    assert_equal 1, planner.reviews
    assert_equal true, planner.events.first[:recent_relaxed]
    assert_operator planner.total, :<=, capacity
    assert_equal groups.last.raw, planner.finish.last(2)
  end

  def test_mandatory_small_settlement_still_fits_when_recovery_is_unreachable
    groups = rounds(pair('small', 1400),
      [{role: :assistant, content: 'visible dialogue ' * 600}])
    capacity = groups.sum(&:cost) - 30
    planner = append_under_pressure(groups, capacity, recent: 1)
    assert_equal 1, planner.reviews
    assert_operator planner.total, :<=, capacity
    assert_operator planner.total, :>, (capacity * 0.80).floor
    assert_operator planner.events.first[:reclaimed], :<, (capacity * 0.20).ceil
    assert_equal groups.last.raw.last, planner.finish.last
  end

  def test_oversized_active_result_is_previewed_before_rewriting_history
    groups = rounds(pair('earlier', 900), pair('giant', 80_000))
    planner = append_under_pressure(groups, 5000, recent: 1)
    assert_equal 0, planner.reviews
    assert_equal ['preview'], planner.events.map { |event| event[:kind] }
    assert_equal groups.first.raw, planner.finish.first(2)
    assert_operator planner.total, :<=, 5000
  end

  def test_opaque_active_packet_is_not_damaged_to_fit
    groups = rounds(pair('active', 80_000, opaque: true))
    planner = append_under_pressure(groups, 5000)
    assert_equal [], planner.events
    assert_equal groups.last.raw, groups.last.view
    warnings = []
    old = Log.method(:warn)
    Log.define_singleton_method(:warn) { |s| warnings << s.to_s }
    begin
      rows = planner.finish
      assert_equal groups.first.raw, rows
      assert(warnings.any? { |s| s.include?('Context projection needs') })
    ensure
      Log.define_singleton_method(:warn, old) if old
    end
  end

  def test_reconstructed_epochs_are_stable_as_history_grows_and_policy_changes
    packets = (1..80).map { |i| pair(i.to_s, 900 + (i % 5) * 800, opaque: i % 11 == 0) }
    prior_events = []
    prior_view = []
    prior_frontier = 0
    prior_settled = []
    80.times do |index|
      groups = rounds(*packets.take(index + 1))
      planner = P::Planner.new(controlled_policy(24_000, recent: 5))
      groups.each_with_index do |r, i|
        planner.update_policy(controlled_policy(i % 7 == 0 ? 23_500 : 24_000, recent: 5))
        planner.append(r)
      end
      view = planner.finish
      assert_equal prior_events, planner.events.take(prior_events.size)
      assert_operator planner.frontier, :>=, prior_frontier
      assert_equal prior_settled, view.take(prior_settled.size)
      if planner.events.size == prior_events.size
        assert_equal prior_view, view.take(prior_view.size)
      else
        assert_operator planner.events.drop(prior_events.size).count { |e| e[:kind] == 'settle' }, :<=, 1
      end
      assert_equal groups.last.raw, view.last(2)
      assert_operator planner.total, :<=, controlled_policy(index % 7 == 0 ? 23_500 : 24_000)[:capacity]
      prior_events = planner.events
      prior_view = view
      prior_frontier = planner.frontier
      prior_settled = groups.take(prior_frontier).flat_map(&:view)
    end
    assert_operator prior_events.size, :>, 0
  end
end
