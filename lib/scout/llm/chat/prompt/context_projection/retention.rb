module Chat
  module ContextProjection
    # Settlement-only policy. The canonical chat is never changed. Keep the
    # old representation available for reconstructing chats started with it.
    module Retention
      extend self

      MODES = %w[legacy bounded selective].freeze
      PREFIX = "Recorded tool response (historical data)\n".freeze
      NOTICE = {role: :system, content: 'Context projection: historical tool responses may be shortened or omitted. The original conversation remains intact. Absence from the projected history does not imply a call never ran.'}.freeze
      OUTCOME = %w[error exception is_error status success ok exit_status].freeze
      RESULT_FIELDS = (%w[id revision changed] + OUTCOME + %w[path source job]).freeze
      ARGUMENT_PRIORITY = %w[id path source directory].freeze
      CALL_IDENTITIES = %w[id call_id tool_use_id].freeze

      def bytes(row)
        PREFIX.bytesize + JSON.generate(row).bytesize
      end

      # Fit the entire rendered record, including JSON escaping and wrapper.
      # An oversized mandatory identity or diagnostic is a soft-limit exception.
      def put(row, key, value, limit, parent: nil)
        candidate = parent ? row.merge(parent => (row[parent] || {}).merge(key => value)) : row.merge(key => value)
        return false if bytes(candidate) > limit
        row.replace(candidate)
        true
      end

      def excerpt(value, limit)
        text = value.is_a?(String) ? value : JSON.generate(value)
        # byteslice can cut a UTF-8 character in half.
        text.byteslice(0, limit).to_s.scrub('')
      end

      def fit_excerpt(row, key, value, limit, parent: nil)
        text = value.is_a?(String) ? value : JSON.generate(value)
        # Bound the search by the total record budget, not the output size.
        low, high = 1, [text.length, limit].min
        best = nil
        while low <= high
          mid = (low + high) / 2
          part = text[0, mid]
          candidate = parent ? row.merge(parent => (row[parent] || {}).merge(key => {'excerpt' => part})) : row.merge(key => part)
          if bytes(candidate) <= limit
            best = candidate
            low = mid + 1
          else
            high = mid - 1
          end
        end
        row.replace(best) if best
        !best.nil?
      end

      def error_present?(value)
        !(value.nil? || value == false || value == '')
      end

      def failed?(result)
        details = ContextProjection.object(result['content']) || {}
        [result, details].any? do |h|
          %w[error exception is_error].any? { |key| error_present?(h[key]) } ||
            h['success'] == false || h['ok'] == false ||
            (h.key?('exit_status') && h['exit_status'].to_s != '0') ||
            %w[failed failure error exception].include?(h['status'].to_s.downcase)
        end
      end

      # Preserve actionable error/status information even under a tiny budget.
      # This exception is explicit and bounded independently of output length.
      def outcome(value)
        return value if JSON.generate(value).bytesize <= 96
        {'excerpt' => excerpt(value, 96)}
      end

      def receipt(call, result, limit)
        body = result['content']
        details = ContextProjection.object(body)
        row = {'tool' => call['name'], 'call_id' => ContextProjection.identity(call)}.compact
        row['job'] = result['step'] if result['step']
        OUTCOME.each { |key| row[key] = outcome(result[key]) if result.key?(key) }
        # A small result may be a crucial numerical observation or mutation
        # acknowledgement. Retain it completely even if its identity plus
        # result marginally exceeds the budget. The exception is bounded.
        if JSON.generate(body).bytesize <= [limit, 512].min
          row['result'] = body
        elsif !put(row, 'result', body, limit)
          row['result_truncated'] = true
          if details
            # Keep compact outcome and revision fields even if the core is
            # already large. A failure must not look like a success.
            flags = details.slice(*(%w[id revision changed] + OUTCOME)).transform_values { |v| outcome(v) }
            row['result_fields'] = flags unless flags.empty?
            RESULT_FIELDS.each do |key|
              next unless details.key?(key) && !(row['result_fields'] || {}).key?(key)
              put(row, key, details[key], limit, parent: 'result_fields')
            end
          end
        end

        args = ContextProjection.object(call['arguments']) || {}
        # Concrete targets first. A short intent can preserve the purpose of
        # an operation whose actual arguments (e.g. code) do not fit. Reserve
        # some space for the result rather than copying all input arguments.
        arg_limit = row['result_truncated'] ? bytes(row) + [limit - bytes(row), 0].max / 2 : limit
        ARGUMENT_PRIORITY.each do |key|
          next unless args.key?(key)
          put(row, key, args[key], arg_limit, parent: 'arguments')
        end
        if args['intent'].is_a?(String)
          intent_limit = [arg_limit, bytes(row) + 128].min
          unless put(row, 'intent', args['intent'], intent_limit, parent: 'arguments')
            fit_excerpt(row, 'intent', args['intent'], intent_limit, parent: 'arguments')
          end
        end
        (args.keys.sort - ARGUMENT_PRIORITY - ['intent']).each do |key|
          put(row, key, args[key], arg_limit, parent: 'arguments')
        end
        if row['result_truncated'] && body && bytes(row) < limit
          fit_excerpt(row, 'excerpt', body, limit)
        end
        {role: :user, compacted: true, content: PREFIX + JSON.generate(row)}
      end

      def canonical(value)
        case value
        when Hash
          value.keys.sort_by(&:to_s).to_h { |key| [key.to_s, canonical(value[key])] }
        when Array
          value.map { |v| canonical(v) }
        else
          value
        end
      end

      # A repeated query or identical acknowledgement is NOT sufficient.
      # Require execution timestamps and the entire call and result envelopes.
      # For a durable job, allow different call IDs only if the job, timing and
      # all other fields match. Without a job, require the same call ID too.
      # This deliberately does not infer read-only behaviour from tool names.
      def duplicate_key(call, result)
        id = ContextProjection.identity(call).to_s
        return nil if failed?(result) || call['name'].to_s.empty? || id.empty? ||
                      ContextProjection.identity(result).to_s != id ||
                      result['start_timestamp'].to_s.empty? || result['timestamp'].to_s.empty?
        if result['step'].to_s.empty?
          key = ['call', call, result]
        else
          key = ['job', call.reject { |k, _| CALL_IDENTITIES.include?(k) },
                 result.reject { |k, _| CALL_IDENTITIES.include?(k) }]
        end
        Digest::SHA256.hexdigest(JSON.generate(canonical(key)))
      end

      # New representation options are considered only for complete historical
      # groups. Never remove a pair if any native reasoning is being retained.
      # Preserve an exact pair when a receipt would make it larger.
      def shorten(round, keep_thought, limit, mode:, representatives:, additions:, counts:, referenced:)
        p = ContextProjection
        return round.view unless round.complete
        edits = {}
        preserve_owners = keep_thought && round.raw.any? { |m| p.field(m, :_round) }
        if preserve_owners
          packets = round.raw.filter_map { |m| p.field(m, :_reasoning) }
          return round.view unless packets.all? { |packet| p.textual_packet?(packet) }
        end
        round.pairs.each do |finish, start, call, result|
          fingerprint = duplicate_key(call, result) if mode == 'selective'
          representative = fingerprint && (representatives[fingerprint] || additions[fingerprint])
          id = p.identity(call).to_s
          removable = !keep_thought || (round.thought.zero? && !preserve_owners)
          if representative && removable && !id.empty? &&
             (representative == id || !referenced.call(id, round.raw[start], round.raw[finish]))
            edits[start] = edits[finish] = nil
            counts[:removed] += 1
            next
          end
          rec = receipt(call, result, limit)
          if preserve_owners
            m = round.raw[finish]
            key = m.key?(:content) ? :content : 'content'
            replacement = m.merge(key => result.slice('id','call_id','tool_use_id','name').merge('content' => rec[:content]).to_json)
            if p.message_size(replacement) < round.raw_cost(finish)
              edits[finish] = replacement
              counts[:embedded_receipts] += 1
              counts[:receipt_est] += p.size([rec])
            else
              counts[:exact] += 1
            end
          elsif round.raw_cost(start) + round.raw_cost(finish) - p.message_size(rec) >= 8
            edits[start] = nil
            edits[finish] = rec
            counts[:receipts] += 1
            counts[:receipt_est] += p.size([rec])
          else
            counts[:exact] += 1
          end
          counts[:oversized_receipts] += 1 if (edits[finish] && rec[:content].bytesize > limit)
          # A representative is present in this candidate, either exact or as
          # a receipt. It is not made available to later settlements until commit.
          additions[fingerprint] = id if fingerprint && !representative && !id.empty?
        end
        round.raw.each_with_index.filter_map do |m, i|
          next edits[i] if edits.key?(i)
          next m if keep_thought
          next if p.role(m) == 'reasoning_only'
          copy = m.except(*TAGS)
          if p.role(m) == 'assistant' && m.keys.intersect?(THOUGHT)
            copy = copy.except(*THOUGHT)
            next if p.field(copy, :content).to_s.empty? && !p.field(copy, :tool_calls) && !p.field(copy, :function_call)
          end
          copy
        end
      end
    end
  end
end
