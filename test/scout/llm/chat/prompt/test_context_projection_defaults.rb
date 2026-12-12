require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')
require 'scout/llm/chat/prompt'

class TestContextProjectionDefaults < Test::Unit::TestCase
  P = Chat::ContextProjection
  # Isolate the policy from the developer's local Scout config and environment.
  # The setting stub models the existing config/env fallback contract; no
  # change to Scout::Config itself is under test here.
  ENV_KEYS = %w[TOOL_CONTEXT_TOKENS TOOL_INPUT_TARGET TOOL_OUTPUT_RESERVE
                TOOL_REQUEST_OVERHEAD_TOKENS TOOL_REASONING_TOKENS
                TOOL_COMPACTION_MAX_CHARS TOOL_COMPACTION_TRACE TOOL_PROJECTION_EPOCH_ROUNDS
                TOOL_PROJECTION_CALIBRATION_WINDOW TOOL_PROJECTION_RECEIPT_MODE
                TOOL_PROJECTION_RECEIPT_BYTES TOOL_PROJECTION_RECEIPT_RETIREMENT
                TOOL_PROJECTION_RECEIPT_HIGH_RATIO TOOL_PROJECTION_RECEIPT_LOW_RATIO].freeze

  def setup
    @saved_env = ENV_KEYS.to_h { |key| [key, ENV.delete(key)] }
    @setting = Chat::ToolCompaction.method(:setting)
    Chat::ToolCompaction.define_singleton_method(:setting) do |key, fallback|
      ENV.fetch(key.to_s.upcase, fallback)
    end
  end

  def teardown
    Chat::ToolCompaction.define_singleton_method(:setting, @setting)
    @saved_env.each { |key, value| ENV[key] = value }
  end

  def test_unconfigured_policy
    p = P.policy
    assert_equal 130_000, p[:context]
    assert_equal 8192, p[:reserve]
    assert_equal 10_000, p[:safety]
    assert_equal 15_600, p[:overhead]
    assert_equal 111_808, p[:input_ceiling]
    assert_equal 95_036, p[:input_target]
    assert_equal 96_208, p[:capacity]
    assert_equal 79_436, p[:operating]
    assert_equal 20, p[:epoch_rounds]
    assert_equal 4, p[:calibration_window]
    assert_equal ['bounded', 512, true, 0.25, 0.125],
                 p.values_at(:receipt_mode, :receipt_bytes, :receipt_retirement,
                             :receipt_high_ratio, :receipt_low_ratio)
  end

  def test_window_derived_defaults_and_adaptive_compatibility
    [4096, 32_768, 70_000, 100_000, 130_000, 131_072, 200_000, 250_000, 1_000_000].each do |window|
      p = P.policy(context_tokens: window)
      assert_equal window, p.values_at(:capacity, :reserve, :overhead, :safety, :bias).sum
      assert_equal 512, p[:receipt_bytes]
      assert_equal 'bounded', p[:receipt_mode]
      assert_equal true, p[:receipt_retirement]
      if window >= 100_000
        assert_equal 20, p[:epoch_rounds]
        assert_equal p[:input_ceiling] * 85 / 100, p[:input_target]
        assert_operator p[:input_ceiling], :>, p[:input_target]
      else
        assert_equal 0, p[:epoch_rounds]
        assert_equal window, p[:input_target]
      end
    end
    assert_equal 71_400, P.policy(context_tokens: 100_000)[:input_target]
    assert_equal 95_948, P.policy(context_tokens: 131_072)[:input_target]
    assert_equal 197_036, P.policy(context_tokens: 250_000)[:input_target]
    assert_equal 130_000, P.policy(epoch_rounds: 0)[:input_target]
  end

  def test_explicit_reserves_determine_initial_target
    p = P.policy(context_tokens: 100_000, output_reserve: 12_000, safety_margin: 6000)
    assert_equal 82_000, p[:input_ceiling]
    assert_equal 69_700, p[:input_target]
    assert_equal 70_000, p[:capacity]
    # The receipt budget is independent of the legacy excerpt/preview limit.
    assert_equal 512, P.policy(max_chars: 128)[:receipt_bytes]
  end

  def test_global_and_explicit_overrides
    ENV['TOOL_CONTEXT_TOKENS'] = '100000'
    ENV['TOOL_INPUT_TARGET'] = '80000'
    ENV['TOOL_OUTPUT_RESERVE'] = '4096'
    ENV['TOOL_PROJECTION_RECEIPT_MODE'] = 'selective'
    ENV['TOOL_PROJECTION_RECEIPT_BYTES'] = '256'
    ENV['TOOL_PROJECTION_RECEIPT_RETIREMENT'] = 'false'
    ENV['TOOL_PROJECTION_RECEIPT_HIGH_RATIO'] = '0.3'
    ENV['TOOL_PROJECTION_RECEIPT_LOW_RATIO'] = '0.1'
    p = P.policy
    assert_equal [100_000, 80_000, 4096, 'selective', 256, false, 0.3, 0.1],
                 p.values_at(:context, :input_target, :reserve, :receipt_mode, :receipt_bytes,
                             :receipt_retirement, :receipt_high_ratio, :receipt_low_ratio)
    p = P.policy(context_tokens: 130_000, input_target: 95_000, output_reserve: 8192,
                 receipt_mode: 'legacy', receipt_bytes: 384, receipt_retirement: true,
                 receipt_high_ratio: 0.25, receipt_low_ratio: 0.125)
    assert_equal [130_000, 95_000, 8192, 'legacy', 384, true, 0.25, 0.125],
                 p.values_at(:context, :input_target, :reserve, :receipt_mode, :receipt_bytes,
                             :receipt_retirement, :receipt_high_ratio, :receipt_low_ratio)
    ENV['TOOL_PROJECTION_RECEIPT_RETIREMENT'] = 'true'
    assert_equal false, P.policy(receipt_retirement: false)[:receipt_retirement]
    ENV.delete('TOOL_INPUT_TARGET')
    assert_equal (100_000 - 4096 - 8000) * 85 / 100, P.policy[:input_target]
  end

  def test_calibration_keeps_preferred_target_and_default_receipt_policy
    history = [{role: :user, content: 'investigate'}]
    initial = P.reconstruct(history)[:policy]
    [10_000, 10_000, 40_000].each_with_index do |residual, i|
      planner = P.reconstruct(history)[:planner]
      history << {role: :meta, content: "pt=#{planner.total + residual} ct=10 inference_id=test-#{i} model=glm"}
      history << {role: :assistant, content: "observation #{i}"}
    end
    p = P.reconstruct(history)[:policy]
    assert_equal 10_000, p[:overhead]
    assert_equal 30_000, p[:safety]
    assert_equal 91_808, p[:input_ceiling]
    assert_equal initial[:input_target], p[:input_target]
    assert_equal 81_808, p[:capacity]
    assert_equal p[:capacity], p[:operating]
    assert_equal initial.values_at(:receipt_mode, :receipt_bytes, :receipt_retirement,
                                   :receipt_high_ratio, :receipt_low_ratio),
                 p.values_at(:receipt_mode, :receipt_bytes, :receipt_retirement,
                             :receipt_high_ratio, :receipt_low_ratio)
  end

  def test_unconfigured_long_conversation_actually_retires_receipts
    p = P.policy
    planner = P::Planner.new(p)
    planner.append(P.rounds([{role: :user, content: 'investigate'}]).first)
    500.times do |i|
      id = "default-call-#{i}"
      rows = [{role: :function_call, content: {id: id, name: 'generic', arguments: {}}.to_json},
              {role: :function_call_output, content: {id: id, content: 'x'*5600}.to_json}]
      planner.append(P.rounds(rows).first)
      assert_operator planner.total, :<=, p[:capacity]
    end
    assert_operator planner.receipt_retirement_summary[:retired_count], :>, 0
    assert_equal P.size(planner.finish), planner.total
    assert_equal 1, planner.finish.count { |m| m == P::ReceiptRetirement::ARCHIVE_NOTICE }
  end

  def test_trace_can_be_disabled
    assert_equal true, P.policy[:trace]
    assert_equal false, P.policy(trace: false)[:trace]
    ENV['TOOL_COMPACTION_TRACE'] = 'false'
    assert_equal false, P.policy[:trace]
    assert_equal true, P.policy(trace: true)[:trace]
  end

  def test_reconstruction_resolves_configuration_once
    counts = Hash.new(0)
    Chat::ToolCompaction.define_singleton_method(:setting) do |key, fallback|
      counts[key] += 1
      ENV.fetch(key.to_s.upcase, fallback)
    end
    rows = [{role: :user, content: 'investigate'}]
    5.times do |i|
      rows << {role: :meta, content: "pt=20000 ct=10 inference_id=test-#{i} model=glm"}
      rows << {role: :assistant, content: "observation #{i}"}
    end
    result = P.reconstruct(rows)
    assert_equal 5, result[:calibration].summary(result[:planner].events.size)[:observations]
    P::CONFIG_PARAMETERS.values.each { |key| assert_equal 1, counts[key], key.to_s }
  end

  def test_round_cost_cache_matches_raw_accounting
    rows = [{role: :function_call, content: {id: 'probe', name: 'generic', arguments: {}}.to_json},
            {role: :function_call_output, content: {id: 'probe', content: 'x'*5600}.to_json}]
    round = P.rounds(rows).first
    assert_equal P.size(round.raw), round.cost
    round.raw.each_with_index do |message, i|
      assert_equal P.size([message]), round.raw_cost(i)
    end
  end

  def test_gemspec_includes_projection_runtime
    root = File.expand_path(__FILE__).sub(%r{/test/.*}, '')
    spec = Gem::Specification.load(File.join(root, 'scout-ai.gemspec'))
    paths = Dir.glob('lib/scout/llm/chat/prompt/context_projection/**/*.rb', base: root)
    paths += %w[lib/scout/llm/chat/prompt/context_projection.rb lib/scout/llm/chat/prompt/declare_intent.rb]
    assert_equal [], paths - spec.files
  end
end
