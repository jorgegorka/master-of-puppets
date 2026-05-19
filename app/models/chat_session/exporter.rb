class ChatSession::Exporter
  def initialize(chat_session)
    @chat_session = chat_session
  end

  def to_markdown
    out = StringIO.new
    out.puts "# #{@chat_session.title}"
    out.puts
    out.puts "_Exported #{Time.current.utc.iso8601}_"
    out.puts
    out.puts "Model: #{@chat_session.model} (#{@chat_session.provider})"
    out.puts

    @chat_session.messages.ordered.each do |msg|
      out.puts "---"
      out.puts
      out.puts "## #{msg.role.to_s.capitalize}"
      out.puts
      Array(msg.content_blocks).each do |block|
        next unless block.is_a?(Hash)

        case block["type"]
        when "text"
          out.puts block["text"].to_s
        when "thinking"
          out.puts "<details><summary>Thinking</summary>\n\n#{block["thinking"]}\n\n</details>"
        when "tool_use"
          out.puts "**Tool call:** `#{block["name"]}`"
          out.puts "```json"
          out.puts JSON.pretty_generate(block["input"] || {})
          out.puts "```"
        when "tool_result"
          out.puts "**Tool result** (#{block["tool_use_id"]}):"
          out.puts "```"
          out.puts block["content"].to_s
          out.puts "```"
        end
        out.puts
      end
    end
    out.string
  end

  def to_json_payload
    JSON.pretty_generate(
      chat_session: {
        id:          @chat_session.id,
        title:       @chat_session.title,
        model:       @chat_session.model,
        provider:    @chat_session.provider,
        created_at:  @chat_session.created_at.utc.iso8601,
        exported_at: Time.current.utc.iso8601
      },
      messages: @chat_session.messages.ordered.map do |msg|
        {
          id:                msg.id,
          role:              msg.role,
          status:            msg.status,
          content_blocks:    msg.content_blocks,
          model:             msg.model,
          provider:          msg.provider,
          created_at:        msg.created_at.utc.iso8601,
          prompt_tokens:     msg.prompt_tokens,
          completion_tokens: msg.completion_tokens,
          cost_usd:          msg.cost_usd
        }
      end
    )
  end
end
