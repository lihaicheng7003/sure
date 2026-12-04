class DS::CalendarNavigation < DesignSystemComponent
  renders_one :previous_link, ->(href:, label:) do
    DS::Link.new(id: "#{id}-previous", href: href, icon: "chevron-left", variant: :ghost,
      aria: { label: label, describedby: "#{id}-heading" })
  end
  renders_one :next_link, ->(href:, label:) do
    DS::Link.new(id: "#{id}-next", href: href, icon: "chevron-right", variant: :ghost,
      aria: { label: label, describedby: "#{id}-heading" })
  end
  renders_one :current_month_link, ->(href:, label:) do
    DS::Link.new(id: "#{id}-current", href: href, text: label, variant: :ghost)
  end

  attr_reader :id, :month, :aria_label

  def initialize(id:, month:, aria_label:)
    @id = id
    @month = month
    @aria_label = aria_label
  end
end
