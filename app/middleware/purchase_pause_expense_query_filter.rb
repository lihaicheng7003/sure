# frozen_string_literal: true

# Legacy expense links use the short parameter q. Install its request-local
# filter before Rails logs the path and before controller instrumentation.
class PurchasePauseExpenseQueryFilter
  EXPENSES_PATH = %r{\A/purchase_pauses/[^/]+/expenses(?:\.[^/]+)?\z}

  def initialize(app)
    @app = app
  end

  def call(env)
    if env["QUERY_STRING"].present? && ActionDispatch::Journey::Router::Utils.normalize_path(env["PATH_INFO"]).match?(EXPENSES_PATH)
      env["action_dispatch.parameter_filter"] = Array(env["action_dispatch.parameter_filter"]) + [ /\A(?:q|%71)\z/i ]
    end

    @app.call(env)
  end
end
