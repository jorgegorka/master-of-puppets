class ProjectsController < ApplicationController
  before_action :set_project, only: %i[edit update destroy]

  def index
    @projects = Current.user.projects.order(default: :desc, created_at: :asc)
  end

  def new
    @project = Project.new(working_directory: Rails.root.to_s)
  end

  def create
    @project = Current.user.projects.new(project_params)
    if @project.save
      @project.track_event :created
      session[:project_id] = @project.id
      redirect_to projects_path, notice: "Project #{@project.name} created."
    else
      render :new, status: :unprocessable_entity
    end
  end

  def edit
  end

  def update
    if @project.update(project_params)
      @project.track_event :updated
      redirect_to projects_path, notice: "Project #{@project.name} updated."
    else
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    # Refuse to delete the active default — it's load-bearing for any
    # runtime entity that already lives in it. Operator must promote
    # another project first.
    if @project.default?
      redirect_to projects_path, alert: "Cannot delete the default project."
      return
    end

    if @project.destroy
      session[:project_id] = nil if session[:project_id] == @project.id
      redirect_to projects_path, notice: "Project #{@project.name} deleted."
    else
      redirect_to projects_path, alert: @project.errors.full_messages.to_sentence.presence ||
                                        "Project still has chats, jobs, missions, or terminals."
    end
  end

  private
    def set_project
      @project = Current.user.projects.find(params[:id])
    rescue ActiveRecord::RecordNotFound
      head :not_found
    end

    def project_params
      params.require(:project).permit(:name, :slug, :working_directory, :default)
    end
end
