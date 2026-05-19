class CommandPaletteController < ApplicationController
  MAX_PER_KIND = 5

  def show
    query   = params[:q].to_s.strip
    results = query.blank? ? default_results : search_results(query)
    render json: results
  end

  private
    def default_results
      {
        chats:    serialize_chats(Current.user.chat_sessions.unarchived.order(last_active_at: :desc).limit(MAX_PER_KIND)),
        memory:   [],
        skills:   [],
        jobs:     serialize_jobs(Current.user.scheduled_jobs.order(updated_at: :desc).limit(MAX_PER_KIND)),
        missions: serialize_missions(Current.user.swarm_missions.recent.limit(MAX_PER_KIND))
      }
    end

    def search_results(query)
      like = "%#{ActiveRecord::Base.sanitize_sql_like(query)}%"
      {
        chats:    serialize_chats(Current.user.chat_sessions.unarchived.where("title LIKE ?", like).limit(MAX_PER_KIND)),
        memory:   serialize_memory(MemoryFile.matching(query).first(MAX_PER_KIND)),
        skills:   serialize_skills(Skill.matching(query).first(MAX_PER_KIND)),
        jobs:     serialize_jobs(Current.user.scheduled_jobs.where("name LIKE ?", like).limit(MAX_PER_KIND)),
        missions: serialize_missions(Current.user.swarm_missions.where("title LIKE ? OR goal LIKE ?", like, like).limit(MAX_PER_KIND))
      }
    end

    def serialize_chats(rel)
      rel.map { |c| { kind: "chat", title: c.title, url: chat_session_path(c) } }
    end

    def serialize_memory(rel)
      rel.map { |m| { kind: "memory", title: m.path, url: memory_file_path(id: m.path) } }
    end

    def serialize_skills(rel)
      rel.map { |s| { kind: "skill", title: s.name, url: skill_path(s) } }
    end

    def serialize_jobs(rel)
      rel.map { |j| { kind: "job", title: j.name, url: scheduled_job_path(j) } }
    end

    def serialize_missions(rel)
      rel.map { |m| { kind: "mission", title: m.title, url: swarm_mission_path(m) } }
    end
end
