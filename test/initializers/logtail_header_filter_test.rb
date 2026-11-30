require "test_helper"

class LogtailHeaderFilterTest < ActiveSupport::TestCase
  test "redacts credentials and cookies from captured request and response headers" do
    middleware = Logtail::Integrations::Rack::HTTPEvents.allocate
    headers = {
      "Cookie" => "session_token=secret",
      "Set-Cookie" => "session_token=secret",
      "Authorization" => "Bearer secret",
      "Proxy-Authorization" => "Basic secret",
      "X-Api-Key" => "secret",
      "X-Csrf-Token" => "secret",
      "Content-Type" => "text/html"
    }

    filtered = middleware.send(:filter_http_headers, headers)

    assert_equal "text/html", filtered.fetch("Content-Type")
    (headers.keys - [ "Content-Type" ]).each do |name|
      assert_equal "[FILTERED]", filtered.fetch(name)
    end
  end
end
