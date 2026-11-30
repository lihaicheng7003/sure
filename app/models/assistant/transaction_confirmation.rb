module Assistant::TransactionConfirmation
  TOOLS = %w[create_transaction update_transaction delete_transaction].freeze
  AFFIRMATIVE = /\A(?:确认(?:以上|上述)?(?:创建|记录|交易|调整|执行|修改|更新|删除)?|同意|执行|可以|好的?|是的?|yes|confirm|proceed|do it)[。！!.\s]*\z/i

  def self.proposals(tool_calls)
    tool_calls.filter_map do |call|
      next unless TOOLS.include?(call.function_name) && call.function_result.is_a?(Hash)

      proposal = call.function_result["transaction_proposal"]
      [ call.function_name, proposal ] if proposal.is_a?(Hash) && proposal["review"].present?
    end
  end

  def self.review(proposals)
    proposals.map { |_name, proposal| proposal.fetch("review") }.uniq.sort.join("\n\n")
  end

  private
    def transaction_confirmation(params, digest)
      if params["confirmed"] == true
        return if source_message.nil? || confirmed_proposal?(digest)
      end

      result = error("confirmation_required", "Present the proposed transaction and wait for explicit confirmation in a separate message.")
      return result unless source_message

      fields = yield
      review = I18n.with_locale(user.locale.presence || I18n.default_locale) do
        lines = fields.map do |key, value|
          value = I18n.t("transactions.categorizes.show.type_#{value}") if key == :nature
          value = I18n.t("chat.transaction_confirmation.cleared") if value.nil? || value == []
          # Keep multiline notes inside the literal Markdown block.
          display = value.is_a?(Array) ? JSON.generate(value) : value.to_s.gsub(/\R/, "\n      ")
          "    #{I18n.t("chat.transaction_confirmation.fields.#{key}")}  #{display}"
        end
        [ I18n.t("chat.transaction_confirmation.#{name}"), lines.join("\n"), I18n.t("chat.transaction_confirmation.reply") ].join("\n\n")
      end
      result.merge(transaction_proposal: { digest: digest, review: review })
    end

    def confirmed_proposal?(digest)
      return false unless source_message.is_a?(UserMessage) && source_message.chat.user_id == user.id && AFFIRMATIVE.match?(source_message.content.to_s.strip)

      previous = source_message.chat.conversation_messages.where("created_at < ?", source_message.created_at).ordered.last
      return false unless previous.is_a?(AssistantMessage) && previous.complete? && previous.updated_at <= source_message.created_at

      proposals = Assistant::TransactionConfirmation.proposals(previous.tool_calls)
      proposals.any? { |tool, proposal| tool == name && proposal["digest"] == digest } &&
        previous.content.end_with?(Assistant::TransactionConfirmation.review(proposals))
    end

    def transaction_digest(fields)
      Digest::SHA256.hexdigest(JSON.generate(fields))
    end

    def target_details(transaction)
      entry = transaction.entry
      {
        transaction: transaction.id, account: "#{entry.account.name} (#{entry.account_id})",
        name: entry.name, date: entry.date.iso8601, amount: entry.amount.abs.to_s("F"), currency: entry.currency,
        nature: entry.amount.negative? ? "income" : "expense"
      }
    end
end
