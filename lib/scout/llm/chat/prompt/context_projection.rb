require 'json'
require 'digest'
require_relative 'epoch_tool_compactation'
require_relative 'context_projection_diagnostics'
require_relative 'context_projection_calibration'
require_relative 'context_projection_retention'
require_relative 'context_projection_retirement'

module Chat
  module ContextProjection
    extend self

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
    TAGS = %i[_round _round_size _reasoning].flat_map { |k| [k, k.to_s] }.freeze
    THOUGHT = %i[reasoning_content reasoning reasoning_details].flat_map { |k| [k, k.to_s] }.freeze
    NOTICE = {role: :system, content: "Context projection: historical tool responses below record calls that already ran. Use their call or job identifiers to recover full results."}.freeze
    FIELDS = %w[id revision changed status success ok error exception path source job].freeze

    LEGACY_OPTIONS = (ToolCompaction::SETTINGS.keys + %i[immediate_share small_result_tokens initial_tool_tokens output_envelope]).freeze

    def interpolate(anchors, window)
      low = anchors.reverse.find { |row| row.first <= window } || anchors.first
      high = anchors.find { |row| row.first >= window } || anchors.last
      t = low == high ? 0 : Math.log(window.to_f / low.first) / Math.log(high.first.to_f / low.first)
      low.drop(1).zip(high.drop(1)).map { |a, b| a + t * (b - a) }
    end

    def policy(context_tokens: nil, input_target: nil, output_reserve: nil, request_overhead_tokens: nil,
               reasoning_tokens: nil, recent_rounds: nil, recent_tokens: nil, max_chars: nil,
               safety_margin: nil, estimate_bias: 0, trace: nil,
               trigger_ratio: nil, recover_ratio: nil, hard_ratio: nil,
               emergency_recover_ratio: nil, gain_ratio: nil, epoch_rounds: nil, calibration_window: nil,
               receipt_mode: nil, receipt_bytes: nil, receipt_retirement: nil,
               receipt_high_ratio: nil, receipt_low_ratio: nil, **legacy)
      trace= true
      unknown = legacy.keys - LEGACY_OPTIONS
      raise ArgumentError, "Unknown projection options #{unknown.inspect}" unless unknown.empty?
      window = Integer(context_tokens || ToolCompaction.setting(:tool_context_tokens, 130_000))
      raise ArgumentError, 'context_tokens must be positive' unless window.positive?
      rounds, share = interpolate(RETENTION_ANCHORS, window)
      trigger, recover, gain = interpolate(SETTLEMENT_ANCHORS, window)
      trigger = Float(trigger_ratio || trigger)
      recover = Float(recover_ratio || recover)
      gain = Float(gain_ratio || gain)
      hard = Float(hard_ratio || 0.98)
      emergency_recover = Float(emergency_recover_ratio || 0.80)
      unless 0 < recover && recover < trigger && trigger <= hard && hard < 1 &&
             recover <= emergency_recover && emergency_recover < hard && 0 < gain && gain <= 1
        raise ArgumentError, 'invalid projection settlement ratios'
      end
      reserve = Integer(output_reserve || ToolCompaction.setting(:tool_output_reserve, [(window * 0.08).ceil.clamp(512, 8192), window / 4].min))
      bias = Integer(estimate_bias)
      raise ArgumentError, 'estimate_bias outside calibration range' unless (-window / 10..0).cover?(bias)
      # In epoch mode the operating target is a preference, not the physical guard.
      # Keep the older adaptive policy available for controlled comparisons.
      epoch = Integer(epoch_rounds || ENV.fetch('TOOL_PROJECTION_EPOCH_ROUNDS', window >= 100_000 ? '20' : '0'))
      raise ArgumentError, 'epoch_rounds must be nonnegative' if epoch.negative?
      # A conservative initial correction, independent of the current tool
      # registry. The fixed uncertainty floor is separate from epoch flexibility.
      cold_overhead = epoch.positive? ? [(window * 0.12).ceil, 16_000].min : [(window * 0.04).ceil, 4096].min
      cold_safety = epoch.positive? ? [(window * 0.08).ceil, 10_000].min : [(window * 0.02).ceil, 4096].min
      overhead = Integer(request_overhead_tokens || ToolCompaction.setting(:tool_request_overhead_tokens, cold_overhead))
      safety = Integer(safety_margin || cold_safety)
      calibration_window = Integer(calibration_window || ENV.fetch('TOOL_PROJECTION_CALIBRATION_WINDOW', '4'))
      raise ArgumentError, 'calibration_window must be nonnegative' if calibration_window.negative?
      ceiling = window - reserve - safety
      # Leave 15% of the safe input ceiling for epoch growth, independently
      # of the uncertainty margin and generation reserve. Adaptive mode keeps
      # its historical hard-target semantics.
      preferred = Integer(input_target || ToolCompaction.setting(:tool_input_target, epoch.positive? ? (ceiling * 85 / 100) : window))
      raise ArgumentError, 'input_target must be positive' unless preferred.positive?
      capacity = (epoch.positive? ? ceiling : [preferred, window - reserve].min - safety) - overhead - bias
      operating = [[preferred, ceiling].min - overhead - bias, capacity].min.clamp(0, [capacity, 0].max)
      raise ArgumentError, 'invalid capacity or reserves' unless capacity.positive? && [reserve, overhead, safety].min >= 0
      rounds = Integer(recent_rounds || rounds.round)
      suffix = Integer(recent_tokens || (capacity * share).ceil)
      reasoning = Integer(reasoning_tokens || ToolCompaction.setting(:tool_reasoning_tokens, capacity / 5))
      chars = Integer(max_chars || ToolCompaction.setting(:tool_compaction_max_chars, (window / 100).clamp(256, 1200)))
      raise ArgumentError, 'invalid working set or receipt size' unless rounds >= 1 && (0..capacity).cover?(suffix) &&
        (0..capacity).cover?(reasoning) && chars >= 64
      # Existing chats must be replayed with the policy that generated their pt.
      # These defaults apply to new conversations; pin the previous policy
      # explicitly when reconstructing an older transcript.
      receipt_mode = (receipt_mode || ENV.fetch('TOOL_PROJECTION_RECEIPT_MODE', 'bounded')).to_s
      receipt_bytes = Integer(receipt_bytes || ENV.fetch('TOOL_PROJECTION_RECEIPT_BYTES', '512'))
      raise ArgumentError, 'invalid receipt mode or byte budget' unless Retention::MODES.include?(receipt_mode) && receipt_bytes >= 64
      retirement = receipt_retirement.nil? ? ENV.fetch('TOOL_PROJECTION_RECEIPT_RETIREMENT', 'true') : receipt_retirement
      retirement = retirement.to_s.downcase
      raise ArgumentError, 'invalid receipt_retirement flag' unless %w[1 true yes 0 false no].include?(retirement)
      retirement = %w[1 true yes].include?(retirement)
      receipt_high = Float(receipt_high_ratio || ENV.fetch('TOOL_PROJECTION_RECEIPT_HIGH_RATIO', '0.25'))
      receipt_low = Float(receipt_low_ratio || ENV.fetch('TOOL_PROJECTION_RECEIPT_LOW_RATIO', '0.125'))
      unless 0 <= receipt_low && receipt_low < receipt_high && receipt_high < 1
        raise ArgumentError, 'invalid receipt retirement ratios'
      end
      {capacity: capacity, context: window, reserve: reserve, bias: bias, overhead: overhead, safety: safety,
       hard: (capacity * hard).floor, emergency_recover: (capacity * emergency_recover).floor, trace: %w[1 true yes].include?(trace.to_s.downcase),
       trigger: (capacity * trigger).floor, recover: (capacity * recover).floor, gain: (capacity * gain).ceil,
       recent_rounds: rounds, recent_tokens: suffix, reasoning: reasoning, chars: chars,
       epoch_rounds: epoch, input_target: preferred, operating: operating, input_ceiling: ceiling, calibration_window: calibration_window,
       receipt_mode: receipt_mode, receipt_bytes: receipt_bytes, receipt_retirement: retirement,
       receipt_high_ratio: receipt_high, receipt_low_ratio: receipt_low}
    end

    def field(m, k)
      m[k] || m[k.to_s]
    end

    def role(m)
      field(m, :role).to_s
    end

    def size(messages)
      messages.sum do |m|
        next 0 if role(m) == 'meta'
        # The normalized Scout envelope is already JSON. Avoid escaping it a second time.
        value = field(m, :content)
        extra = m.except(:content, 'content', *TAGS)
        replay = field(m, :_reasoning)
        bytes = (value.is_a?(String) ? value.bytesize : value.to_json.bytesize) + extra.to_json.bytesize
        bytes += replay.to_json.bytesize if replay
        4 + (bytes / 3.5).ceil
      end
    end

    def object(value)
      value = JSON.parse(value) if value.is_a?(String) && value.lstrip.start_with?('{')
      value.transform_keys(&:to_s) if value.is_a?(Hash)
    rescue JSON::ParserError
      nil
    end

    def identity(data)
      data && (data['call_id'] || data['id'] || data['tool_use_id'])
    end

    def receipt(call, result, limit)
      body = result['content']
      details = object(body)
      args = call['arguments']
      row = {'tool' => call['name'], 'call_id' => identity(call),
             'arguments_sha256' => Digest::SHA256.hexdigest(args.to_json)}
      row['job'] = result['step'] if result['step']
      row['arguments'] = object(args)&.select { |k, v| %w[id path source intent].include?(k) && v.to_json.size <= limit }
      if body.to_json.size <= limit
        row['result'] = body
      else
        row['result_fields'] = details.slice(*FIELDS).transform_values { |v|
          v.to_json.size <= limit ? v : {'excerpt' => v.to_s[0, limit]}
        } if details
        row['excerpt'] = body.to_s[0, limit] unless details
      end
      row.merge!(result.slice('error','exception','status','is_error').transform_values { |v| v.to_s.size <= limit ? v : {'excerpt' => v.to_s[0, limit]} })
      {role: :user, compacted: true, content: "Recorded tool response (historical data)\n#{JSON.generate(row.compact)}"}
    end

    Round = Struct.new(:raw, :pairs, :complete, :cost, :thought, :view, :view_cost)

    # Close a group only beyond all overlapping call/output and native ownership spans.
    # A missing or ambiguous identity pins its protocol span conservatively.
    def ownership(canonical)
      owners = {}.compare_by_identity
      round = nil
      canonical.each_with_index do |message, index|
        case role(message)
        when 'meta'
          round = index
        when 'assistant', 'function_call', 'function_call_output', 'image', 'reasoning_only'
          owners[message] = round if round
        else
          round = nil
        end
      end
      owners
    end

    def rounds(messages, owners = ownership(messages))
      pending = {}
      endings = {}
      matched = {}
      messages.each_with_index do |m, i|
        kind = role(m)
        next unless %w[function_call function_call_output].include?(kind)
        data = object(field(m, :content))
        id = identity(data)
        if kind == 'function_call_output' && data && id.to_s.empty? && pending.size == 1
          key, entries = pending.first
          id = key if entries.size == 1 && entries.first.first == i - 1
        end
        if kind == 'function_call'
          pending[id] ||= []
          pending[id] << [i, data]
          endings[i] = messages.size - 1
        elsif data && id && pending[id]&.size == 1
          start, call = pending.delete(id).first
          endings[start] = i
          matched[i] = [start, call, data]
        end
      end
      groups = []
      start = 0
      finish = -1
      messages.each_with_index do |m, i|
        finish = [finish, endings.fetch(i, i)].max
        following = messages[i + 1]
        owner = field(m, :_round)
        next if following && owners.key?(m) && owners[m] == owners[following]
        next if i < finish || (owner && following && owner == field(following, :_round))
        if following && !owner && !field(following, :_round)
          next if role(m) == 'meta' || (role(m) == 'assistant' && role(following) == 'function_call' &&
                                      !owners.key?(m) && !owners.key?(following))
        end
        raw = messages[start..i]
        pairs = (start..i).filter_map do |output_index|
          match = matched[output_index]
          next unless match
          call_index, call, output = match
          [output_index - start, call_index - start, call, output]
        end
        complete = raw.count { |x| %w[function_call function_call_output].include?(role(x)) } == pairs.size * 2
        raw.chunk { |x| field(x, :_round) }.each do |_, packet|
          declared = field(packet.first, :_round_size)
          complete = false if declared && declared != packet.size
        end
        cost = size(raw)
        thought = raw.sum { |x|
          replay = field(x, :_reasoning)
          bytes = replay ? replay.to_json.bytesize : 0
          bytes += field(x, :content).to_s.bytesize if role(x) == 'reasoning_only'
          bytes += x.slice(*THOUGHT).to_json.bytesize if x.keys.intersect?(THOUGHT)
          (bytes / 3.5).ceil
        }
        groups << Round.new(raw, pairs, complete, cost, thought, raw, cost)
        start = i + 1
      end
      groups
    end

    def textual_packet?(state)
      state.is_a?(Hash) && (state.keys.map(&:to_s) - %w[reasoning_content reasoning]).empty?
    end

    def shorten(round, keep_thought, chars)
      return round.view unless round.complete
      edits = {}
      preserve_owners = keep_thought && round.raw.any? { |m| field(m, :_round) }
      if preserve_owners
        packets = round.raw.filter_map { |m| field(m, :_reasoning) }
        return round.view unless packets.all? { |packet| textual_packet?(packet) }
      end
      round.pairs.each do |finish, start, call, result|
        rec = receipt(call, result, chars)
        if preserve_owners
          # The serializer binds a textual assistant replay packet to the original
          # assistant and calls. Only the tool's returned body may be shortened.
          m = round.raw[finish]
          key = m.key?(:content) ? :content : 'content'
          edits[finish] = m.merge(key => result.slice('id','call_id','tool_use_id','name').merge('content' => rec[:content]).to_json)
          next
        end
        edits[start] = nil
        edits[finish] = rec
      end
      round.raw.each_with_index.filter_map do |m, i|
        next edits[i] if edits.key?(i)
        next m if keep_thought
        next if role(m) == 'reasoning_only'
        copy = m.except(*TAGS)
        if role(m) == 'assistant' && m.keys.intersect?(THOUGHT)
          copy = copy.except(*THOUGHT)
          next if field(copy, :content).to_s.empty? && !field(copy, :tool_calls) && !field(copy, :function_call)
        end
        copy
      end
    end

    class Planner
      include ReceiptRetirement

      attr_reader :total, :reviews, :frontier, :events, :pressure
      def initialize(policy)
        @p = policy
        @total = @reviews = @frontier = 0
        @history = []
        @costs = [0]
        @thoughts = [0]
        @bursts = []
        @inferences = []
        @announced = false
        @events = []
        @representatives = {}
        @pressure = nil
        @next_epoch = @p[:epoch_rounds] if @p[:epoch_rounds].positive?
        @last_epoch_review = @last_epoch_settlement = nil
      end

      def update_policy(policy)
        @p = policy
      end

      def append(round)
        @history << round
        @total += round.cost
        @costs << @costs.last + round.cost
        @thoughts << @thoughts.last + round.thought
        inference = round.raw.any? { |m| %w[assistant function_call function_call_output reasoning_only].include?(ContextProjection.role(m)) }
        if inference
          @inferences << @history.size - 1
          @bursts << round.cost
          @bursts.shift if @bursts.size > 24
        end
        review(round, inference)
      end

      # An inference can return no owner messages. A later request at the same
      # logical position may still need the physical guard after learning pt.
      def recheck_capacity
        review(@history.last, false) if @total > @p[:capacity] && @history.any?
      end

      def review(round, inference)
        # Preserve the ordinary planner and its acceptance criteria. Secondary
        # retirement runs only at a review, an existing rewrite or a last-resort
        # capacity failure. Capture the due boundary before the clock advances.
        due = @p[:epoch_rounds].positive? && inference && @inferences.size >= @next_epoch
        reviews_before = @reviews
        review_history(round, inference)
        review_receipts(boundary: due || @reviews > reviews_before)
      end

      def review_history(round, inference)
        return append_epoch(round, inference) if @p[:epoch_rounds].positive?

        p90 = @bursts.sort[(@bursts.size * 0.9).ceil - 1].to_i
        forecast = [p90, @p[:capacity] / 12].min
        return if @total + forecast < @p[:trigger]
        last = @history.size - 1
        # Both minima must be met. Prefix sums make the token boundary independent of tool count.
        by_tokens = @costs.bsearch_index { |n| n > @costs.last - @p[:recent_tokens] }
        boundary = [(@inferences[-@p[:recent_rounds]] || 0), (by_tokens || @costs.size) - 1, last].min
        @pressure = {at_round: last, before: @total, forecast: forecast, boundary: boundary,
                     trigger: @p[:trigger], hard: @p[:hard], recover: @p[:recover],
                     emergency_recover: @p[:emergency_recover], capacity: @p[:capacity], attempts: []}

        if @total > @p[:capacity]
          # Excerpting an oversized *new* output can avoid changing the cached
          # historical prefix altogether. Never preview an already previewed round.
          preview(round) if round.complete && round.cost > @p[:capacity] / 3
          return if @total <= @p[:capacity]

          plan = overflow_plan(boundary, @inferences.last || last)
          if @total - plan[:saved] > @p[:capacity] && round.complete && round.view.equal?(round.raw)
            # Even relaxing the older working set is insufficient. Try the active
            # result before committing an otherwise unnecessary historical rewrite.
            preview(round)
            return if @total <= @p[:capacity]
            plan = overflow_plan(boundary, @inferences.last || last)
          end
          commit_settlement(plan) if plan[:saved].positive?
          return
        end

        # Within capacity a rewrite must pay for its cache invalidation. Do not
        # commit tiny gains simply because forecast or hard pressure is high.
        urgent = @total >= @p[:hard]
        plan = settlement_plan(boundary, @p[:recover], emergency: false, urgent: urgent)
        if plan[:saved] < @p[:gain] && urgent && plan[:blocked]
          # Relax older deliberation only within the ordinary protected boundary.
          # Both alternatives are plans, not edits to the already emitted prefix.
          relaxed = settlement_plan(boundary, @p[:recover], emergency: false, urgent: true, relax_reasoning: true)
          plan = relaxed if relaxed[:saved] > plan[:saved]
        end
        commit_settlement(plan) if plan[:saved] >= @p[:gain]
      end

      # Estimate the growth of a complete working interval, not a single burst.
      # Keep large observed rounds in the mean; a modest reserve covers variation.
      # Calibration still protects against tokenization error independently.
      def epoch_growth
        return 0 if @bursts.empty?
        (@bursts.sum.to_f / @bursts.size * @p[:epoch_rounds] * 1.10).ceil
      end

      def epoch_target(growth)
        # Aim for the *middle* of the epoch near the soft operating target,
        # and its end below the calibrated physical guard. A negative target
        # means the desired interval cannot fit even with an empty history.
        [@p[:operating] - (growth / 2.0).ceil, @p[:capacity] - growth].min.clamp(0, @p[:capacity])
      end

      def scheduler
        return {mode: 'adaptive'} unless @p[:epoch_rounds].positive?
        count = @inferences.size
        growth = epoch_growth
        headroom = @p[:capacity] - @total
        remaining = [@next_epoch - count, 0].max
        forecast_to_review = (growth.to_f * remaining / @p[:epoch_rounds]).ceil
        settled = @history.take(@frontier).sum(&:view_cost)
        {mode: 'epoch', epoch_rounds: @p[:epoch_rounds], inference_rounds: count,
         next_review: @next_epoch, last_review: @last_epoch_review,
         last_settlement: @last_epoch_settlement,
         rounds_since_settlement: @last_epoch_settlement && count - @last_epoch_settlement,
         rounds_to_review: remaining, growth_samples: @bursts.size,
         epoch_growth: growth, recovery_target: epoch_target(growth),
         settled_history_est: settled, unsettled_history_est: @total - settled,
         history_headroom: headroom, full_epoch_shortfall: [growth - headroom, 0].max,
         forecast_to_review: forecast_to_review,
         forecast_to_review_shortfall: [forecast_to_review - headroom, 0].max}
      end

      # Ordinary reviews take place only at canonical inference-count boundaries.
      # An emergency may reset the schedule but never rewrites an earlier decision.
      def append_epoch(round, inference)
        count = @inferences.size
        due = inference && count >= @next_epoch
        overflow = @total > @p[:capacity]
        return unless due || overflow

        growth = epoch_growth
        target = epoch_target(growth)
        last = @history.size - 1
        by_tokens = @costs.bsearch_index { |n| n > @costs.last - @p[:recent_tokens] }
        boundary = [(@inferences[-@p[:recent_rounds]] || 0), (by_tokens || @costs.size) - 1, last].min
        # A review advances the deterministic clock even when no rewrite is needed.
        if due
          @last_epoch_review = count
          @next_epoch = count + @p[:epoch_rounds]
        end
        minimum = [@p[:gain], [(growth / 2.0).ceil, 1].max].min
        @pressure = {at_round: last, before: @total, forecast: growth, boundary: boundary,
                     trigger: @p[:operating], hard: @p[:capacity], recover: target,
                     emergency_recover: target, capacity: @p[:capacity], attempts: [],
                     inference_rounds: count, epoch_due: due, emergency: overflow,
                     epoch_growth: growth, epoch_target: target, minimum_epoch_gain: minimum}
        if overflow
          # Prefer not to invalidate an already cached prefix for an oversized
          # new result. If it fits after preview, keep the existing epoch clock.
          preview(round) if round.complete && round.cost > @p[:capacity] / 3
          return if @total <= @p[:capacity]
          plan = epoch_overflow_plan(boundary, @inferences.last || last, target)
          if @total - plan[:saved] > @p[:capacity] && round.complete && round.view.equal?(round.raw)
            preview(round)
            return if @total <= @p[:capacity]
            plan = epoch_overflow_plan(boundary, @inferences.last || last, target)
          end
          commit_epoch(plan) if plan[:saved].positive?
          return
        end

        # A soft-target overshoot is allowed until the next review. At a review
        # look one interval ahead, including physical pressure from a dense burst.
        return if @total + growth <= @p[:operating] && @total + growth <= @p[:capacity]
        return if @total <= target
        # When waiting another whole interval is forecast to exceed the guard,
        # do not defer just because the mid-epoch target implies a small gain.
        # Try to recover a meaningful minimum as part of this scheduled review.
        physical_pressure = @total + growth > @p[:capacity]
        if physical_pressure
          target = [target, @total - minimum].min.clamp(0, @p[:capacity])
          @pressure[:epoch_target] = @pressure[:recover] = target
        end
        plan = settlement_plan(boundary, target, emergency: false, urgent: false)
        if @total - plan[:saved] > target
          relaxed = settlement_plan(boundary, target, emergency: false, urgent: false, relax_reasoning: true)
          plan = relaxed if relaxed[:saved] > plan[:saved]
        end
        # A smaller scheduled gain is worthwhile only if it is sufficient to
        # avoid the predicted early emergency. It is not a license for churn.
        fits_interval = physical_pressure && plan[:saved].positive? && @total - plan[:saved] + growth <= @p[:capacity]
        commit_epoch(plan) if plan[:saved] >= minimum || fits_interval
      end

      def epoch_overflow_plan(boundary, active_boundary, target)
        plan = settlement_plan(boundary, target, emergency: true, urgent: false)
        return plan if @total - plan[:saved] <= target
        relaxed = settlement_plan(boundary, target, emergency: true, urgent: false, relax_reasoning: true)
        plan = relaxed if relaxed[:saved] > plan[:saved]
        # Crossing the recent working set is a last resort to fit, not a means
        # of satisfying a forecast. Preserve the active protocol group.
        return plan if @total - plan[:saved] <= @p[:capacity] || active_boundary <= boundary
        extended = settlement_plan(active_boundary, target, emergency: true, urgent: false, relax_reasoning: true)
        extended[:saved] > plan[:saved] ? extended : plan
      end

      def commit_epoch(plan)
        commit_settlement(plan)
        @last_epoch_settlement = @inferences.size
        @next_epoch = @last_epoch_settlement + @p[:epoch_rounds]
      end

      # Choose one coherent emergency epoch. Aim for real headroom; only cross
      # the normal recent-round/token boundary when it is necessary to fit.
      # If the target is unreachable, fitting still takes precedence over gain.
      def overflow_plan(boundary, active_boundary)
        target = @p[:emergency_recover]
        plan = settlement_plan(boundary, target, emergency: true, urgent: false)
        return plan if @total - plan[:saved] <= target

        relaxed = settlement_plan(boundary, target, emergency: true, urgent: false, relax_reasoning: true)
        plan = relaxed if relaxed[:saved] > plan[:saved]
        return plan if @total - plan[:saved] <= @p[:capacity] || active_boundary <= boundary

        # The soft working set is not a hard limit on overflow. As before, the
        # active inference and incomplete protocol spans are not settled.
        extended = settlement_plan(active_boundary, target, emergency: true, urgent: false, relax_reasoning: true)
        extended[:saved] > plan[:saved] ? extended : plan
      end

      # Check the canonical prefix available at this settlement, not future rows.
      # Small or ambiguous identifiers are conservatively protected.
      def referenced_call?(id, call_message, result_message)
        return true if id.length < 8
        @history.any? do |round|
          round.raw.any? do |m|
            !m.equal?(call_message) && !m.equal?(result_message) && m.to_json.include?(id)
          end
        end
      end

      def retention_summary
        totals = Hash.new(0)
        @events.each do |event|
          (event[:retention] || {}).each { |key, value| totals[key] += value }
        end
        {mode: @p[:receipt_mode], receipt_bytes: @p[:receipt_bytes], settled: totals}
      end

      # Pure candidate construction: no mutation of the history, frontier,
      # notice state or token accounting until a candidate has been selected.
      def settlement_plan(boundary, target, emergency:, urgent:, relax_reasoning: false)
        pending = []
        saved = 0
        cursor = @frontier
        first_changed = nil
        blocked = nil
        mode = @p[:receipt_mode]
        representatives = @representatives.dup
        retention = Hash.new(0)
        while cursor < boundary && @total - saved > target
          r = @history[cursor]
          keep = !relax_reasoning && @thoughts.last - @thoughts[cursor] <= @p[:reasoning]
          additions = {}
          counts = Hash.new(0)
          candidate = if mode == 'legacy'
                        ContextProjection.shorten(r, keep, @p[:chars])
                      else
                        Retention.shorten(r, keep, @p[:receipt_bytes], mode: mode,
                                          representatives: representatives, additions: additions,
                                          counts: counts, referenced: method(:referenced_call?))
                      end
          cost = ContextProjection.size(candidate)
          if cost < r.view_cost
            first_changed ||= cursor
            # Include the once-only notice in the planning budget rather than
            # accidentally stopping just above the target or hard capacity.
            if !@announced && pending.empty?
              notice = mode == 'legacy' ? NOTICE : Retention::NOTICE
              candidate = [notice, *candidate]
              cost += ContextProjection.size([notice])
            end
            pending << [r, candidate, cost]
            saved += r.view_cost - cost
            representatives.merge!(additions)
            counts.each { |key, value| retention[key] += value }
          elsif keep && r.thought.positive? && r.raw.any? { |m| ContextProjection.field(m, :_round) }
            blocked = cursor
            break # Never skip a reconsiderable packet and return behind the frontier.
          elsif mode != 'legacy' && r.view.equal?(r.raw)
            # This exact round will be immutable if the plan commits. A failed
            # candidate or a prior preview must not invent a representative.
            representatives.merge!(additions)
            retention[:exact] += r.pairs.size
          end
          cursor += 1
        end
        attempt = {emergency: emergency, urgent: urgent, boundary: boundary, target: target,
                   candidate_gain: saved, minimum_gain: @pressure.fetch(:minimum_epoch_gain, @p[:gain]), blocked_round: blocked,
                   reasoning_relaxed: relax_reasoning, accepted: false}
        @pressure[:attempts] << attempt
        @pressure[:last_attempt] = attempt
        {pending: pending, saved: saved, cursor: cursor, first_changed: first_changed,
         blocked: blocked, attempt: attempt, representatives: representatives, retention: retention}
      end

      def commit_settlement(plan)
        saved, cursor, pending, attempt = plan.values_at(:saved, :cursor, :pending, :attempt)
        return unless saved.positive?
        attempt[:accepted] = true
        @pressure[:last_attempt] = attempt
        @events << {kind: 'settle', at_round: @history.size - 1, frontier_before: @frontier,
                    frontier_after: cursor, first_changed_round: plan[:first_changed], before: @total,
                    after: @total - saved, reclaimed: saved, emergency: attempt[:emergency], urgent: attempt[:urgent],
                    target: attempt[:target], reasoning_relaxed: attempt[:reasoning_relaxed],
                    recent_relaxed: attempt[:boundary] > @pressure[:boundary],
                    notice_inserted: !@announced, changed_rounds: pending.size}
        if @p[:epoch_rounds].positive?
          @events.last.merge!(inference_rounds: @inferences.size, epoch_growth: @pressure[:epoch_growth],
                              headroom_after: @p[:capacity] - (@total - saved),
                              recovery_shortfall: [@total - saved - attempt[:target], 0].max)
        end
        if @p[:receipt_mode] != 'legacy'
          @events.last[:retention] = plan[:retention].dup
          @representatives = plan[:representatives]
        end
        @announced = true
        pending.each { |r, v, c| r.view, r.view_cost = v, c }
        Log.medium("Context projection rewrite: rounds=#{@frontier}...#{cursor} reclaimed=#{saved} emergency=#{attempt[:emergency]}") if @p[:trace]
        @total -= saved
        @frontier = cursor
        @reviews += 1
      end

      # Only ordinary result bodies may be previewed in the active round.
      def preview(r)
        return unless r.view.equal?(r.raw)
        return if r.raw.any? { |m|
          state = ContextProjection.field(m, :_reasoning)
          state && !ContextProjection.textual_packet?(state)
        }
        before = @total
        edits = 0
        view = r.raw.dup
        r.pairs.sort_by { |finish, *_| -ContextProjection.size([view[finish]]) }.each do |finish, _, call, result|
          m = view[finish]
          body = result['content']
          next unless body.is_a?(String) && body.size > @p[:chars]
          excerpt = ContextProjection.receipt(call, result, @p[:chars])[:content]
          excerpt += "\n[Output excerpt]\n" + body[0, @p[:chars] / 2] + "\n[…]\n" + body[-@p[:chars] / 2, @p[:chars] / 2]
          key = m.key?(:content) ? :content : 'content'
          copy = m.merge(key => result.merge('content' => excerpt).to_json)
          gain = ContextProjection.size([m]) - ContextProjection.size([copy])
          next unless gain.positive?
          view[finish] = copy
          edits += 1
          @total -= gain
          r.view_cost -= gain
          break if @total <= @p[:capacity]
        end
        r.view = view
        if edits.positive?
          @events << {kind: 'preview', at_round: @history.size - 1, frontier_before: @frontier,
                      frontier_after: @frontier, first_changed_round: @history.size - 1,
                      before: before, after: @total, reclaimed: before - @total, changed_outputs: edits}
        end
      end

      def finish
        if @total > @p[:capacity]
          # Failure must be diagnosable even though project cannot emit its
          # ordinary plan. Never let diagnostics mask the original exception.
          if Diagnostics.enabled?
            begin
              Diagnostics.emit('capacity_failure', {
                context: @p[:context], capacity: @p[:capacity], projected_history_est: @total,
                input_est: @total + @p[:overhead] + @p[:bias], reserve: @p[:reserve],
                safety: @p[:safety], overhead: @p[:overhead], bias: @p[:bias],
                frontier: @frontier, scheduler: scheduler, last_pressure: @pressure,
                receipt_retirement: receipt_retirement_summary, last_events: @events.last(4),
                projected_categories: Diagnostics.breakdown(@history.flat_map(&:view))})
            rescue StandardError
              # Diagnostics are observational only.
            end
          end
          raise ArgumentError, "Context projection needs #{@total} estimated history tokens; capacity #{@p[:capacity]} after reserves. Dialogue, receipts or active replay exceed the available space."
        end
        @history.flat_map(&:view)
      end
    end

    # Keep protocol grouping in the metadata-free logical view, with ownership
    # derived from the same input. A meta marks the request *before* its owners.
    # Never infer a residual from a future settlement or from the response body.
    def reconstruct(messages, **options)
      base = policy(**options)
      calibration = Calibration.new(base, options)
      p = base
      planner = Planner.new(p)
      history, markers = Calibration.partition(messages)
      groups = rounds(history, ownership(messages))
      position = 0
      groups.each do |round|
        p = calibration.apply(markers.delete(position), planner, p)
        planner.append(round)
        position += round.raw.size
      end
      # A final/orphan meta can be followed by a request with no new rows.
      final_markers = markers.delete(position)
      p = calibration.apply(final_markers, planner, p)
      planner.recheck_capacity if final_markers
      # Markers inside overlapping or incomplete protocol spans are not aligned
      # to a reconstructed request. They must not be used for learning.
      calibration.unaligned(markers.values.flatten(1))
      {planner: planner, policy: p, groups: groups, calibration: calibration}
    end

    def project(messages, save_file: nil, **options)
      return messages if options[:initial_size].to_s == '0'
      replay = reconstruct(messages, **options)
      planner, p, groups, calibration = replay.values_at(:planner, :policy, :groups, :calibration)
      view = Chat.setup(planner.finish)
      residuals = calibration.selected(planner.events.size).map { |sample| sample[:residual] }
      if Diagnostics.enabled?
        begin
          raw_est = groups.sum(&:cost)
          plan = {input_est: [0, planner.total + p[:overhead] + p[:bias]].max,
                  raw_history_est: raw_est, projected_history_est: planner.total,
                  net_reclaimed_est: raw_est - planner.total, setup_view_est: size(view),
                  raw_categories: Diagnostics.breakdown(messages), projected_categories: Diagnostics.breakdown(view),
                  rewrites: planner.reviews, frontier: planner.frontier, rounds: groups.size,
                  previews: planner.events.count { |event| event[:kind] == 'preview' },
                  last_pressure: planner.pressure, capacity: p[:capacity], reserve: p[:reserve],
                  trigger: p[:trigger], recover: p[:recover], hard: p[:hard], gain: p[:gain],
                  emergency_recover: p[:emergency_recover],
                  context: p[:context], input_target: p[:input_target], input_ceiling: p[:input_ceiling],
                  operating_history: p[:operating], scheduler: planner.scheduler,
                  recent_rounds: p[:recent_rounds], recent_tokens: p[:recent_tokens], reasoning_budget: p[:reasoning],
                  overhead: p[:overhead], bias: p[:bias], safety: p[:safety],
                  samples: residuals.size, residual_min: residuals.min, residual_max: residuals.max,
                  residual_median: calibration.median(residuals), calibration: calibration.summary(planner.events.size),
                  physical_headroom_est: p[:capacity] - planner.total,
                  operational_headroom_est: p[:operating] - planner.total}
          plan[:retention] = planner.retention_summary if p[:receipt_mode] != 'legacy'
          plan[:receipt_retirement] = planner.receipt_retirement_summary if p[:receipt_retirement]
          Diagnostics.emit('plan', plan)
          Diagnostics.observe(save_file, view, plan.merge(events: planner.events), calibration.last_observation)
        rescue StandardError => e
          Diagnostics.emit('diagnostics_error', {stage: 'plan', error_class: e.class.name})
        end
      end
      Log.medium("Context projection: window=#{p[:context]} history_capacity=#{p[:capacity]} " \
                 "history_est=#{planner.total} input_est=#{[0, planner.total + p[:overhead] + p[:bias]].max} " \
                 "overhead=#{p[:overhead]} bias=#{p[:bias]} safety=#{p[:safety]} samples=#{residuals.size} " \
                 "rewrites=#{planner.reviews} frontier=#{planner.frontier}")
      view
    end
  end

  def self.context_projection(messages, **options)
    ContextProjection.project(messages, **options)
  end
end
