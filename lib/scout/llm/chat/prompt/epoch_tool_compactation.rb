require 'json'
require 'securerandom'

module Chat
  TOOL_COMPACTION_ROLE = :system
  TOOL_COMPACTION_MESSAGE = 'Tool Compaction Record'
  EPOCH_TOOL_COMPACTATION_NOTICE = {
    role: TOOL_COMPACTION_ROLE,
    content: "=== Context Management ===\nOlder tool interactions were shortened or removed. " \
             "Records describe calls that already ran. Use the recorded job to recover an output when available. " \
             "Before quoting values from a missing result, read the saved evidence or its source."
  }.freeze

  module ToolCompaction
    extend self

    # Count limits for this strategy and accepted legacy config names.
    SETTINGS = {
      threshold: :epoch_tool_call_threshold, full: :epoch_full_tool_calls,
      base_compacted: :epoch_compacted_tool_calls, initial_size: :epoch_size,
      epochs_per_increase: :epoch_increment_epochs_per_increase,
      size_increase: :epoch_increment_size_increase,
      repeat_increase: :epoch_increment_repeat_increase,
      configured_max_size: :epoch_increment_max_size,
      compacted_growth_ratio: :epoch_increment_compacted_growth_ratio,
      configured_max_compacted: :epoch_increment_max_compacted_tool_calls
    }.freeze

    def setting(key, default)
      Scout::Config.get(key, :prompt, :context, env: key.to_s.upcase, default: default)
    end

    def policy(context_tokens: nil, immediate_share: nil, max_chars: nil, input_target: nil, output_reserve: nil,
               small_result_tokens: nil, initial_tool_tokens: nil, request_overhead_tokens: nil, reasoning_tokens: nil, output_envelope: nil, trace: nil, **overrides)
      tokens = Integer(context_tokens || setting(:tool_context_tokens, 200_000))
      share = Float(immediate_share || setting(:tool_immediate_share, 0.6))
      chars = Integer(max_chars || setting(:tool_compaction_max_chars, 800))
      raise ArgumentError, 'context_tokens must be positive' unless tokens.positive?
      raise ArgumentError, 'immediate_share must be between 0 and 1 (exclusive)' unless share > 0 && share < 1
      raise ArgumentError, 'max_chars must be at least 32' unless chars >= 32
      unknown = overrides.keys - SETTINGS.keys
      raise ArgumentError, "Unknown tool compaction settings #{unknown.inspect}" unless unknown.empty?

      reserve = Integer(output_reserve || setting(:tool_output_reserve, 4096))
      target = Integer(input_target || setting(:tool_input_target, tokens))
      ceiling = [target, tokens - reserve].min
      raise ArgumentError, 'invalid input target or output reserve' unless reserve >= 0 && ceiling.positive?
      # Tool definitions and provider formatting are expanded after this strategy.
      # Reserve space for them without embedding knowledge of any backend.
      overhead = Integer(request_overhead_tokens || setting(:tool_request_overhead_tokens, ceiling / 5))
      raise ArgumentError, 'request_overhead_tokens must be in [0, input ceiling)' unless (0...ceiling).cover?(overhead)
      # Count-based reviews are opt-in. An explicit epoch size of zero
      # retains its historical meaning of disabling this strategy.
      count = lambda do |key, fallback|
        value = overrides[key] || setting(SETTINGS.fetch(key), fallback)
        [Integer(value), 0].max unless value.nil?
      end
      small = Integer(small_result_tokens || setting(:tool_small_result_tokens, 1100))
      start = Integer(initial_tool_tokens || setting(:tool_initial_tokens, 12000))
      raise ArgumentError, 'tool allocations must be positive' unless small.positive? && start.positive?
      available = ceiling - overhead

      reasoning = Integer(reasoning_tokens ||
                          setting(:tool_reasoning_tokens, available / 3))

      raise ArgumentError, 'reasoning_tokens must be in [0, available prompt budget)' unless (0...available).cover?(reasoning)

      # Ollama forwards additional fields from the Scout tool-output envelope.
      output_envelope = setting(:tool_output_envelope, false) if output_envelope.nil?
      trace = setting(:tool_compaction_trace, false) if trace.nil?
      {output_envelope: %w[1 true yes].include?(output_envelope.to_s.downcase), reasoning_tokens: reasoning, 
       request_overhead_tokens: overhead, trace: %w[1 true yes].include?(trace.to_s.downcase), 
       context_tokens: tokens, output_reserve: reserve, input_target: target, input_ceiling: ceiling, immediate_share: share,
       max_chars: chars, small_result_tokens: small, initial_tool_tokens: start,
       threshold: count.call(:threshold, nil), initial_size: count.call(:initial_size, nil),
       full: count.call(:full, 24), medium_calls: count.call(:configured_max_compacted,
         count.call(:base_compacted, 160))}
    end

    def role(msg)
      (msg[:role] || msg['role']).to_s
    end

    def content(msg)
      msg[:content] || msg['content']
    end

    def payload(msg)
      data = content(msg)
      parsed = JSON.parse(data) if data.is_a?(String)
      parsed if parsed.is_a?(Hash)
    rescue JSON::ParserError
      nil
    end

    def call_id(data)
      (data['call_id'] || data['id'] || data['tool_use_id']).to_s
    end

    Pair = Struct.new(:start, :finish, :position, :call, :output)

    # Output order defines the clock, even when an output is malformed.
    # Unmatched messages never become eligible for compaction.
    def pairs(messages)
      pending = {}
      previous = nil
      position = 0
      completed = []
      messages.each_with_index do |msg, i|
        case role(msg)
        when 'function_call'
          call = payload(msg)
          next unless call
          previous = Pair.new(i, nil, nil, call)
          id = call_id(call)
          (pending[id] ||= []) << previous unless id.empty?
        when 'function_call_output'
          position += 1
          output = payload(msg)
          next unless output
          id = call_id(output)
          if id.empty?
            next unless previous && previous.start == i - 1
            pair = previous
            pending[call_id(pair.call)]&.delete(pair)
          else
            pair = pending[id]&.shift
            next unless pair
          end
          pair.finish = i
          pair.position = position
          pair.output = output
          completed << pair
        end
      end
      completed
    end

    # Add whole fields only. Never turn a partial command, id or path into
    # something the reader might mistake for the original.
    def record(pair, chars)
      args = pair.call['arguments']
      lines = ["# #{Chat::TOOL_COMPACTION_MESSAGE}"]
      used = lines.first.size
      add = lambda do |line|
        if used + line.size + 1 <= chars
          lines << line
          used += line.size + 1
        end
      end
      add.call("Tool: #{pair.call['name']}")
      add.call("Call id: #{call_id(pair.call)}")
      step = pair.output['step']
      add.call("Full output found in job: #{step}") unless step.to_s.empty?
      add.call("Original sizes: arguments #{args.to_json.size} chars, output #{pair.output['content'].to_s.size} chars")
      # Preserve a short result in full when the arguments were the expensive
      # part. Quote tool data and keep data-bearing receipts out of system role.
      output = pair.output['content']
      before = lines.length
      add.call("Result (JSON): #{JSON.generate(output)}") if pair.output.key?('content') && output.to_s.size <= chars
      if before == lines.length && output.is_a?(String) && output.start_with?('{')
        begin
          object = JSON.parse(output)
          if object.is_a?(Hash)
            %w[exception id revision path source].each do |key|
              add.call("Result #{key}: #{JSON.generate(object[key])}") if object.key?(key)
            end
          end
        rescue JSON::ParserError
          # A tool may return ordinary text beginning with a brace.
        end
      end
      result_fields = lines.length > before
      if args.is_a?(Hash)
        args.each do |key, value|
          rendered = case value
                     when Hash, Array then "<omitted, #{value.to_json.size} chars>"
                     when String then value.size <= chars / 4 ? value : "<omitted, #{value.size} chars>"
                     when nil then 'nil'
                     else value.to_s
                     end
          add.call("  #{key}=#{rendered}")
        end
      end
      {role: result_fields ? :user : TOOL_COMPACTION_ROLE, compacted: true, content: lines.join("\n")}
    end

    # Estimate the cost of the same Scout message for inference and chat export.
    def cost(object)
      4 + (JSON.generate(object).bytesize / 2.75).ceil
    end

    # Replay is attached by Backend::Serialization before prompt strategies.
    # These keys describe ownership in Scout and do not reach the provider.
    PRESSURE_PERCENT = 85
    NOTICE_RESERVE = 384
    REPLAY_KEYS = %i[_round _round_size _reasoning].flat_map { |k| [k, k.to_s] }.freeze

    def plain_cost(message)
      return 0 if %w[reasoning_only meta].include?(role(message))
      cost(message.except(*REPLAY_KEYS))
    end

    # Estimate the output passed to the backend without serializing the
    # already-encoded Scout envelope again. Keep arguments conservatively sized.
    def output_cost(pair, policy, output = pair.output)
      fields = policy[:output_envelope] ? output : output.slice('content', 'name')
      cost(fields.merge('role' => 'tool', 'tool_call_id' => call_id(output)))
    end

    # When a completed batch cannot fit even after releasing older tool
    # history, keep the call and a bounded excerpt of its actual tool result.
    # Work on the request copy only. Never present an excerpt as complete JSON.
    def preview_output(pair, limit, repetitions)
      output = pair.output
      return unless output.key?('content')
      body = output['content']
      body = JSON.generate(body) unless body.is_a?(String)
      marker = "\n[... omitted ...]\n"
      remaining = limit - marker.size
      return unless remaining.positive? && body.size > limit
      head = remaining / 2
      excerpt = body[0, head] + marker + body[-(remaining - head), remaining - head]
      lines = ["[Scout: tool completed. Output excerpt from #{body.size} characters.]"]
      if repetitions > 1
        lines << "[Same tool and arguments ran #{repetitions} times consecutively. Inspect the result before retrying.]"
      end
      step = output['step']
      lines << "Full output job: #{step}" if step.is_a?(String) && !step.empty? && step.size <= limit
      lines << excerpt
      output.slice('id', 'call_id', 'tool_use_id', 'name').merge('content' => lines.join("\n"))
    end

    def round_id(message)
      message[:_round] || message['_round']
    end

    # Process packets on the same prefix clock as tool batches. When a tool
    # edit invalidates a packet, free its allocation for subsequent rounds.
    class ReplayWindow
      attr_reader :used, :total, :invalidated, :kept

      def initialize(limit)
        @limit = limit
        @kept = {}
        @used = @total = @invalidated = 0
      end

      def observe(message, space)
        space = space.clamp(0, @limit)
        state = message[:_reasoning] || message['_reasoning']
        if state
          charge = ToolCompaction.cost(state)
          @total += charge
          round = ToolCompaction.round_id(message)
          if round && charge <= space
            @kept[round] = charge
            @used += charge
          end
        end
        return unless @used > space
        target = [space * 3 / 4, @kept.values.last].max.clamp(0, space)
        @used -= @kept.shift.last while @used > target
      end

      def invalidate(round)
        charge = @kept.delete(round)
        return unless charge
        @used -= charge
        @invalidated += charge
      end
    end

    # A record, removal or intervening notice can invalidate an entire
    # native round. Strip all its transient tags before generic formatting.
    def project_reasoning(projected, admitted)
      result = []
      sent = 0
      projected.chunk { |m| m[:_round] || m['_round'] || :ordinary }.each do |round, group|
        if round == :ordinary
          result.concat(group)
          next
        end
        first = group.first
        charge = admitted[round]
        size = first[:_round_size] || first['_round_size']
        if charge && size == group.size
          sent += charge
        else
          group.each do |m|
            next if role(m) == 'reasoning_only'
            copy = m.clone(freeze: false)
            REPLAY_KEYS.each { |key| copy.delete(key) }
            result << copy
          end
          next
        end
        result.concat(group)
      end
      [Chat.setup(result), sent]
    end

    def batches(items, messages = [])
      # Scout can interleave call/result pairs from one inference. An
      # annotated inference is one batch even when its pairs do not overlap.
      round_end = {}
      items.each do |pair|
        owner = messages[pair.start]
        round = owner && (owner[:_round] || owner['_round'])
        round_end[round] = pair.finish if round
      end
      groups = []
      finish = -1
      items.sort_by(&:start).each do |pair|
        groups << [] if pair.start > finish
        groups.last << pair
        owner = messages[pair.start]
        round = owner && (owner[:_round] || owner['_round'])
        finish = [finish, round_end.fetch(round, pair.finish), pair.finish].max
      end
      groups.each { |group| group.sort_by!(&:position) }
    end

    # Select history only at a committed boundary. Charge each record its
    # rendered cost. Prefer complete small results to receipts.
    HistoryCosts = Struct.new(:policy, :sizes, :receipt_cost, :round_for, :round_pairs, :replay)

    def select_history(previous, history, fresh, capacity, available, typical_batch_cost, costs)
      policy, sizes, receipt_cost, round_for, round_pairs, replay = costs.values
      retained = {}.compare_by_identity
      recent = medium = 0
      older = history.last(policy[:medium_calls] + policy[:full])
      candidates = older.reverse.select { |p| previous.key?(p) }

      # Protect compact observations before admitting a burst at the hard
      # input ceiling. Unused protected space can be borrowed immediately.
      fresh_cost = fresh.sum { |p| sizes[p] }

      floor = (capacity * (1 - policy[:immediate_share])).floor

      if fresh_cost <= available
        floor = [floor, available - fresh_cost].min
      end

      candidates.first(policy[:medium_calls]).each do |p|
        next if previous[p] == :record || sizes[p] > policy[:small_result_tokens]
        next if medium + sizes[p] > floor
        retained[p] = :exact
        medium += sizes[p]
      end

      fresh.reverse_each do |p|
        next unless previous.key?(p)
        if previous[p] != :record && recent + medium + sizes[p] <= available
          retained[p] = :full
          recent += sizes[p]
        elsif recent + medium + receipt_cost[p] <= available
          retained[p] = :record
          recent += receipt_cost[p]
        end
      end

      # A large batch must not set aside half the next epoch for future work.
      reserve = [2 * typical_batch_cost, capacity / 4].min
      target = capacity - reserve
      # Keep recovery pointers for a few otherwise unaffordable results.
      pointer_budget = [target - recent - medium, 0].max / 5
      candidates.each do |p|
        next if retained.key?(p) || p.output['step'].to_s.empty?
        next if sizes[p] <= policy[:small_result_tokens] || sizes[p] <= receipt_cost[p]
        next if receipt_cost[p] > pointer_budget
        # The next pass may still preserve the entire native round.
        next if replay.kept.key?(round_for[p]) && previous[p] != :record
        retained[p] = :record
        pointer_budget -= receipt_cost[p]
        medium += receipt_cost[p]
      end

      # Prefer complete replayable rounds when buying additional exact pairs.
      # Already protected observations reduce the incremental price of a round.
      eligible = {}.compare_by_identity
      older.each { |p| eligible[p] = true }
      seen = {}
      candidates.each do |p|
        round = round_for[p]
        next unless round && replay.kept.key?(round) && !seen[round]
        seen[round] = true
        group = round_pairs.fetch(round)
        next unless group.all? { |q| eligible[q] && previous[q] && previous[q] != :record }
        missing = group.reject { |q| retained.key?(q) }
        charge = missing.sum { |q| sizes[q] }
        next if recent + medium + charge > target
        missing.each { |q| retained[q] = :exact }
        medium += charge
      end

      tail = {}.compare_by_identity
      older.last(policy[:full]).each { |p| tail[p] = true }
      candidates.each do |p|
        next if retained.key?(p) || previous[p] == :record
        next unless tail.key?(p) || sizes[p] <= policy[:small_result_tokens]
        next if recent + medium + sizes[p] > target
        if tail.key?(p)
          retained[p] = :full
          recent += sizes[p]
        else
          retained[p] = :exact
          medium += sizes[p]
        end
      end
      candidates.each do |p|
        next if retained.key?(p)
        exact = previous[p] != :record && sizes[p] <= receipt_cost[p]
        charge = exact ? sizes[p] : receipt_cost[p]
        next if recent + medium + charge > target
        retained[p] = exact ? :exact : :record
        medium += charge
      end
      [retained, recent + medium]
    end

    # Full and exact both render the original call and output.
    def projection_changed?(previous, selection)
      return true if previous.size != selection.size
      selection.any? do |pair, state|
        old = previous[pair]
        old.nil? || (old == :record) != (state == :record)
      end
    end

    # Keep one immutable warning at the first gap and a second, bounded
    # checkpoint near the latest edit. Neither depends on live call counts.
    def checkpoint(epoch, position, total, selection, previous)
      changed = previous.keys.select do |p|
        !selection.key?(p) || (selection[p] == :record && previous[p] != :record)
      end
      compacted = 2 * selection.count { |_, state| state == :record }
      removed = 2 * (total - selection.size)
      text = "At this boundary: #{position} completed tool outputs, #{epoch} epochs.\n" \
             "Compacted tool messages: #{compacted}\nRemoved tool messages: #{removed}"
      text = "#{Chat::EPOCH_TOOL_COMPACTATION_NOTICE[:content]}\n#{text}" if epoch == 1
      anchor = epoch == 1 ? changed.map(&:start).min : changed.map(&:start).max
      [anchor, {role: TOOL_COMPACTION_ROLE, content: text}]
    end

    def compact(messages, policy)
      return messages if policy[:initial_size] == 0
      projection_id = SecureRandom.uuid
      items = pairs(messages)
      paired_indices = {}
      sizes = {}.compare_by_identity
      items.each do |p|
        paired_indices[p.start] = paired_indices[p.finish] = true
        sizes[p] = plain_cost(messages[p.start]) + output_cost(p, policy)
      end
      overhead = policy.fetch(:request_overhead_tokens)
      fixed = [0]
      messages.each_with_index do |message, i|
        fixed << fixed.last + (paired_indices[i] ? 0 : plain_cost(message))
      end
      ceiling = policy[:input_ceiling]
      pressure_threshold = (ceiling * PRESSURE_PERCENT + 99) / 100
      batch_input_est = nil
      if fixed.last + overhead > ceiling
        raise ArgumentError, "Tool compaction: fixed prompt estimates #{fixed.last} tokens plus reserved overhead #{overhead}; input ceiling #{ceiling}"
      end
      # Allow for the notice, envelope and rounding. Small prompts that
      # already fit don't need a notice or this reserve.
      replay = ReplayWindow.new(policy.fetch(:reasoning_tokens))
      round_for = {}.compare_by_identity
      items.each { |p| round_for[p] = round_id(messages[p.start]) }
      round_pairs = items.group_by { |p| round_for[p] }
      evictions = {}.compare_by_identity
      epochs = 0
      commit = lambda do |previous, selection, cause, available|
        previous.each do |p, old|
          next if selection[p] && (selection[p] != :record || old == :record)
          replay.invalidate(round_for[p])
          if policy[:trace]
            evictions[p] = " eviction_epoch=#{epochs} eviction_reason=#{cause} available_tool_est=#{available}"
          end
        end
      end
      reserve = NOTICE_RESERVE
      first_checkpoint = latest_checkpoint = nil
      receipts = Hash.new { |h,p| h[p] = record(p, policy[:max_chars]) }.compare_by_identity
      receipt_cost = Hash.new { |h,p| h[p] = cost(receipts[p]) }.compare_by_identity
      costs = HistoryCosts.new(policy, sizes, receipt_cost, round_for, round_pairs, replay)
      active = policy[:initial_tool_tokens]
      pin = used = 0
      reason = :initial
      retained = {}.compare_by_identity
      history = []
      past_volume = 0
      last_growth_at = nil
      batch_costs = []
      typical_batch_cost = 0
      last_review = 0
      groups = batches(items, messages)
      by_finish = groups.to_h { |group| [group.last.finish, group] }
      fresh = []
      previews = {}.compare_by_identity
      previous_call = nil
      repeats = 0
      messages.each_index do |i|
        fixed_here = fixed[i + 1] + overhead
        replay.observe(messages[i], ceiling - fixed_here - reserve)
        fixed_here += replay.used
        group = by_finish[i]
        unless group
          # Replay pressure from ordinary messages at the offset where it
          # first arose. A later tool result must preserve this boundary.
          next if paired_indices[i] || history.empty?
          next if used + fixed_here <= ceiling - (epochs.zero? ? 0 : reserve)
          available = [ceiling - fixed_here - reserve, 0].max
          selection, used = select_history(retained, history.take(history.size - fresh.size), fresh,
                                           [active, available].min, available, typical_batch_cost, costs)
          if projection_changed?(retained, selection)
            reason = :input
            pin = last_review = history.last.position
            epochs += 1
            commit.call(retained, selection, reason, available)
            latest_checkpoint = checkpoint(epochs, pin, history.size, selection, retained)
            first_checkpoint ||= latest_checkpoint
          end
          retained = selection
          next
        end
        fresh = group
        available = [ceiling - fixed_here - reserve, 0].max
        capacity = [active, available].min
        incoming = group.sum { |p| sizes[p] }
        raw_incoming = incoming
        streaks = {}
        group.each do |p|
          signature = [p.call['name'], p.call['arguments']]
          repeats = signature == previous_call ? repeats + 1 : 1
          previous_call = signature
          streaks[p.position] = repeats
        end
        if incoming > available
          group.sort_by { |p| [-sizes[p], p.position] }.each do |p|
            break if incoming <= available
            output = preview_output(p, policy[:max_chars], streaks.fetch(p.position))
            next unless output
            charge = plain_cost(messages[p.start]) + output_cost(p, policy, output)
            next unless charge < sizes[p]
            previews[p] = output
            incoming -= sizes[p] - charge
            sizes[p] = charge
            replay.invalidate(round_for[p])
            available = [ceiling - fixed[i + 1] - overhead - replay.used - reserve, 0].max
          end
          capacity = [active, available].min
        end
        batch_costs << incoming
        batch_costs.shift if batch_costs.size > 5
        typical_batch_cost = batch_costs.sort[(batch_costs.size - 1) / 2]
        candidate = used + incoming
        if candidate > capacity
          # Only completed earlier work earns growth. A single huge new
          # result cannot raise its own allowance. Growth slows with age.
          base = policy[:initial_tool_tokens]
          credit = [past_volume, Integer.sqrt(base * past_volume)].min
          earned = [base + credit, available].min
          if earned > active
            active = earned
            capacity = active
            last_growth_at = group.last.position
          end
        end
        past_volume += raw_incoming

        limit = last_review.zero? ? policy[:threshold] : policy[:initial_size]
        count_due = limit && group.last.position - last_review > limit
        group.each { |p| retained[p] = :full }
        used = candidate
        # Crossing the growing tool target can be cheap while the rest of the
        # request is small. Review at this prefix only if input pressure also
        # warrants it. The hard limit includes space for boundary notices.
        batch_input_est = fixed[i + 1] + overhead + replay.used + candidate
        size_due = candidate > available ||
                   (candidate > capacity && batch_input_est >= pressure_threshold)
        if size_due || count_due
          last_review = group.last.position
          selection, charge = select_history(retained, history, group, capacity, available, typical_batch_cost, costs)
          if projection_changed?(retained, selection)
            reason = size_due ? :size : :count
            epochs += 1
            pin = group.last.position
            commit.call(retained, selection, reason, available)
            latest_checkpoint = checkpoint(epochs, pin, history.size + group.size, selection, retained)
            first_checkpoint ||= latest_checkpoint
          end
          retained, used = selection, charge
        end
        history.concat(group)
      end

      changes = {}
      visible_previews = preview_tokens = 0
      removed = replaced = exact = recent = receipt_tokens = 0
      items.each do |p|
        if policy[:trace]
          envelope_delta = plain_cost(messages[p.finish]) - output_cost(p, policy)
          Log.medium "Tool compaction pair: projection=#{projection_id} position=#{p.position} id=#{p.call['id']} tool=#{p.call['name']} state=#{retained.fetch(p, :removed)} pair_est=#{sizes[p]} envelope_delta_est=#{envelope_delta}#{evictions[p]}"
        end
        if previews.key?(p) && [:full, :exact].include?(retained[p])
          copy = messages[p.finish].dup
          key = copy.key?(:content) ? :content : 'content'
          copy[key] = JSON.generate(previews[p])
          changes[p.finish] = copy
          visible_previews += 1
          preview_tokens += sizes[p]
        end
        case retained[p]
        when :full then recent += sizes[p] unless previews.key?(p)
        when :exact then exact += sizes[p] unless previews.key?(p)
        else
          changes[p.start] = nil
          if retained[p] == :record
            changes[p.finish] = receipts[p]
            replaced += 2
            receipt_tokens += receipt_cost[p]
          else
            changes[p.finish] = nil
            removed += 2
          end
        end
      end
      checkpoints = [first_checkpoint, latest_checkpoint].compact.uniq
      # At a nearly exhausted hard ceiling even a notice may not fit. Keep
      # the first warning in preference to the latest checkpoint.
      notice_space = ceiling - overhead - fixed.last - replay.used - used
      checkpoints = checkpoints.take_while { |_, n| (notice_space -= cost(n)) >= 0 }
      projected = changes.empty? ? messages : rebuild(messages, items, changes, checkpoints)
      sent = 0
      if replay.total.positive?
        projected, sent = project_reasoning(projected, replay.kept)
      end
      raw_latest = fresh.sum { |p| plain_cost(messages[p.start]) + output_cost(p, policy) }
      latest_sent = fresh.sum do |p|
        case retained[p]
        when :full, :exact then sizes[p]
        when :record then receipt_cost[p]
        else 0
        end
      end
      estimate = sent + fixed.last + overhead + used + checkpoints.sum { |_, notice| cost(notice) }
      raise ArgumentError, "Tool compaction: estimated input #{estimate} exceeds ceiling #{ceiling} including notice" if estimate > ceiling
      Log.medium("Tool compaction: epoch=#{epochs} pinned_total=#{pin} live_calls=#{items.size - history.count { |p| p.position <= pin }} " \
        "boundary_reason=#{reason} projection=#{projection_id} context_tokens=#{policy[:context_tokens]} input_ceiling=#{ceiling} pressure_threshold_est=#{pressure_threshold} last_batch_before_review_est=#{batch_input_est || 0} " \
        "output_reserve=#{policy[:output_reserve]} input_target=#{policy[:input_target]} past_tool_est=#{past_volume} typical_batch_est=#{typical_batch_cost} last_growth_at=#{last_growth_at || 'none'} request_overhead_tokens=#{overhead} fixed_prompt_est=#{fixed.last} active_tool_target=#{active} full_est=#{recent} preview_est=#{preview_tokens} visible_output_previews=#{visible_previews} newest_batch_raw_est=#{raw_latest} newest_batch_sent_est=#{latest_sent} " \
        "reasoning_budget=#{policy[:reasoning_tokens]} reasoning_kept_est=#{sent} reasoning_total_est=#{replay.total} reasoning_dropped_est=#{replay.total - sent} reasoning_budget_dropped_est=#{replay.total - replay.used - replay.invalidated} reasoning_round_invalidated_est=#{replay.invalidated + replay.used - sent} " \
        "exact_medium_est=#{exact} receipt_est=#{receipt_tokens} prompt_est=#{estimate - overhead} estimated_with_reserve=#{estimate} " \
        "compacted_messages=#{replaced} removed_messages=#{removed}")
      projected
    end

    def rebuild(messages, completed, changes, checkpoints)
      # Move each notice before any surviving parallel call it would split.
      events = {}
      completed.each do |pair|
        next if changes.key?(pair.start)
        events[pair.start] = 1
        events[pair.finish] = -1
      end
      open = 0
      safe = 0
      notices = Hash.new { |h,k| h[k] = [] }
      anchors = checkpoints.group_by(&:first)
      (0..(anchors.keys.max || -1)).each do |i|
        anchors[i]&.each { |_, notice| notices[safe] << notice }
        open += events.fetch(i, 0)
        same_round = messages[i + 1] && round_id(messages[i]) && round_id(messages[i]) == round_id(messages[i + 1])
        safe = i + 1 if open.zero? && !same_round
      end
      open = 0
      pending = []
      result = []
      messages.each_with_index do |msg, i|
        result.concat(notices[i]) if notices.key?(i)
        open += events.fetch(i, 0)
        if changes[i] && role(changes[i]) == 'function_call_output'
          result << changes[i]
        elsif changes.key?(i)
          pending << changes[i] if changes[i]
        else
          result << msg
        end
        if open.zero? && !pending.empty?
          result.concat(pending)
          pending.clear
        end
      end
      Chat.setup(result)
    end
  end

  def self.epoch_tool_compactation(messages, **options)
    ToolCompaction.compact(messages, ToolCompaction.policy(**options))
  end

  def self.build_epoch_increment_schedule(
    total_tool_outputs,
    threshold,
    repeated_forward_positions,
    initial_size:,
    epochs_per_increase:,
    size_increase:,
    repeat_increase:,
    max_size:
  )
    pinned_total = threshold
    epoch_index = 0
    completed_repeat_epochs = 0

    repeated_positions = repeated_forward_positions.sort
    repeat_cursor = 0

    loop do
      periodic_increases =
        if epochs_per_increase > 0
          epoch_index / epochs_per_increase
        else
          0
        end

      nominal_size =
        initial_size +
        (periodic_increases * size_increase) +
        (completed_repeat_epochs * repeat_increase)

      nominal_size = [nominal_size, max_size].min

      # Skip repeats belonging to previously completed epochs.
      while repeat_cursor < repeated_positions.length &&
            repeated_positions[repeat_cursor] <= pinned_total
        repeat_cursor += 1
      end

      yield pinned_total if block_given? && total_tool_outputs > pinned_total

      nominal_visible_end = [
        pinned_total + nominal_size,
        total_tool_outputs
      ].min

      repeat_detected =
        repeat_cursor < repeated_positions.length &&
        repeated_positions[repeat_cursor] <= nominal_visible_end

      current_epoch_size = nominal_size

      if repeat_detected
        current_epoch_size = [
          current_epoch_size + repeat_increase,
          max_size
        ].min
      end

      # Calls in the current epoch are numbered 1..current_epoch_size.
      # The next epoch starts only after the current one is full.
      if total_tool_outputs <= pinned_total + current_epoch_size
        return {
          epoch_index: epoch_index,
          pinned_total: pinned_total,
          new_calls: total_tool_outputs - pinned_total,
          nominal_size: nominal_size,
          epoch_size: current_epoch_size,
          periodic_increases: periodic_increases,
          completed_repeat_epochs: completed_repeat_epochs,
          repeat_detected: repeat_detected
        }
      end

      raise ArgumentError, 'epoch schedule must advance' unless current_epoch_size.positive?
      pinned_total += current_epoch_size
      completed_repeat_epochs += 1 if repeat_detected
      epoch_index += 1
    end
  end

end
