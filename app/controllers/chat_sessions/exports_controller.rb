class ChatSessions::ExportsController < ApplicationController
  include ChatSessionScoped

  MAX_EXPORT_MESSAGES = 5_000

  def show
    count = @chat_session.messages.count
    if count > self.class::MAX_EXPORT_MESSAGES
      render json: {
        error: {
          message: "Conversation has #{count} messages; export is capped at #{self.class::MAX_EXPORT_MESSAGES}.",
          type:    "payload_too_large",
          code:    "export_too_large",
          limit:   self.class::MAX_EXPORT_MESSAGES
        }
      }, status: :content_too_large
      return
    end

    respond_to do |format|
      format.md   { send_data exporter.to_markdown, type: "text/markdown",    disposition: "attachment", filename: filename(".md") }
      format.json { send_data exporter.to_json_payload, type: "application/json", disposition: "attachment", filename: filename(".json") }
    end
  end

  private
    def exporter
      @exporter ||= ChatSession::Exporter.new(@chat_session)
    end

    def filename(ext)
      base = @chat_session.title.to_s.parameterize.presence || "chat-#{@chat_session.id}"
      "#{base}-#{@chat_session.id}#{ext}"
    end
end
