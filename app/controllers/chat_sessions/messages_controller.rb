class ChatSessions::MessagesController < ApplicationController
  include ChatSessionScoped

  def create
    @assistant_message = @chat_session.ask(params.require(:content))
    @user_message      = @chat_session.messages.where(role: :user).ordered.last

    respond_to do |format|
      format.turbo_stream
      format.html { redirect_to @chat_session }
    end
  end
end
