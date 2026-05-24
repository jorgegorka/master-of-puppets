module Projects
  # Project switcher. POST to /projects/:project_id/switch writes the
  # selection into the session cookie; the next request's
  # `set_current_project` reads it back and routes new records through
  # the chosen project via `HasProject`'s lambda default.
  class SwitchesController < ApplicationController
    def create
      project = Current.user.projects.find(params[:project_id])
      session[:project_id] = project.id
      redirect_back fallback_location: root_path, notice: "Switched to #{project.name}."
    rescue ActiveRecord::RecordNotFound
      head :not_found
    end
  end
end
