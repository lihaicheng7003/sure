class PurchasePausesController < ApplicationController
  before_action :require_preview_features!
  before_action :require_non_guest!
  before_action :set_pause, only: %i[show edit update correct_estimate expenses]

  def index
    @summary = pauses.review_summary
    @filter = params[:filter].presence_in(%w[due month]) || "all"
    records = case @filter
    when "due" then pauses.due.order(:review_on)
    when "month" then pauses.declined_this_month.order(declined_on: :desc)
    else pauses.review_order
    end
    @pagy, @pauses = pagy(records.order(updated_at: :desc, id: :desc), limit: safe_per_page(20))
  end

  def new
    @pause = pauses.new(currency: Current.family.currency, form_key: SecureRandom.uuid)
  end

  def create
    @pause = pauses.new(currency: Current.family.currency)
    @pause.assign_attributes(params.require(:purchase_pause).permit(:form_key, :name, :estimated_amount, :currency, :reason, :review_on))
    recorded = @pause.capture
    if recorded.persisted?
      notice = recorded.equal?(@pause) ? t(".saved", date: l(recorded.review_on)) : t(".already_recorded")
      redirect_to recorded, status: :see_other, notice: notice
    else
      render :new, status: :unprocessable_entity
    end
  end

  def show
    load_linked_expense
  end

  def edit
    redirect_to @pause unless @pause.cooling?
  end

  def correct_estimate
    estimate = params.require(:purchase_pause).permit(:estimated_amount, :currency, :lock_version)
    if @pause.correct_estimate(amount: estimate[:estimated_amount], currency: estimate[:currency], version: estimate[:lock_version])
      redirect_to @pause, status: :see_other, notice: t(".saved")
    elsif @pause.cooling?
      status = review_error_status
      if status == :conflict
        @current_estimate = @pause.estimated_amount_money
        @pause.assign_attributes(estimate.except(:lock_version))
        @pause.valid?
      end
      render :edit, status: status
    else
      load_linked_expense
      render :show, status: review_error_status
    end
  end

  def update
    review = params.require(:purchase_pause).permit(:decision, :lock_version, :review_on, :entry_id)
    if @pause.review(review[:decision], version: review[:lock_version], next_review: review[:review_on], expense_id: review[:entry_id])
      redirect_to @pause, status: :see_other, notice: t(".#{@pause.status}", date: l(@pause.review_on))
    else
      load_linked_expense
      render :show, status: review_error_status
    end
  end

  def expenses
    @legacy_search = request.get? && request.query_parameters.key?("q")
    response.set_header("Referrer-Policy", "no-referrer") if @legacy_search
    return frame_redirect_to(purchase_pause_path(@pause), alert: t(".purchase_required")) unless @pause.purchased?

    term = @legacy_search ? request.query_parameters["q"] : request.request_parameters[:purchase_pause_expense_query]
    @expense_query = term.is_a?(String) ? term.strip : ""
    PurchasePause.with_private_sql { load_expense_page }
  end

  private
    def pauses
      Current.user.purchase_pauses
    end

    def set_pause
      @pause = pauses.find(params[:id])
    end

    def load_linked_expense
      @linked_expense = @pause.eligible_expenses.find_by(id: @pause.entry_id) if @pause.entry_id?
    end

    def load_expense_page
      entries = @pause.eligible_expenses(query: @expense_query).includes(:account).reverse_chronological
      @pagy, @expenses = pagy(entries, limit: safe_per_page(10))
      @expenses.load
    end

    def review_error_status
      @pause.errors.of_kind?(:base, :stale) ? :conflict : :unprocessable_entity
    end
end
