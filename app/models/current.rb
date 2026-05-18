class Current < ActiveSupport::CurrentAttributes
  attribute :user, :session, :api_token, :ip_address, :user_agent
end
