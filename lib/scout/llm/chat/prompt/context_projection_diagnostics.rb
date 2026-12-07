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

      # Called after Chat.prepare_prompt and backend serialization, before dispatch.
      # save_file identifies a conversation, independently of changing tool schemas.
      def request(scope, save_file, prompt, formatted_prompt, tools, plan)
        return unless enabled?
        stream = save_file.to_s.empty? ? nil : digest([scope, save_file.to_s])
        store = streams
        old = stream && store.delete(stream)
        internal = snapshot(prompt)
        serialized = snapshot(formatted_prompt)
        # Preserve definition ordering and names, not merely a set of schemas.
        tools_hash = digest(tools)
        events = plan ? plan[:events] : []
        prior_events = old && old[:events]
        common_events = 0
        if prior_events
          common_events += 1 while common_events < [events.size, prior_events.size].min && events[common_events] == prior_events[common_events]
        end
        id = {stream: stream && stream[0, 12], sequence: old ? old[:sequence] + 1 : 1, pid: Process.pid}
        data = id.merge(internal: compare(old && old[:internal], internal),
                        serialized: compare(old && old[:serialized], serialized),
                        tools_digest: tools_hash[0, 12], tools_changed: old ? old[:tools] != tools_hash : nil,
                        event_count: events.size, common_events: prior_events ? common_events : nil,
                        historical_events_changed: prior_events ? common_events < prior_events.size : nil,
                        new_events_count: events.size - common_events,
                        new_events: events.drop(common_events).last(4),
                        comparison_available: !stream.nil?, previous_prompt_tokens: old && old[:actual],
                        previous_cached_tokens: old && old[:cached])
        emit('prefix', data)
        state = {sequence: id[:sequence], internal: internal, serialized: serialized, tools: tools_hash,
                 events: events, actual: nil, cached: nil}
        if stream
          store[stream] = state
          store.shift while store.size > LIMIT
        end
        {id: id, state: state, estimate: plan && plan[:input_est], context: plan && plan[:context], reserve: plan && plan[:reserve], input_ceiling: plan && plan[:input_ceiling], previous_actual: old && old[:actual], previous_cached: old && old[:cached]}
      rescue StandardError => e
        emit('diagnostics_error', {stage: 'request', error_class: e.class.name})
        nil
      end

      def usage(trace, meta, response, calibration_eligible: nil)
        return unless trace
        usage = response['usage'] || response[:usage] || {}
        details = ContextProjection.field(usage, :prompt_tokens_details) || ContextProjection.field(usage, :input_tokens_details) || {}
        actual = ContextProjection.field(meta, :pt) || ContextProjection.field(usage, :prompt_tokens) || ContextProjection.field(usage, :input_tokens)
        read = ContextProjection.field(usage, :cache_read_input_tokens)
        creation = ContextProjection.field(usage, :cache_creation_input_tokens)
        cached = read || ContextProjection.field(details, :cached_tokens) || ContextProjection.field(meta, :cct)
        # Match the existing Feedback accounting convention for split Anthropic usage.
        actual = actual.to_i + read.to_i + creation.to_i if actual
        actual = nil if actual && actual <= 0
        cached = cached.to_i unless cached.nil?
        trace[:state][:actual] = actual
        trace[:state][:cached] = cached
        est = trace[:estimate]
        completion = ContextProjection.field(meta, :ct) || ContextProjection.field(usage, :completion_tokens) || ContextProjection.field(usage, :output_tokens)
        window, reserve, ceiling = trace.values_at(:context, :reserve, :input_ceiling)
        emit('usage', trace[:id].merge(prompt_tokens: actual, cached_tokens: cached,
          completion_tokens: completion, configured_context: window, output_reserve: reserve,
          actual_plus_reserve: actual && reserve ? actual + reserve : nil,
          actual_plus_completion: actual && completion ? actual + completion.to_i : nil,
          reserve_breach: actual && window && reserve ? actual + reserve > window : nil,
          context_breach: actual && window && completion ? actual + completion.to_i > window : nil,
          estimated_safety_ceiling_breach: actual && ceiling ? actual > ceiling : nil,
          uncached_tokens: actual && cached ? actual - cached : nil,
          cache_creation_tokens: creation, input_est: est, estimate_error: actual && est ? est - actual : nil,
          calibration_eligible: calibration_eligible, previous_prompt_tokens: trace[:previous_actual],
          previous_cached_tokens: trace[:previous_cached],
          cached_delta: cached && trace[:previous_cached] ? cached - trace[:previous_cached] : nil))
      rescue StandardError => e
        emit('diagnostics_error', {stage: 'usage', error_class: e.class.name})
      end
    end
  end
end
