module Swarm
  # Per-mission advance, fanned out by SwarmMission.advance_all_active so a
  # single slow mission can't starve the others (the orchestrator loop job
  # carries on_conflict: :discard, which would otherwise drop the whole next
  # tick). Concurrency-limited per mission so two ticks can't advance the
  # same mission at once — advance! also takes a row lock, but discarding the
  # duplicate up front is cheaper than blocking a worker on the lock.
  class AdvanceMissionJob < ApplicationJob
    limits_concurrency to: 1, key: ->(mission) { "swarm_advance_#{mission.id}" }, on_conflict: :discard

    def perform(mission) = mission.advance!
  end
end
