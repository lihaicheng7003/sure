require "test_helper"

class AssistantMessageTest < ActiveSupport::TestCase
  setup do
    @chat = chats(:one)
  end

  test "broadcasts append after creation" do
    message = AssistantMessage.create!(chat: @chat, content: "Hello from assistant", ai_model: "gpt-4.1")
    message.update!(content: "updated")

    streams = capture_turbo_stream_broadcasts(@chat)
    assert_equal 2, streams.size
    assert_equal "append", streams.first["action"]
    assert_equal @chat.messages_target, streams.first["target"]
    assert_equal "update", streams.last["action"]
    assert_equal "assistant_message_#{message.id}", streams.last["target"]
  end

  test "append_text! streams into a pending bubble" do
    message = AssistantMessage.create!(chat: @chat, content: "", ai_model: "gpt-4.1", status: :pending)

    assert message.append_text!("Hello")
    assert_equal "Hello", message.reload.content
    assert_predicate message, :pending?
    assert message.complete_response!(provider_id: "resp_done")
    assert_predicate message.reload, :complete?
    assert_equal "resp_done", message.provider_id
  end

  test "another PostgreSQL session owns the delivery until its connection closes" do
    pending = @chat.messages.create!(type: "AssistantMessage", ai_model: "test", status: :pending, content: "Draft")
    config = AssistantMessage.connection_pool.db_config.configuration_hash
    other = PG.connect(dbname: config[:database], user: config[:username], host: config[:host], port: config[:port], password: config[:password])
    key = Digest::SHA256.digest("assistant_delivery:#{pending.id}").unpack1("q>")
    other.exec_params("SELECT pg_advisory_lock($1)", [ key ])

    pending.with_delivery { flunk "A second worker acquired the active reply" }
    assert_equal "Draft", pending.reload.content
    other.close
    assert pending.with_delivery { pending.prepare_delivery! }
    assert_empty pending.reload.content
  ensure
    other.close if other && !other.finished?
  end

  # The watchdog runs in the web process; a slow job holds its own copy of the
  # message and must not resurrect a bubble the user was already told failed.
  test "append_text! refuses to resurrect a bubble the watchdog already cleared" do
    message = AssistantMessage.create!(chat: @chat, content: "", ai_model: "gpt-4.1", status: :pending)
    job_copy = AssistantMessage.find(message.id)

    message.destroy!

    assert_not job_copy.append_text!("late response")
    assert_not Message.exists?(job_copy.id)
  end

  test "a stale job leaving the queue cannot change a completed review timestamp" do
    reply = AssistantMessage.create!(chat: @chat, content: "", status: :pending, ai_model: "test")
    stale = AssistantMessage.find(reply.id)
    reply.complete_response!(content: "Please review")
    completed_at = reply.updated_at
    stale.waited!(60)
    assert_equal completed_at, reply.reload.updated_at
  end

  test "append_text! refuses to resurrect a bubble the watchdog demoted to failed" do
    message = AssistantMessage.create!(chat: @chat, content: "", ai_model: "gpt-4.1", status: :pending)
    job_copy = AssistantMessage.find(message.id)

    message.update_columns(status: "failed")

    assert_not job_copy.append_text!("late response")
    assert_equal "failed", message.reload.status
    assert_equal "", message.content
  end

  test "a partial stream stays retryable on timeout and rejects all late writes" do
    source = @chat.messages.create!(type: "UserMessage", content: "Analyze", ai_model: "test")
    message = @chat.messages.pending.find_by!(reply_to_id: source.id)
    job_copy = AssistantMessage.find(message.id)
    assert job_copy.append_text!("Checking")
    travel Chat.response_timeout do
      assert job_copy.append_text!(" your accounts")
      assert_not @chat.handle_undelivered_response!(message)
    end
    travel 2 * Chat.response_timeout do
      assert @chat.handle_undelivered_response!(message)
      assert_predicate message.reload, :failed?
      assert_not job_copy.append_text!(" stale")
      assert_raises(Chat::ResponseCancelled) { job_copy.complete_response!(provider_id: "late") }
      assert_equal "Checking your accounts", message.reload.content
      assert_nil message.provider_id
      assert_equal source, @chat.retry_last_message!.reply_to
      next_message = @chat.messages.create!(type: "UserMessage", content: "Next", ai_model: "test")
      assert_not_includes @chat.history_before(next_message), message
    end
  end

  test "a late provider preamble and final cursor cannot replace another delivery's committed tool round" do
    pending = AssistantMessage.create!(chat: @chat, content: "", ai_model: "test", status: :pending)
    stale = AssistantMessage.find(pending.id)
    travel 1.second do
      pending.with_active_response do
        pending.tool_calls.create!(type: "ToolCall::Function", provider_id: "write", provider_call_id: "write",
          function_name: "create_goal", function_result: { success: true, goal_id: "g1", name: "Holiday" })
      end
    end
    assert_raises(AssistantMessage::ConcurrentDelivery) { stale.append_text!("No action taken.", expected_calls: 0) }
    assert_raises(AssistantMessage::ConcurrentDelivery) { stale.complete_response!(expected_calls: 0, content: "Done.", provider_id: "wrong") }
    assert_predicate pending.reload, :pending?
    assert_empty pending.content
    assert_nil pending.provider_id
    assert pending.restore_write_receipt!
    assert_includes pending.reload.content, "Holiday"
  end

  test "broadcasts remove after destroy so a failed turn's bubble is cleared" do
    message = AssistantMessage.create!(chat: @chat, content: "Hello from assistant", ai_model: "gpt-4.1")
    message.destroy!

    streams = capture_turbo_stream_broadcasts(@chat)
    assert_equal "remove", streams.last["action"]
    assert_equal "assistant_message_#{message.id}", streams.last["target"]
  end
end
