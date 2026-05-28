require "test_helper"

class Projects::SwitchesControllerTest < ActionDispatch::IntegrationTest
  setup do
    Current.user = users(:one)
    sign_in_as users(:one)
  end

  test "switching writes session[:project_id] for an owned project" do
    side = users(:one).projects.create!(name: "Side", working_directory: Rails.root.join("storage/workspace").to_s)
    post project_switch_path(side), headers: { "Referer" => projects_url }
    assert_equal side.id, session[:project_id]
  end

  test "switching to a foreign project returns 404" do
    foreign = Project.create!(user: users(:two), name: "Other", working_directory: Rails.root.join("storage/workspace").to_s)
    post project_switch_path(foreign)
    assert_response :not_found
    assert_nil session[:project_id]
  end
end
