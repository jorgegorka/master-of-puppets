class Current < ActiveSupport::CurrentAttributes
  attribute :user, :session, :api_token, :project, :ip_address, :user_agent
end
