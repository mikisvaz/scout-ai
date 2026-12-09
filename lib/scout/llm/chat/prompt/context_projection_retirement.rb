module Chat
  module ContextProjection
    # Second-level retention: only generated, standalone receipts in already
    # settled rounds are eligible. No provider packets or canonical rows change.
    module ReceiptRetirement
      ARCHIVE_NOTICE = {
        role: :system,
        content: 'Context projection: older individual tool receipts have been retired from this working history. The canonical conversation remains intact. A missing receipt is not evidence that an operation never ran or that it succeeded.'
      }.freeze

      def eligible_receipt?(round, row)
        p = ContextProjection
        return false unless round.complete && p.role(row) == 'user' &&
                            p.field(row, :compacted) == true &&
                            p.field(row, :content).is_a?(String) &&
                            p.field(row, :content).start_with?(Retention::PREFIX) &&
                            (row.keys & TAGS).empty?
        # Shortening can copy canonical dialogue into a new Hash. Protect it
        # by content as well as by object identity, not merely by its role/tag.
        round.raw.none? { |m| p.role(m) == 'user' && p.field(m, :content) == p.field(row, :content) }
      end

      def settled_receipts
        @history.take(@frontier).each_with_index.flat_map do |round, index|
          round.view.filter_map do |row|
            [index, row, ContextProjection.size([row])] if eligible_receipt?(round, row)
          end
        end
      end

      def receipt_retirement_summary
        receipts = settled_receipts
        settled = @history.take(@frontier).sum(&:view_cost)
        {enabled: @p[:receipt_retirement], eligible_count: receipts.size,
         eligible_est: receipts.sum { |_, _, cost| cost },
         high_watermark: (@p[:capacity] * @p[:receipt_high_ratio]).floor,
         recovery_target: (@p[:capacity] * @p[:receipt_low_ratio]).floor,
         retired_count: @retired_receipt_count.to_i, retired_est: @retired_receipt_est.to_i,
         retirements: @events.count { |e| e[:kind] == 'retire_receipts' },
         last_retired_round: @last_retired_round,
         archive_marker_est: @archive_notice ? ContextProjection.size([ARCHIVE_NOTICE]) : 0,
         settled_history_est: settled, max_working_capacity_est: @p[:capacity] - settled}
      end

      # Called once after normal review. An already committed rewrite is a
      # suitable opportunity even when an emergency has reset the epoch clock.
      # Otherwise, only a scheduled review or an unresolved overflow may retire.
      def review_receipts(boundary:)
        return unless @p[:receipt_retirement]
        overflow = @total > @p[:capacity]
        return unless boundary || overflow
        receipts = settled_receipts
        return if receipts.empty?
        before = receipts.sum { |_, _, cost| cost }
        high = (@p[:capacity] * @p[:receipt_high_ratio]).floor
        low = (@p[:capacity] * @p[:receipt_low_ratio]).floor
        settled = @history.take(@frontier).sum(&:view_cost)
        growth = @p[:epoch_rounds].positive? ? epoch_growth : 0
        # Only act on a structurally infeasible *otherwise feasible* interval.
        # Require a meaningful batch even below the ordinary high watermark.
        structural = growth.positive? && growth < @p[:capacity] &&
                     @p[:capacity] - settled < growth && before > (high + low) / 2
        reason = if overflow
                   'capacity'
                 elsif before > high
                   'budget'
                 elsif structural
                   'structural'
                 end
        return unless reason

        marker_cost = @archive_notice ? 0 : ContextProjection.size([ARCHIVE_NOTICE])
        target = low
        if overflow
          # The low watermark is not a permanent entitlement. Retire more if
          # necessary to admit this request, counting the one-time marker cost.
          target = [target, before - (@total - @p[:capacity]) - marker_cost].min.clamp(0, before)
        end
        remaining = before
        batch = receipts.take_while do |_, _, cost|
          next false if remaining <= target
          remaining -= cost
          true
        end
        reclaimed = before - remaining - marker_cost
        return unless reclaimed.positive?

        commit_receipt_retirement(batch, before, remaining, reclaimed, target, reason, overflow)
      end

      def commit_receipt_retirement(batch, before, remaining, reclaimed, target, reason, overflow)
        p = ContextProjection
        first_round, last_round = batch.first.first, batch.last.first
        retired_ids = {}
        insert_notice = !@archive_notice
        batch.group_by(&:first).each do |index, entries|
          round = @history[index]
          removed = {}.compare_by_identity
          entries.each do |_, row, _|
            removed[row] = true
            record = p.object(p.field(row, :content).delete_prefix(Retention::PREFIX))
            id = record && record['call_id']
            retired_ids[id.to_s] = true unless id.to_s.empty?
          end
          view = round.view.filter_map do |row|
            next row unless removed.key?(row)
            if !@archive_notice
              # Keep this marker static forever; future retirements need not
              # invalidate the prefix back to the first retirement location.
              @archive_notice = true
              ARCHIVE_NOTICE
            end
          end
          round.view = view
          round.view_cost = p.size(view)
        end
        # A retired selective representative is no longer visible. Do not use
        # it to justify dropping a later otherwise eligible execution record.
        @representatives.delete_if { |_, id| retired_ids.key?(id.to_s) }
        total_before = @total
        @total -= reclaimed
        @retired_receipt_count = @retired_receipt_count.to_i + batch.size
        @retired_receipt_est = @retired_receipt_est.to_i + before - remaining
        @last_retired_round = last_round
        @events << {kind: 'retire_receipts', at_round: @history.size - 1,
                    inference_rounds: @inferences.size, first_changed_round: first_round,
                    last_retired_round: last_round, frontier_before: @frontier,
                    frontier_after: @frontier, before: total_before, after: @total,
                    reclaimed: reclaimed, receipt_est_before: before, receipt_est_after: remaining,
                    retired_count: batch.size, target: target, reason: reason,
                    emergency: overflow, archive_notice_inserted: insert_notice,
                    headroom_after: @p[:capacity] - @total}
        if @p[:epoch_rounds].positive?
          @last_epoch_settlement = @inferences.size
          @next_epoch = @last_epoch_settlement + @p[:epoch_rounds]
        end
        Log.medium("Context projection receipt retirement: count=#{batch.size} reclaimed=#{reclaimed} reason=#{reason}") if @p[:trace]
      end
    end
  end
end
