require 'json'
require 'digest'

module Chat
  module ContextProjection
    # Observational only: no prompt contents, no changes to chat meta or policy.
    # Compare complete message fingerprints, not an assumed provider tokenizer.
    module Diagnostics
      extend self
      LIMIT = 16
      def enabled?
        ENV.fetch('SCOUT_CONTEXT_PROJECTION_DIAGNOSTICS', '1') != '0'
      end

      def digest(value)
        Digest::SHA256.hexdigest(value.to_json)
      end

      def snapshot(value)
        envelope = nil
        if value.is_a?(Array)
          rows = value
          shape = 'array'
        elsif value.is_a?(Hash) && (key = value.keys.find { |k| %w[messages input].include?(k.to_s) && value[k].is_a?(Array) })
          rows = value[key]
          shape = key.to_s
          envelope = digest(value.reject { |k, _| k == key })
        else
          rows = [value]
          shape = 'opaque'
        end
        {shape: shape, envelope: envelope, rows: rows.map { |m|
          json = m.to_json
          {hash: Digest::SHA256.hexdigest(json), bytes: json.bytesize,
           role: m.is_a?(Hash) ? (ContextProjection.field(m, :role) || ContextProjection.field(m, :type)).to_s : m.class.name,
           fields: m.is_a?(Hash) ? m.map { |k, v| [k.to_s, digest(v)] }.to_h : {}}
        }}
      end

      def compare(old, new_view)
        return {comparison: 'first'} unless old
        a, b = old[:rows], new_view[:rows]
        n = 0
        n += 1 while n < [a.size, b.size].min && a[n][:hash] == b[n][:hash]
        x, y = a[n], b[n]
        fields = if x && y
          (x[:fields].keys | y[:fields].keys).select { |k| x[:fields][k] != y[:fields][k] }
        else
          []
        end
        {comparison: 'previous', shape: new_view[:shape], previous_messages: a.size, messages: b.size,
         common_messages: n, common_message_json_bytes: b.take(n).sum { |m| m[:bytes] },
         change: n == a.size ? (n == b.size ? 'identical' : 'append') : (n == b.size ? 'truncate' : 'rewrite'),
         first_changed_index: n < a.size ? n : nil, previous_role: x && x[:role], current_role: y && y[:role],
         changed_fields: fields, shape_changed: old[:shape] != new_view[:shape],
         envelope_changed: old[:envelope] != new_view[:envelope]}
      end

      def breakdown(rows)
        result = Hash.new(0)
        rows.each do |m|
          cost = ContextProjection.size([m])
          role = ContextProjection.role(m)
          if role == 'reasoning_only'
            result[:reasoning] += cost
          elsif cost.positive?
            without = m.except(:_reasoning, '_reasoning', *THOUGHT)
            thought = [cost - ContextProjection.size([without]), 0].max
            result[:reasoning] += thought
            category = if ContextProjection.field(m, :compacted)
              :receipt
            elsif role == 'function_call_output'
              :tool_result
            elsif role == 'function_call'
              :tool_call
            elsif role == 'assistant'
              :assistant
            else
              :other
            end
            result[category] += cost - thought
          end
        end
        result
      end

      def streams
        state = Thread.current.thread_variable_get(:scout_projection_diagnostics)
        if !state || state[:pid] != Process.pid
          state = {pid: Process.pid, streams: {}}
          Thread.current.thread_variable_set(:scout_projection_diagnostics, state)
        end
        state[:streams]
      end

      def emit(kind, data)
        Log.medium("Context projection #{kind}: #{JSON.generate(data)}")
      end

      # Strategy-local diagnostics. The projected prefix is not a provider
      # payload. In particular we neither resolve tools nor hash executable
      # bindings here. Actual usage comes from the preceding inference meta.
      def observe(save_file, view, plan, observation = nil)
        return unless enabled?
        stream = save_file.to_s.empty? ? nil : digest(save_file.to_s)
        store = streams
        old = stream && store.delete(stream)
        projected = snapshot(view)
        events = plan[:events] || []
        prior_events = old && old[:events]
        common_events = 0
        if prior_events
          common_events += 1 while common_events < [events.size, prior_events.size].min && events[common_events] == prior_events[common_events]
        end
        id = {stream: stream && stream[0, 12], sequence: old ? old[:sequence] + 1 : 1, pid: Process.pid}
        emit('prefix', id.merge(stage: 'projected_history', internal: compare(old && old[:projected], projected),
                                serialized: nil, tools_digest: nil, tools_changed: nil,
                                event_count: events.size, common_events: prior_events ? common_events : nil,
                                historical_events_changed: prior_events ? common_events < prior_events.size : nil,
                                new_events_count: events.size - common_events,
                                new_events: events.drop(common_events).last(4),
                                comparison_available: !stream.nil?))
        if observation && (!old || old[:last_inference_id] != observation[:inference_id])
          usage(id, observation)
        end
        if stream
          store[stream] = {sequence: id[:sequence], projected: projected, events: events,
                           last_inference_id: observation && observation[:inference_id]}
          store.shift while store.size > LIMIT
        end
      rescue StandardError => e
        emit('diagnostics_error', {stage: 'projection', error_class: e.class.name})
      end

      def usage(id, observation)
        actual, cached, completion = observation.values_at(:prompt_tokens, :cached_tokens, :completion_tokens)
        window, reserve, ceiling, estimate = observation.values_at(:configured_context, :output_reserve, :input_ceiling, :input_est)
        # A legacy-policy observation is real usage but its reconstructed
        # estimate is counterfactual, so do not report an estimation error.
        error = observation[:skipped_reason] == :legacy_policy ? nil : estimate - actual
        emit('usage', id.merge(observation).merge(stage: 'retrospective',
          actual_plus_reserve: actual + reserve,
          actual_plus_completion: completion && actual + completion.to_i,
          reserve_breach: actual + reserve > window,
          context_breach: completion && actual + completion.to_i > window,
          estimated_safety_ceiling_breach: actual > ceiling,
          uncached_tokens: cached && [actual - cached.to_i, 0].max,
          estimate_error: error))
      end
    end
  end
end
