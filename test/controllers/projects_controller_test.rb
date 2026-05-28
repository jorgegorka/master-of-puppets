require "test_helper"

class ProjectsControllerTest < ActionDispatch::IntegrationTest
  setup do
    Current.user = users(:one)
    sign_in_as users(:one)
  end

  test "index lists the user's projects" do
    get projects_path
    assert_response :success
    assert_select "h1", /Projects/i
    assert_match projects(:one_default).name, response.body
  end

  test "create persists a new project and switches into it" do
    assert_difference "Current.user.projects.count", 1 do
      post projects_path, params: {
        project: { name: "Side Repo", working_directory: Rails.root.join("storage/workspace").to_s }
      }
    end
    project = Current.user.projects.order(:created_at).last
    assert_redirected_to projects_path
    assert_equal project.id, session[:project_id]
    assert_equal "Side Repo", project.name
  end

  test "create rejects relative working_directory" do
    post projects_path, params: {
      project: { name: "Bad", working_directory: "tmp/relative" }
    }
    assert_response :unprocessable_entity
    assert_match(/must be an absolute path/, response.body)
  end

  test "update changes name + working_directory" do
    project = Current.user.projects.create!(
      name: "Old", working_directory: Rails.root.join("storage/workspace").to_s
    )
    patch project_path(project), params: {
      project: { name: "Renamed", working_directory: Rails.root.join("storage/workspace").to_s }
    }
    assert_redirected_to projects_path
    assert_equal "Renamed", project.reload.name
  end

  test "destroy refuses to delete the default project" do
    default = users(:one).default_project
    delete project_path(default)
    assert_redirected_to projects_path
    assert SwarmMission.exists?(swarm_missions(:alpha).id), "default project must not be destroyed (alpha mission lives in it)"
    assert Project.exists?(default.id)
  end

  test "destroy on a foreign project returns 404" do
    foreign = Project.create!(user: users(:two), name: "Other", working_directory: Rails.root.join("storage/workspace").to_s)
    delete project_path(foreign)
    assert_response :not_found
    assert Project.exists?(foreign.id)
  end
end
