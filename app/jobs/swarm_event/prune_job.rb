class SwarmEvent::PruneJob < ApplicationJob
  queue_as :default

  def perform
    SwarmEvent.prune!
  end
end
