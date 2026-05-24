module HasProject
  extend ActiveSupport::Concern

  included do
    belongs_to :project, default: -> { Current.project }
    before_validation :assign_default_project_from_user, on: :create
    scope :for_project, ->(p) { where(project: p) }
  end

  private
    # Backstop for code paths that set `user:` explicitly but skip
    # `Current.project` (notably `db/seeds.rb` and any future background
    # script). Without this the lambda default returns `nil` and the
    # `belongs_to :project` presence validation fails. The web/API
    # controllers and tests all set `Current.project`, so this branch is
    # purely a safety net there.
    def assign_default_project_from_user
      return if project_id.present?
      return unless respond_to?(:user) && user

      self.project = user.default_project
    end
end
