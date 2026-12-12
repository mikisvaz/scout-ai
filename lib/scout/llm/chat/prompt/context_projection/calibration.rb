module Chat
  module ContextProjection
    # The only observations are ordinary inference meta records in this input.
    # No resolved tool registry, process-local learning or provider callbacks.
    class Calibration
      attr_reader :last_observation

      def initialize(base, supplied)
        @base = base
        # The preferred target is resolved from the initial safety floor.
        # Learning a larger uncertainty margin tightens the safe ceiling, not
        # the configured preference itself. policy clamps operating to fit.
        @supplied = supplied.merge(input_target: base[:input_target])
        @window = base[:calibration_window]
        @explicit_overhead = supplied[:request_overhead_tokens]
        @recent = []
        @seen = {}
        @valid = 0
        @skipped = Hash.new(0)
        @model = nil
      end

      # Job projections carry a provenance marker followed by another chat's
      # inference records. Do not learn from these. A new input turn ends the
      # marked block. Unmarked imported histories require a fresh chat or
      # calibration_window: 0 (their origin is not recoverable from pt alone).
      def self.partition(messages)
        rows = []
        markers = Hash.new { |h, k| h[k] = [] }
        foreign = false
        messages.each do |m|
          if ContextProjection.role(m) == 'meta'
            meta = Chat.parse_meta(ContextProjection.field(m, :content))
            foreign = true if ContextProjection.field(meta, :job)
            markers[rows.size] << [meta, foreign]
          else
            foreign = false if %w[user system].include?(ContextProjection.role(m))
            rows << m
          end
        end
        [rows, markers]
      end

      def median(values)
        return nil if values.empty?
        sorted = values.sort
        (sorted[(sorted.size - 1) / 2] + sorted[sorted.size / 2]) / 2
      end

      def selected(generation)
        return [] if @recent.empty?
        # If the new representation has no measurement yet, keep the same
        # correction that was used immediately before settlement.
        measured_generation = @recent.any? { |sample| sample[:generation] == generation } ? generation : @recent.last[:generation]
        @recent.select { |sample| sample[:generation] == measured_generation }
      end

      def summary(generation)
        used = selected(generation)
        {mode: @window.zero? ? 'fixed' : 'retrospective', window: @window,
         observations: @valid, skipped: @skipped.dup, generation: generation,
         selected_generations: used.map { |sample| sample[:generation] },
         selected_inference_ids: used.map { |sample| sample[:inference_id] },
         selected_residuals: used.map { |sample| sample[:residual] },
         last_inference_id: @last_observation && @last_observation[:inference_id]}
      end

      def unaligned(markers)
        @skipped[:unaligned] += markers.count { |meta, _foreign| ContextProjection.field(meta, :inference_id) }
      end

      def observe(meta, foreign, planner, p)
        id = ContextProjection.field(meta, :inference_id).to_s
        actual = ContextProjection.field(meta, :pt)
        return nil if id.empty? # job, replay-boundary and pre-identity records
        if foreign
          @skipped[:foreign] += 1
          return nil
        end
        if @seen[id]
          @skipped[:duplicate] += 1
          return nil
        end
        @seen[id] = true
        unless actual.is_a?(Integer) && actual.positive?
          @skipped[:invalid_usage] += 1
          return nil
        end

        generation = planner.events.size
        reason = if ContextProjection.field(meta, :projection_sample)
                   :legacy_policy
                 elsif @window.zero?
                   :disabled
                 end
        estimate = [0, planner.total + p[:overhead] + p[:bias]].max
        @last_observation = {inference_id: id, generation: generation,
                             prompt_tokens: actual, completion_tokens: ContextProjection.field(meta, :ct),
                             cached_tokens: ContextProjection.field(meta, :cct),
                             cache_creation_tokens: ContextProjection.field(meta, :cwt),
                             configured_context: p[:context], output_reserve: p[:reserve],
                             input_ceiling: p[:input_ceiling], projected_history_est: planner.total,
                             input_est: estimate, residual: actual - planner.total,
                             calibration_eligible: reason.nil?, skipped_reason: reason}
        if reason
          @skipped[reason] += 1
          return nil
        end

        model = ContextProjection.field(meta, :model).to_s
        if !model.empty? && @model && model != @model
          @recent.clear
          @skipped[:model_transition] += 1
        end
        @model = model unless model.empty?
        @valid += 1
        @recent << @last_observation
        @recent.shift while @recent.size > @window
        @last_observation
      end

      def adjusted(generation)
        values = selected(generation).map { |sample| sample[:residual] }
        return @base if values.empty?
        center = median(values)
        overhead = @explicit_overhead ? Integer(@explicit_overhead) : [center, 0].max
        # A negative correction is bounded and needs a small stable sample.
        bias = if @explicit_overhead
                 @base[:bias]
               elsif values.size >= 4
                 center.clamp(-@base[:context] / 10, 0)
               else
                 0
               end
        # The configured margin is a floor, not the soft operating target.
        # Only the remaining positive residual increases it.
        margin = [@base[:safety], values.max - overhead - bias].max
        # A single-entry cache is sufficient for consecutive identical
        # corrections. It is local to this reconstruction, not the process.
        key = [overhead, margin, bias]
        return @adjustment.last if @adjustment && @adjustment.first == key
        adjusted = ContextProjection.compute_policy(@supplied.merge(request_overhead_tokens: overhead,
                                                                    safety_margin: margin, estimate_bias: bias))
        @adjustment = [key, adjusted]
        adjusted
      end

      # Observe at the request boundary before appending the response. Apply
      # the learned correction only to later requests. Consecutive real meta
      # records at one position represent an inference with no output rows.
      def apply(markers, planner, p)
        previous_request = false
        Array(markers).each do |meta, foreign|
          direct = !foreign && !ContextProjection.field(meta, :inference_id).to_s.empty?
          planner.recheck_capacity if direct && previous_request
          observation = observe(meta, foreign, planner, p)
          if observation
            p = adjusted(planner.events.size)
            planner.update_policy(p)
          end
          previous_request ||= direct
        end
        p
      end
    end
  end
end
