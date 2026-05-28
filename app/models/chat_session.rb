class ChatSession < ApplicationRecord
  include Eventable
  include HasProject
  include Archivable
  include Pinnable
  include Forkable

  belongs_to :user, default: -> { Current.user }
  belongs_to :forked_from, class_name: "ChatSession", optional: true
  belongs_to :swarm_assignment, optional: true

  has_many :messages, -> { order(:created_at) }, dependent: :destroy
  has_many :forks, class_name: "ChatSession", foreign_key: :forked_from_id, dependent: :nullify
  has_many :job_runs, dependent: :nullify

  validates :title, :model, :provider, presence: true

  before_create { self.last_active_at ||= Time.current }

  scope :active,       -> { unarchived }
  scope :pinned_first, -> {
    left_joins(:pin_record).order(Arel.sql("chat_session_pins.id IS NULL"), last_active_at: :desc)
  }

  # Records the user's turn, opens a pending assistant turn, and kicks off the
  # streaming loop in the background. Returns the assistant Message so callers
  # (the chat UI) can render it as the streaming target.
  def ask(content)
    messages.create!(
      role:           :user,
      content_blocks: [ { type: "text", text: content } ],
      status:         :completed,
      model:          model,
      provider:       provider
    )
    assistant = messages.create!(
      role:           :assistant,
      content_blocks: [],
      status:         :pending,
      model:          model,
      provider:       provider
    )
    assistant.advance_later
    assistant
  end
end
