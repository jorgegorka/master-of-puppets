class SwarmKanbansController < ApplicationController
  def show
    @assignments_by_state = SwarmAssignment
      .joins(:swarm_mission)
      .merge(SwarmMission.active.for_user(Current.user))
      .includes(:agent_profile, :swarm_mission)
      .group_by(&:state)

    @assignment_total = @assignments_by_state.values.sum(&:size)
    @active_missions  = SwarmMission.active.for_user(Current.user).count
  end
end
