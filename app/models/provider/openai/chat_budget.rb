# Budget the request in its wire representation, including JSON escaping of
# each tool result inside its message. Keep the current prompt and call pairs.
class Provider::Openai::ChatBudget
  attr_reader :next_pages

  def initialize(input_tokens, history_limit: nil)
    @limit = input_tokens
    @history_limit = history_limit
  end

  def fit(messages, tools, results, tool_choice, previous_pages: nil)
    system = messages.take_while { |message| message[:role] == "system" }
    conversation = messages.drop(system.size)
    start = conversation.rindex { |message| message[:role] == "user" } || 0
    history, turn = conversation.take(start), conversation.drop(start).map(&:dup)
    catalog, available = tools.partition { |tool| tool.dig(:function, :name) == Assistant::Function::SelectTool.name }

    if cost(system + turn, available) > @limit
      system = compact_default_prompt(system) if catalog.any? && Assistant::TokenBudget.small_context?
      outputs = compact_outputs(turn, results)
      available = tools_for_round(available, catalog, results, tool_choice, system + turn)
      outputs.reverse_each do |message, output|
        message[:content] = output.largest_fitting do |candidate|
          message[:content] = candidate
          cost(system + turn, available) <= @limit
        end
      end
    end

    remaining = @limit - cost(system + turn, available)
    if remaining.negative?
      raise Provider::Openai::Error.new("The current message and required tool data exceed the model context window.", failure_code: :context_window_exceeded)
    end

    remaining = [ remaining, @history_limit - Assistant::TokenEstimator.estimate(turn.first) ].min if @history_limit
    if previous_pages.present?
      hint = { role: "assistant", content: "Next page tool arguments: #{previous_pages.to_json}" }
      if history.last&.dig(:role) == "assistant" && !history.last.key?(:tool_calls)
        last = history.last
        history = history.take(history.size - 1) + [ last.merge(content: [ last[:content], hint[:content] ].compact_blank.join("\n\n")) ]
      else
        history = history + [ hint ]
      end
    end
    previous = Assistant::HistoryTrimmer.new(history, max_tokens: remaining, keep_latest: false).call
    if previous.empty? && hint && Assistant::TokenEstimator.estimate([ hint ].to_json) <= remaining
      previous = [ hint ]
    end
    @next_pages = page_arguments(turn, results)
    [ system + previous + turn, available ]
  end

  private
    def page_arguments(turn, results)
      pages = {}
      by_id = results.index_by { |result| result[:call_id] }
      turn.each do |message|
        next unless message[:role] == "tool"
        result = by_id[message[:tool_call_id]]
        next unless result && %w[get_holdings get_transactions].include?(result[:name])

        data = JSON.parse(message[:content])
        next unless data.is_a?(Hash) && data["page"].to_i.positive?
        args = JSON.parse(ToolCall::Function.serialize_arguments(result[:arguments]))
        next unless args.is_a?(Hash)
        filters = args.except("page", "page_size")
        cursor = data["next_page"]
        if !data["omitted_items"] && data["page"].to_i < data["total_pages"].to_i
          cursor = { "page" => data["page"] + 1, "page_size" => data["page_size"] }
        end
        key = [ result[:name], filters ]
        pages.delete(key)
        pages[key] = { tool: result[:name], arguments: filters.merge(cursor) } if cursor
      end
      pages.values
    end

    def compact_default_prompt(system)
      instructions = system.first&.fetch(:content)
      return system unless instructions&.start_with?(Assistant::Configurable::STATIC_INSTRUCTIONS)

      context = instructions.delete_prefix(Assistant::Configurable::STATIC_INSTRUCTIONS)
      [ system.first.merge(content: Assistant::Configurable::COMPACT_INSTRUCTIONS + context), *system.drop(1) ]
    end

    # A model can select several tools at once. Offer their real schemas in
    # order and keep each selection outstanding until its tool actually runs.
    def tools_for_round(available, catalog, results, tool_choice, messages)
      return available if catalog.empty?
      return catalog if tool_choice == :none

      by_name = available.index_by { |tool| tool.dig(:function, :name) }
      selected = []
      results.each do |result|
        if result[:name] == Assistant::Function::SelectTool.name && result[:output].is_a?(Hash)
          name = result[:output].with_indifferent_access[:selected]
          selected << name if by_name.key?(name) && !selected.include?(name)
        else
          selected.delete(result[:name])
        end
      end
      return catalog if selected.empty?

      batch = []
      selected.each do |name|
        candidate = by_name.fetch(name)
        break if batch.any? && cost(messages, batch + [ candidate ]) > @limit
        batch << candidate
      end
      batch
    end

    def cost(messages, tools)
      Assistant::TokenEstimator.estimate({ messages: messages, tools: tools })
    end

    def compact_outputs(turn, results)
      names = results.index_by { |result| result[:call_id] }
      turn.filter_map do |message|
        next unless message[:role] == "tool"
        name = names.dig(message[:tool_call_id], :name)
        output = ToolOutput.new(message[:content], name)
        message[:content] = output.minimum
        [ message, output ]
      end
    end

    class ToolOutput
      # Missing rates qualify a total even when none of the affected rows
      # fit on the current page. Keep their currency lists intact.
      RATE_WARNINGS = %w[unconverted_currencies missing_exchange_rates history_missing_exchange_rates].freeze

      def initialize(content, name)
        @content = content
        data = parse(content)
        @data = data.is_a?(Array) ? { "items" => data } : data
        @receipt = Assistant::WriteReceipt.from(name, @data)
        @collections = {}
        find_collections(@data) if @data.is_a?(Hash) && !@receipt
      end

      def minimum
        @minimum ||= [ @content, shortened(0) ].min_by { |text| text.to_json.bytesize }
      end

      def largest_fitting
        return @content if yield(@content)
        return minimum if @collections.empty? || !yield(minimum)

        limit = @collections.values.map(&:size).max
        compact_rows = (@data.key?("holdings") || @data.key?("transactions")) && !yield(shortened(1))
        if compact_rows
          full_page = shortened(limit, compact_rows: true)
          return full_page if yield(full_page)
        end

        first_too_large = (1..limit).bsearch { |rows| !yield(shortened(rows, compact_rows: compact_rows)) }
        shortened(first_too_large ? first_too_large - 1 : limit, compact_rows: compact_rows)
      end

      private
        def parse(content)
          JSON.parse(content)
        rescue JSON::ParserError
          nil
        end

        def find_collections(hash, path = [])
          hash.each do |key, value|
            next if RATE_WARNINGS.include?(key)

            if value.is_a?(Array) && value.any?
              @collections[path + [ key ]] = value
            elsif value.is_a?(Hash)
              find_collections(value, path + [ key ])
            end
          end
        end

        def shortened(count, compact_rows: false)
          return @receipt.compact.to_json if @receipt
          if @collections.empty?
            status = @data.is_a?(Hash) ? @data.slice("success", "error", *RATE_WARNINGS) : {}
            return status.merge("truncated" => true, "hint" => "Use narrower filters or a smaller page.").to_json
          end

          # Keep aggregate values and the true count even when details from a
          # single holding or transaction exceed the available input.
          summary = @data.dup
          omitted = {}
          @collections.each do |path, rows|
            next if rows.size <= count && !compact_rows
            parent = path[0...-1].reduce(summary) { |hash, key| hash[key] = hash[key].dup }
            visible = rows.take(count)
            parent[path.last] = compact_rows ? visible.map { |row| compact_row(path.last, row) } : visible
            omitted[path.join(".")] = rows.size - count if rows.size > count
          end
          summary["omitted_items"] = omitted if omitted.any?
          if omitted.key?("holdings") || omitted.key?("transactions")
            page, size = @data.values_at("page", "page_size")
            if count.zero?
              summary["hint"] = "No rows fit. Narrow the requested data."
            elsif page.to_i.positive? && size.to_i.positive?
              offset = (page - 1) * size + count
              next_size = offset.gcd(count)
              summary["next_page"] = { page: offset / next_size + 1, page_size: next_size }
            end
          end
          summary.to_json
        end

        def compact_row(collection, row)
          if collection == "holdings" && row.is_a?(Hash) && row["lots"].is_a?(Array) && row["lots"].any?
            row.except("lots").merge("omitted_lots" => row["lots"].size)
          elsif collection == "transactions" && row.is_a?(Hash) && row["notes"].present?
            row.except("notes").merge("notes_omitted" => true)
          else
            row
          end
        end
    end
end
