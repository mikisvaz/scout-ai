require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')
require 'scout/llm/chat/prompt'

class TestContextProjectionRetention < Test::Unit::TestCase
  P = Chat::ContextProjection
  R = P::Retention

  def pair(id, body = 'a' * 3400, job: nil, stamp: '2026-01-01T10:00:00Z', args: {'intent'=>'read evidence'})
    call = {'name'=>'operation', 'arguments'=>args, 'id'=>id}
    result = {'id'=>id, 'content'=>body, 'start_timestamp'=>stamp, 'timestamp'=>stamp}
    result['step'] = job if job
    [{role: :function_call, content: call.to_json}, {role: :function_call_output, content: result.to_json}]
  end

  def data(rows)
    rows.map { |m| JSON.parse(m[:content]) }
  end

  def body(receipt)
    JSON.parse(receipt[:content].delete_prefix(R::PREFIX))
  end

  def shorten(rows, keep: false, mode: 'selective', representatives: {}, referenced: ->(*) { false }, limit: 512)
    counts = Hash.new(0)
    additions = {}
    result = R.shorten(P.rounds(rows).first, keep, limit, mode: mode, representatives: representatives,
                       additions: additions, counts: counts, referenced: referenced)
    [result, counts, additions]
  end

  def test_total_budget_counts_json_escaping_and_utf8
    call, result = data(pair('call-0001', '"\\é漢字'*400, args: {'path'=>'/tmp/source', 'intent'=>'why'*500, 'other'=>'x'*3000}))
    receipt = R.receipt(call, result, 512)
    assert_operator receipt[:content].bytesize, :<=, 512
    assert receipt[:content].valid_encoding?
    assert_equal 'call-0001', body(receipt)['call_id']
    assert_equal '/tmp/source', body(receipt).dig('arguments', 'path')
    assert_equal true, body(receipt)['result_truncated']
    assert_not_nil body(receipt)['excerpt']
    assert_nil body(receipt)['arguments_sha256']
  end

  def test_small_scientific_result_and_long_identity
    small = "TF\tcount\nFOXO3\t66\n"
    call, result = data(pair('call-0002', small, job: '/long/' + 'x'*600))
    record = body(R.receipt(call, result, 128))
    assert_equal small, record['result']
    assert_equal result['step'], record['job']
    assert_nil record['result_truncated']
  end

  def test_error_and_revision_not_sacrificed_to_excerpt
    call, result = data(pair('call-0003', {id: 'C-002', revision: 2, changed: false,
                                            exception: 'stale revision', debug: 'x'*5000}.to_json, job: '/jobs/42'))
    record = body(R.receipt(call, result, 256))
    assert_equal 'C-002', record.dig('result_fields','id')
    assert_equal 2, record.dig('result_fields','revision')
    assert_equal 'stale revision', record.dig('result_fields','exception')
    assert_equal '/jobs/42', record['job']
    assert_nil R.duplicate_key(call, result)
  end

  def test_tiny_exact_pair_never_grows
    raw = [{role: :function_call, content: '{"name":"x","id":"1"}'},
           {role: :function_call_output, content: '{"id":"1","content":"1"}'}]
    result, counts, = shorten(raw)
    assert_equal raw, result
    assert_equal 1, counts[:exact]
  end

  def test_same_execution_can_be_omitted_but_not_distinct_or_referenced
    first = pair('call-0004', job: '/jobs/same')
    _, _, reps = shorten(first)
    assert_equal 1, reps.size
    duplicate = pair('call-0005', job: '/jobs/same')
    result, counts, = shorten(duplicate, representatives: reps)
    assert_equal [], result
    assert_equal 1, counts[:removed]
    assert_operator shorten(duplicate, representatives: reps, mode: 'bounded').first.size, :>, 0
    assert_operator shorten(duplicate, representatives: reps, referenced: ->(*) { true }).first.size, :>, 0
    assert_operator shorten(pair('call-0006', job: '/jobs/same', stamp: 'later'), representatives: reps).first.size, :>, 0
    assert_operator shorten(pair('call-0007', 'different', job: '/jobs/same'), representatives: reps).first.size, :>, 0
    assert_operator shorten(pair('call-0008', job: '/jobs/other'), representatives: reps).first.size, :>, 0
    # Matching content and args without a job is not proof of the same execution.
    raw = pair('call-0009')
    assert_not_equal R.duplicate_key(*data(raw)), R.duplicate_key(*data(pair('call-0019')))
    # The same recorded call ID, timestamps and complete output are sufficient.
    _, _, direct = shorten(raw)
    assert_equal [], shorten(raw, representatives: direct).first
    # A missing timestamp does not establish a duplicate even with a job.
    call, response = data(first)
    response.delete('timestamp')
    assert_nil R.duplicate_key(call, response)
  end

  def test_native_reasoning_ownership_and_incomplete_pairs
    first = pair('call-0010', job: '/jobs/same')
    _, _, reps = shorten(first)
    native = pair('call-0011', job: '/jobs/same').map { |m| m.merge(_round: 3) }
    native.first.merge!(_round_size: 2, _reasoning: {'reasoning_content'=>'audit'})
    result, counts, = shorten(native, keep: true, representatives: reps)
    assert_equal native.first, result.first
    assert_equal 3, result.last[:_round]
    assert_equal 'call-0011', JSON.parse(result.last[:content])['id']
    assert_equal 1, counts[:embedded_receipts]
    assert_equal 0, counts[:removed]
    opaque = native.map(&:dup)
    opaque.first[:_reasoning] = [[0, {'type'=>'thinking','signature'=>'signature'}]]
    assert_equal opaque, shorten(opaque, keep: true, representatives: reps).first
    assert_equal native.take(1), shorten(native.take(1), representatives: reps).first
  end

  def test_settlement_is_causal_and_immutable_and_does_not_mutate_chat
    opts = {context_tokens: 32_768, epoch_rounds: 8, recent_rounds: 2, recent_tokens: 2000,
            reasoning_tokens: 0, calibration_window: 0, receipt_mode: 'selective', receipt_retirement: false}
    history = [{role: :user, content: 'investigate'}]
    previous_events = []
    previous_receipts = []
    previous_settled = []
    removed = 0
    65.times do |i|
      history.concat(pair("call-%04d" % i, 'x'*3400, job: i < 2 ? '/jobs/same' : "/jobs/#{i}"))
      canonical = Marshal.dump(history)
      planner = P.reconstruct(history, **opts)[:planner]
      view = planner.finish
      assert_equal canonical, Marshal.dump(history)
      assert_equal history.last(4), view.last(4) if i >= 2
      assert_equal previous_events, planner.events.take(previous_events.size)
      settled = planner.instance_variable_get(:@history).take(planner.frontier).flat_map(&:view)
      assert_equal previous_settled, settled.take(previous_settled.size)
      previous_settled = settled
      receipts = view.select { |m| m[:compacted] }
      assert_equal previous_receipts, receipts.take(previous_receipts.size)
      previous_events, previous_receipts = planner.events, receipts
      removed = planner.retention_summary.dig(:settled,:removed).to_i
      assert_equal 1, view.count { |m| m == R::NOTICE } if planner.reviews.positive?
    end
    assert_operator removed, :>, 0
    assert(previous_receipts.all? { |m| m[:content].bytesize <= 512 })
    # An explicit reference made AFTER the original removal must not rewrite
    # the historical settlement. Reconstruction only sees the then-prefix.
    history << {role: :user, content: 'Check call-0001 from the canonical chat.'}
    planner = P.reconstruct(history, **opts)[:planner]
    assert_equal previous_events, planner.events.take(previous_events.size)
    assert_equal previous_settled, planner.instance_variable_get(:@history).take(planner.frontier).flat_map(&:view).take(previous_settled.size)
  end

  def test_rejected_plan_does_not_publish_representative
    opts = {context_tokens: 32_768, epoch_rounds: 20, receipt_mode: 'selective', calibration_window: 0}
    planner = P::Planner.new(P.policy(**opts))
    [pair('call-0020', job: '/jobs/same'), pair('call-0021', job: '/jobs/same')].each do |rows|
      planner.append(P.rounds(rows).first)
    end
    planner.instance_variable_set(:@pressure, {boundary: 2, attempts: []})
    candidate = planner.settlement_plan(2, 0, emergency: false, urgent: false, relax_reasoning: true)
    assert_equal 1, candidate[:retention][:removed]
    assert_equal({}, planner.instance_variable_get(:@representatives))
    assert_equal 0, planner.frontier
    assert_equal 0, planner.reviews
    planner.commit_settlement(candidate)
    assert_equal 1, planner.instance_variable_get(:@representatives).size
    assert_equal 1, planner.retention_summary.dig(:settled, :removed)
    assert_equal P.size(planner.finish), planner.total
  end

  def test_known_reference_prevents_removal_in_real_planner
    planner = P::Planner.new(P.policy(context_tokens: 32_768, epoch_rounds: 20,
                                        receipt_mode: 'selective', calibration_window: 0))
    rows = pair('call-0030', job: '/jobs/same') + pair('call-0031', job: '/jobs/same') +
           [{role: :assistant, content: 'See call-0031 for the distinct interaction.'}]
    P.rounds(rows).each { |round| planner.append(round) }
    planner.instance_variable_set(:@pressure, {boundary: 2, attempts: []})
    candidate = planner.settlement_plan(2, 0, emergency: false, urgent: false, relax_reasoning: true)
    assert_equal 0, candidate[:retention][:removed]
  end

  def test_calibration_keeps_mode_and_is_causal
    opts = {context_tokens: 32_768, epoch_rounds: 8, recent_rounds: 2, receipt_mode: 'bounded'}
    history = [{role: :user, content: 'start'}]
    24.times do |i|
      before = P.reconstruct(history, **opts)
      pt = before[:planner].total + 2000
      history << {role: :meta, content: "pt=#{pt} ct=10 inference_id=test-#{i} model=glm"}
      history.concat(pair("call-c%04d" % i, 'z'*3400))
      after = P.reconstruct(history, **opts)
      assert_equal 'bounded', after[:policy][:receipt_mode]
      assert_equal before[:planner].events, after[:planner].events.take(before[:planner].events.size)
      assert_equal i+1, after[:calibration].summary(after[:planner].events.size)[:observations]
    end
  end

  def test_legacy_is_available_and_configuration_is_validated
    assert_equal 'legacy', P.policy(context_tokens: 32_768, receipt_mode: 'legacy')[:receipt_mode]
    assert_raise(ArgumentError) { P.policy(context_tokens: 32_768, receipt_mode: 'invalid') }
    assert_raise(ArgumentError) { P.policy(context_tokens: 32_768, receipt_bytes: 32) }
  end
end
