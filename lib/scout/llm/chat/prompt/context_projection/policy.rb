module Chat
  module ContextProjection
    # Keep the working-set defaults independent of the settlement cadence.
    # Window, recent rounds, suffix share (unchanged from the previous policy).
    RETENTION_ANCHORS = [
      [4_096, 4, 0.30],
      [32_768, 6, 0.30],
      [100_000, 10, 0.20],
      [262_144, 16, 0.15],
      [1_000_000, 20, 0.15]
    ].freeze

    # Window, forecast trigger, recovery target, minimum normal gain.
    # Small windows retain their original defaults. Larger windows trade
    # earlier reclamation for longer immutable, cacheable epochs.
    SETTLEMENT_ANCHORS = [
      [4_096, 0.72, 0.52, 0.16],
      [32_768, 0.75, 0.55, 0.16],
      [70_000, 0.95, 0.65, 0.20],
      [100_000, 0.95, 0.68, 0.20],
      [262_144, 0.95, 0.70, 0.18],
      [1_000_000, 0.95, 0.72, 0.15]
    ].freeze

    LEGACY_OPTIONS = (ToolCompaction::SETTINGS.keys + %i[immediate_share small_result_tokens initial_tool_tokens output_envelope]).freeze

    def interpolate(anchors, window)
      low = anchors.reverse.find { |row| row.first <= window } || anchors.first
      high = anchors.find { |row| row.first >= window } || anchors.last
      t = low == high ? 0 : Math.log(window.to_f / low.first) / Math.log(high.first.to_f / low.first)
      low.drop(1).zip(high.drop(1)).map { |a, b| a + t * (b - a) }
    end

    # Resolve supplied values once per reconstruction. Keep absent values
    # absent: calibration must distinguish configured overhead from defaults.
    CONFIG_PARAMETERS = {
      context_tokens: :tool_context_tokens,
      input_target: :tool_input_target,
      output_reserve: :tool_output_reserve,
      request_overhead_tokens: :tool_request_overhead_tokens,
      reasoning_tokens: :tool_reasoning_tokens,
      max_chars: :tool_compaction_max_chars,
      trace: :tool_compaction_trace
    }.freeze
    ENV_PARAMETERS = {
      epoch_rounds: 'TOOL_PROJECTION_EPOCH_ROUNDS',
      calibration_window: 'TOOL_PROJECTION_CALIBRATION_WINDOW',
      receipt_mode: 'TOOL_PROJECTION_RECEIPT_MODE',
      receipt_bytes: 'TOOL_PROJECTION_RECEIPT_BYTES',
      receipt_retirement: 'TOOL_PROJECTION_RECEIPT_RETIREMENT',
      receipt_high_ratio: 'TOOL_PROJECTION_RECEIPT_HIGH_RATIO',
      receipt_low_ratio: 'TOOL_PROJECTION_RECEIPT_LOW_RATIO'
    }.freeze
    PARAMETERS = (CONFIG_PARAMETERS.keys + ENV_PARAMETERS.keys +
                  %i[recent_rounds recent_tokens safety_margin estimate_bias
                     trigger_ratio recover_ratio hard_ratio emergency_recover_ratio gain_ratio]).freeze
    BOOLEAN_PARAMETERS = %i[trace receipt_retirement].freeze

    def resolve_parameters(options)
      unknown = options.keys - PARAMETERS - LEGACY_OPTIONS
      raise ArgumentError, "Unknown projection options #{unknown.inspect}" unless unknown.empty?
      supplied = options.slice(*PARAMETERS)
      # Historical numeric options treat nil/false as absence, except bias.
      # Explicit false is meaningful for the boolean parameters.
      supplied.delete_if do |key, value|
        key != :estimate_bias && (value.nil? || (value == false && !BOOLEAN_PARAMETERS.include?(key)))
      end
      CONFIG_PARAMETERS.each do |parameter, key|
        next if supplied.key?(parameter)
        value = ToolCompaction.setting(key, nil)
        supplied[parameter] = value unless value.nil?
      end
      ENV_PARAMETERS.each do |parameter, key|
        supplied[parameter] = ENV[key] if !supplied.key?(parameter) && ENV.key?(key)
      end
      supplied
    end

    def policy(**options)
      compute_policy(resolve_parameters(options))
    end

    # Pure calculation: no environment, config or historical state lookups.
    # Derive defaults in dependency order, preserving the original anchors,
    # operating target, physical guard and retirement policy.
    def compute_policy(supplied)
      calculate_policy(supplied, calibrated: false)
    end

    # Only for adjustments to an already validated configuration. An
    # infeasible learned correction is not a configuration error.
    def compute_calibrated_policy(supplied)
      calculate_policy(supplied, calibrated: true)
    end

    def calculate_policy(supplied, calibrated:)
      window = Integer(supplied.fetch(:context_tokens, 130_000))
      raise ArgumentError, 'context_tokens must be positive' unless window.positive?
      rounds, share = interpolate(RETENTION_ANCHORS, window)
      trigger, recover, gain = interpolate(SETTLEMENT_ANCHORS, window)
      trigger = Float(supplied.fetch(:trigger_ratio, trigger))
      recover = Float(supplied.fetch(:recover_ratio, recover))
      gain = Float(supplied.fetch(:gain_ratio, gain))
      hard = Float(supplied.fetch(:hard_ratio, 0.98))
      emergency_recover = Float(supplied.fetch(:emergency_recover_ratio, 0.80))
      unless 0 < recover && recover < trigger && trigger <= hard && hard < 1 &&
             recover <= emergency_recover && emergency_recover < hard && 0 < gain && gain <= 1
        raise ArgumentError, 'invalid projection settlement ratios'
      end
      reserve = Integer(supplied.fetch(:output_reserve, [(window * 0.08).ceil.clamp(512, 8192), window / 4].min))
      bias = Integer(supplied.fetch(:estimate_bias, 0))
      raise ArgumentError, 'estimate_bias outside calibration range' unless (-window / 10..0).cover?(bias)
      # In epoch mode the operating target is a preference, not the physical guard.
      # Keep the older adaptive policy available for controlled comparisons.
      epoch = Integer(supplied.fetch(:epoch_rounds, window >= 100_000 ? 20 : 0))
      raise ArgumentError, 'epoch_rounds must be nonnegative' if epoch.negative?
      # A conservative initial correction, independent of the current tool
      # registry. The fixed uncertainty floor is separate from epoch flexibility.
      cold_overhead = epoch.positive? ? [(window * 0.12).ceil, 16_000].min : [(window * 0.04).ceil, 4096].min
      cold_safety = epoch.positive? ? [(window * 0.08).ceil, 10_000].min : [(window * 0.02).ceil, 4096].min
      overhead = Integer(supplied.fetch(:request_overhead_tokens, cold_overhead))
      safety = Integer(supplied.fetch(:safety_margin, cold_safety))
      calibration_window = Integer(supplied.fetch(:calibration_window, 4))
      raise ArgumentError, 'calibration_window must be nonnegative' if calibration_window.negative?
      ceiling = window - reserve - safety
      # Leave 15% of the safe input ceiling for epoch growth, independently
      # of the uncertainty margin and generation reserve. Adaptive mode keeps
      # its historical hard-target semantics.
      preferred = Integer(supplied.fetch(:input_target, epoch.positive? ? (ceiling * 85 / 100) : window))
      raise ArgumentError, 'input_target must be positive' unless preferred.positive?
      capacity = (epoch.positive? ? ceiling : [preferred, window - reserve].min - safety) - overhead - bias
      raise ArgumentError, 'invalid capacity or reserves' unless [reserve, overhead, safety].min >= 0
      # Do not manufacture a positive capacity by clipping an impossible
      # correction. Keep the last valid policy at the calibration boundary.
      return nil if calibrated && (capacity <= 0 || ceiling <= 0)
      raise ArgumentError, 'invalid capacity or reserves' unless capacity.positive?
      operating = [[preferred, ceiling].min - overhead - bias, capacity].min.clamp(0, capacity)
      rounds = Integer(supplied.fetch(:recent_rounds, rounds.round))
      suffix = Integer(supplied.fetch(:recent_tokens, (capacity * share).ceil))
      reasoning = Integer(supplied.fetch(:reasoning_tokens, capacity / 5))
      # Explicit allocations were checked against the initial policy. Treat
      # them as upper bounds for a smaller learned history capacity, and
      # restore them automatically if the capacity grows again.
      if calibrated
        suffix = [suffix, capacity].min
        reasoning = [reasoning, capacity].min
      end
      chars = Integer(supplied.fetch(:max_chars, (window / 100).clamp(256, 1200)))
      raise ArgumentError, 'invalid working set or receipt size' unless rounds >= 1 && (0..capacity).cover?(suffix) &&
        (0..capacity).cover?(reasoning) && chars >= 64
      # Existing chats must be replayed with the policy that generated their pt.
      # These defaults apply to new conversations; pin the previous policy
      # explicitly when reconstructing an older transcript.
      receipt_mode = supplied.fetch(:receipt_mode, 'bounded').to_s
      receipt_bytes = Integer(supplied.fetch(:receipt_bytes, 512))
      raise ArgumentError, 'invalid receipt mode or byte budget' unless Retention::MODES.include?(receipt_mode) && receipt_bytes >= 64
      retirement = supplied.fetch(:receipt_retirement, true).to_s.downcase
      raise ArgumentError, 'invalid receipt_retirement flag' unless %w[1 true yes 0 false no].include?(retirement)
      retirement = %w[1 true yes].include?(retirement)
      receipt_high = Float(supplied.fetch(:receipt_high_ratio, 0.25))
      receipt_low = Float(supplied.fetch(:receipt_low_ratio, 0.125))
      unless 0 <= receipt_low && receipt_low < receipt_high && receipt_high < 1
        raise ArgumentError, 'invalid receipt retirement ratios'
      end
      {capacity: capacity, context: window, reserve: reserve, bias: bias, overhead: overhead, safety: safety,
       hard: (capacity * hard).floor, emergency_recover: (capacity * emergency_recover).floor, trace: %w[1 true yes].include?(supplied.fetch(:trace, true).to_s.downcase),
       trigger: (capacity * trigger).floor, recover: (capacity * recover).floor, gain: (capacity * gain).ceil,
       recent_rounds: rounds, recent_tokens: suffix, reasoning: reasoning, chars: chars,
       epoch_rounds: epoch, input_target: preferred, operating: operating, input_ceiling: ceiling, calibration_window: calibration_window,
       receipt_mode: receipt_mode, receipt_bytes: receipt_bytes, receipt_retirement: retirement,
       receipt_high_ratio: receipt_high, receipt_low_ratio: receipt_low}
    end
  end
end
