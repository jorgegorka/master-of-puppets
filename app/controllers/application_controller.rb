class ApplicationController < ActionController::Base
  # Only allow modern browsers supporting webp images, web push, badges, import maps, CSS nesting, and CSS :has.
  allow_browser versions: :modern

  # Changes to the importmap will invalidate the etag for HTML responses
  stale_when_importmap_changes

  before_action :set_current
  before_action :require_sign_in
  before_action :set_current_project

  private

  def set_current
    session = Session.find_by(id: cookies.signed[:session_id])
    if session&.expired?
      session.expire!
      cookies.delete(:session_id)
      flash[:alert] = "Session expired. Please sign in again."
      Current.session = Current.user = nil
      redirect_to(new_session_path) and return
    end
    Current.session    = session
    Current.user       = session&.user
    Current.ip_address = request.remote_ip
    Current.user_agent = request.user_agent
    session&.touch_and_rotate_if_due!
  end

  def require_sign_in
    return if Current.user

    redirect_to new_session_path
  end

  # `Current.project` joins `Current.user` on the tenancy spine. Picked from
  # the session cookie when available and validated as belonging to the
  # signed-in user; falls back to the user's default project. The lambda
  # default on `HasProject` reads this when new records are created without
  # an explicit `project:` argument.
  def set_current_project
    return unless Current.user

    selected = if (id = session[:project_id])
      Current.user.projects.find_by(id: id)
    end
    Current.project = selected || Current.user.default_project
  end

  # Subclasses opt-in with `before_action :require_admin`. The User#role
  # enum and the bootstrap-to-admin callback in User make this gate the
  # default seat for privileged surfaces (Settings::Providers* in Phase 1).
  def require_admin
    redirect_to root_path, alert: "Admin only." unless Current.user&.admin?
  end
end
