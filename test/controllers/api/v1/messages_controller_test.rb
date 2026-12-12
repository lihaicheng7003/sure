# frozen_string_literal: true

require "test_helper"

class Api::V1::MessagesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @user.update!(ai_enabled: true)

    @oauth_app = Doorkeeper::Application.create!(
      name: "Test API App",
      redirect_uri: "https://example.com/callback",
      scopes: "read write read_write"
    )

    @write_token = Doorkeeper::AccessToken.create!(
      application: @oauth_app,
      resource_owner_id: @user.id,
      scopes: "read_write"
    )

    @chat = chats(:one)
  end

  test "should require authentication" do
    post "/api/v1/chats/#{@chat.id}/messages"
    assert_response :unauthorized
  end

  test "should require AI to be enabled" do
    @user.update!(ai_enabled: false)

    post "/api/v1/chats/#{@chat.id}/messages",
      params: { content: "Hello" },
      headers: bearer_auth_header(@write_token)
    assert_response :forbidden
  end

  test "should create message with write scope" do
    assert_difference "UserMessage.count" do
      post "/api/v1/chats/#{@chat.id}/messages",
        params: { content: "Test message", model: "gpt-4" },
        headers: bearer_auth_header(@write_token)
    end

    assert_response :created
    response_body = JSON.parse(response.body)
    assert_equal "Test message", response_body["content"]
    assert_equal "user_message", response_body["type"]
    assert_equal "pending", response_body["ai_response_status"]
  end

  test "should enqueue assistant response job" do
    assert_enqueued_with(job: AssistantResponseJob) do
      post "/api/v1/chats/#{@chat.id}/messages",
        params: { content: "Test message" },
        headers: bearer_auth_header(@write_token)
    end
  end

  test "retry queues the original user message and a new pending reply only once" do
    source = @chat.messages.where(type: "UserMessage").sole
    @chat.messages.where(type: "AssistantMessage").ordered.last.update!(status: :failed)
    headers = retry_api_headers

    assert_enqueued_with(job: AssistantResponseJob, args: ->(args) { args.first == source && args.last.reply_to == source }) do
      post "/api/v1/chats/#{@chat.id}/messages/retry", headers: headers
    end
    assert_response :accepted
    pending = @chat.messages.find(response.parsed_body.fetch("message_id"))
    assert_predicate pending, :pending?

    assert_no_enqueued_jobs only: AssistantResponseJob do
      post "/api/v1/chats/#{@chat.id}/messages/retry", headers: headers
    end
    assert_response :unprocessable_entity
  end

  test "retry returns a recovered receipt without queueing a completed operation again" do
    prior = @chat.messages.where(type: "AssistantMessage").ordered.last
    prior.update!(status: :failed)
    prior.tool_calls.create!(type: "ToolCall::Function", provider_id: "goal1", provider_call_id: "goal1",
      function_name: "create_goal", function_result: { success: true, goal_id: "g1", name: "Holiday" })
    headers = retry_api_headers
    assert_no_enqueued_jobs only: AssistantResponseJob do
      post "/api/v1/chats/#{@chat.id}/messages/retry", headers: headers
    end
    assert_response :accepted
    assert_equal prior.id, response.parsed_body.fetch("message_id")
    assert_equal "Recovered completed operations", response.parsed_body.fetch("message")
    assert_predicate prior.reload, :complete?
    assert_includes prior.content, "Holiday"
  end

  test "retry leaves successful and never-answered chats alone" do
    headers = retry_api_headers
    assert_no_enqueued_jobs only: AssistantResponseJob do
      post "/api/v1/chats/#{@chat.id}/messages/retry", headers: headers
      assert_response :unprocessable_entity

      @chat.messages.where(type: "AssistantMessage").destroy_all
      post "/api/v1/chats/#{@chat.id}/messages/retry", headers: headers
      assert_response :unprocessable_entity
      assert_equal "No assistant message to retry", response.parsed_body["error"]
    end
  end

  test "retry respects chat ownership and the personal AI switch" do
    headers = retry_api_headers
    post "/api/v1/chats/#{chats(:two).id}/messages/retry", headers: headers
    assert_response :not_found

    @user.update!(ai_enabled: false)
    post "/api/v1/chats/#{@chat.id}/messages/retry", headers: headers
    assert_response :forbidden
  end

  test "should not access messages in other user's chat" do
    other_user = users(:family_member)
    other_user.update!(family: families(:empty))
    other_chat = chats(:two)
    other_chat.update!(user: other_user)

    post "/api/v1/chats/#{other_chat.id}/messages",
      params: { content: "Test" },
      headers: bearer_auth_header(@write_token)

    assert_response :not_found
  end

  private

    def retry_api_headers
      @user.api_keys.active.destroy_all
      key = @user.api_keys.create!(name: "Chat retry", key: ApiKey.generate_secure_key, scopes: %w[read_write], source: "web")
      { "X-Api-Key" => key.plain_key }
    end

    def bearer_auth_header(token)
      { "Authorization" => "Bearer #{token.token}" }
    end
end
