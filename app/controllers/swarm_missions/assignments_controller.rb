class SwarmMissions::AssignmentsController < ApplicationController
  include SwarmMissionScoped

  def update
    asg = @swarm_mission.assignments.find(params[:id])
    if params.key?(:review_required)
      asg.set_review_required(params[:review_required])
    else
      asg.transition_to(params[:state], operator_input: params[:operator_input])
    end
    redirect_to swarm_mission_path(@swarm_mission), status: :see_other
  end
end
