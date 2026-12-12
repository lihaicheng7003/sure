class PurchasePause::Submission < ApplicationRecord
  self.table_name = "purchase_pause_submissions"

  belongs_to :user
  belongs_to :purchase_pause
end
