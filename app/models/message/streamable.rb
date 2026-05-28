module Message::Streamable
  extend ActiveSupport::Concern

  MAX_TOOL_ITERATIONS = 10
  # Durable cousin of MAX_TOOL_ITERATIONS. The `iteration:` param is in-memory
  # only, so a turn that keeps hitting Llm::RateLimited re-enters advance! via
  # Message::AdvanceJob at iteration: 1 every time — resetting the recursion
  # budget. ToolCall rows, by contrast, persist across those retries, so the
  # cumulative count of tool calls this message has spawned is a budget that
  # *can't* be reset by a retry. A turn that has already made this many tool
  # calls (across every attempt) is treated as a runaway loop. Generous
  # relative to MAX_TOOL_ITERATIONS so a legitimately tool-heavy single turn
  # (many calls per iteration) isn't cut off — it only bites the pathological
  # "make progress, get rate-limited, retry, repeat" case the param check misses.
  MAX_TOOL_CALLS = MAX_TOOL_ITERATIONS * 5
  # Cap on a single skill body in the system prompt. A 5 MB skill would
  # otherwise blow past the provider's context window and 400 every call.
  MAX_SKILL_BODY_BYTES = 64_000

  # `sse_writer:` is an optional callable invoked for every stream event the
  # adapter emits, in addition to the existing Action Cable broadcast. The
  # OpenAI-compatible /v1/responses controller threads one through so the
  # turn can fan out to both the chat UI (Action Cable) AND the open HTTP
  # connection (SSE) without duplicating the streaming loop.
  #
  # The writer is intentionally dropped on the rate-limit retry path: the
  # original HTTP request will have already received an error response, and
  # the retry happens server-side via Message::AdvanceJob. Letting the writer
  # survive that boundary would mean writing to a closed socket.
  def advance!(iteration: 1, sse_writer: nil)
    raise Llm::ToolLoopExceeded, "exceeded #{MAX_TOOL_ITERATIONS} tool iterations" if iteration > MAX_TOOL_ITERATIONS
    # The durable budget. Unlike `iteration`, tool_calls.count is persisted, so
    # it survives the rate-limit retry that re-enters advance! at iteration: 1.
    raise Llm::ToolLoopExceeded, "exceeded #{MAX_TOOL_CALLS} cumulative tool calls" if tool_calls.count > MAX_TOOL_CALLS

    transition_to_streaming!

    usage = llm_adapter.stream(
      messages: prompt_messages,
      tools: available_tools,
      model: model,
      system: system_prompt,
      session_context: session_context
    ) do |event|
      apply_stream_event!(event)
      broadcast_event(event)
      sse_writer&.call(event)
    end

    # The CLI provider executes its own tools and emits matching tool_result
    # blocks inline — there is no Ruby-side tool loop to re-enter. Finalize
    # in one pass so we don't recurse for nothing.
    if cli_managed?
      finalize!(usage)
    elsif needs_tool_loop?
      run_tool_calls!
      advance!(iteration: iteration + 1, sse_writer: sse_writer)
    else
      finalize!(usage)
    end
  rescue Llm::RateLimited => e
    update!(status: :rate_limited, error_message: e.message)
    Message::AdvanceJob.set(wait: e.retry_after.seconds).perform_later(self)
  rescue StandardError => e
    # advance! is recursive: when the innermost frame raises (e.g. a blown tool
    # loop), it records the failure and re-raises, which then unwinds through
    # every parent advance! frame — each of which would otherwise re-run this
    # rescue and record a *duplicate* :failed event + error broadcast. Record
    # exactly once per turn: the first frame to land here flips the status to
    # :failed; the parents see that and just re-raise.
    if failed?
      raise
    else
      # Both mutations are part of one logical state change ("the turn failed
      # and here is the audit row"). Wrapping them keeps half-applied state
      # (status flipped to :failed with no matching event, or vice versa)
      # impossible — same shape as the other state-transition methods.
      transaction do
        update!(status: :failed, error_message: e.message)
        track_event :failed, error_class: e.class.name, error_message: e.message
      end
      # Without this broadcast the JS chat controller never learns the turn
      # failed: status flips to :failed in the DB but the rendered message
      # still has .message--streaming and a "Streaming…" status node, so the
      # UI appears to hang forever until reload.
      broadcast_event(type: :error, message_id: id, message: e.message)
      raise
    end
  end

  def advance_later
    Message::AdvanceJob.perform_later(self)
  end

  # Tool surface offered to the LLM for this turn. Three additive sources:
  #
  #   1. `Tool::Internal.allowed_for(user)` — admin sees `run_shell`,
  #      others don't.
  #   2. `Tool::Mcp.allowed_for(user)`      — already user-scoped via
  #      mcp_servers.user_id.
  #   3. The enabled-skills' own tool defs (often empty for prompt-only
  #      skills) — what `enabled_skills` resolves to depends on whether
  #      the chat session is a swarm worker or a free-form chat.
  def available_tools
    defs  = Tool::Internal.allowed_for(chat_session.user)
    defs += Tool::Mcp.allowed_for(chat_session.user)
    defs + enabled_skills.flat_map { |s| s.tool_definitions(user: chat_session.user) }
  end

  # Public so tests + the controller can introspect the effective surface.
  # Memoized so a single `advance!` turn doesn't re-run the DB query inside
  # the tool loop (see `enabled_skills is memoized across advance! iterations`).
  def enabled_skills
    @enabled_skills ||= if chat_session.swarm_assignment
      # Swarm workers see the intersection of the agent profile's declared
      # skills and the owning user's enablements — never the user's full
      # personal kit, which would let a worker reach outside its mandate.
      chat_session.swarm_assignment.agent_profile.skills_for(chat_session.user).to_a
    else
      Skill.enabled_for(chat_session.user).to_a
    end
  end

  def system_prompt
    build_system_prompt
  end

  private

  # Memoized so a single turn builds the adapter once and reuses it across
  # every advance! recursion (same rationale as `enabled_skills`). The adapter
  # itself is provider-scoped and stateless per call, so one instance is safe
  # for the whole turn.
  def llm_adapter
    @llm_adapter ||= Llm::Client.for(provider: provider)
  end

  def cli_managed?
    provider == "claude-cli"
  end

  # Per-turn context handed to the adapter. Only Llm::ClaudeCli reads from it;
  # the SDK adapters accept and ignore it. The `on_session_id` callback is the
  # mechanism by which the CLI's session uuid is persisted on the first turn
  # so subsequent turns can `--resume` instead of starting from scratch.
  def session_context
    {
      chat_session_id:           chat_session.id,
      cli_session_id:            chat_session.cli_session_id,
      project_working_directory: chat_session.project&.working_directory,
      on_session_id:             ->(sid) {
        next if chat_session.cli_session_id.present?
        chat_session.update_column(:cli_session_id, sid)
      }
    }
  end

  # On a rate-limit retry, content_blocks may still hold half-streamed tool_use
  # blocks (with input_partial) from the prior attempt. Shipping them back to
  # the provider yields a malformed tool_use — drop them before the next call.
  def transition_to_streaming!
    transaction do
      update!(status: :streaming) unless streaming?
      self.content_blocks = retain_completed_blocks(content_blocks)
      self.stream_cursor  = { "block_index" => -1, "byte_offset" => 0, "last_event_at" => Time.current.iso8601 }
      save!
    end
  end

  def retain_completed_blocks(blocks)
    Array(blocks).reject { |b| b.is_a?(Hash) && b["type"] == "tool_use" && b.key?("input_partial") }
  end

  def apply_stream_event!(event)
    case event[:type]
    when :content_block_start
      ensure_block_index!(event[:index])
      content_blocks[event[:index]] = event[:block].deep_stringify_keys
    when :text_delta
      block = content_blocks[event[:index]] ||= { "type" => "text", "text" => "" }
      block["text"] = block["text"].to_s + event[:text].to_s
    when :thinking_delta
      block = content_blocks[event[:index]] ||= { "type" => "thinking", "thinking" => "" }
      block["thinking"] = block["thinking"].to_s + event[:thinking].to_s
    when :tool_use_input_delta
      block = content_blocks[event[:index]] ||= { "type" => "tool_use", "input_partial" => "" }
      block["input_partial"] = block["input_partial"].to_s + event[:partial_json].to_s
    when :content_block_stop
      finalize_block!(event[:index])
    end
    self.stream_cursor = {
      "block_index" => event[:index] || stream_cursor.to_h["block_index"],
      "byte_offset" => 0,
      "last_event_at" => Time.current.iso8601
    }
    save!
  end

  def ensure_block_index!(index)
    return if index.nil? || index < content_blocks.size

    (content_blocks.size..index).each { |_| content_blocks << nil }
  end

  def finalize_block!(index)
    block = content_blocks[index]
    return unless block.is_a?(Hash) && block["type"] == "tool_use" && block["input_partial"]

    block["input"] = JSON.parse(block["input_partial"])
    block.delete("input_partial")
    # In CLI mode the tool already ran inside `claude` itself — the matching
    # tool_result block is also streaming in. Creating a :pending ToolCall
    # here would invite the Ruby-side run_tool_calls! to re-run it.
    return if cli_managed?

    ToolCall.find_or_create_by!(message: self, provider_tool_id: block["id"]) do |tc|
      tc.name   = block["name"]
      tc.source = infer_source(block["name"])
      tc.input  = block["input"]
      tc.status = :pending
    end
  end

  def infer_source(name)
    return :internal if Tool::Internal.lookup(name)
    return :mcp      if Tool::Mcp.lookup(name, user: chat_session.user)

    :unknown
  end

  def broadcast_event(event)
    ChatChannel.broadcast_to(chat_session, event) if defined?(ChatChannel)
  end

  def prompt_messages
    chat_session.messages.ordered.where("messages.id <= ?", id).map do |m|
      { role: m.role, content: m.content_blocks }
    end
  end

  def build_system_prompt
    enabled_skills.map { |s| "## Skill: #{s.name}\n\n#{truncate_skill_body(s.body)}" }.join("\n\n")
  end

  def truncate_skill_body(body)
    return body if body.to_s.bytesize <= MAX_SKILL_BODY_BYTES

    body.to_s.byteslice(0, MAX_SKILL_BODY_BYTES).to_s.scrub + "\n…[truncated]"
  end

  def needs_tool_loop?
    pending_ids = content_blocks.filter_map { |b| b["id"] if b.is_a?(Hash) && b["type"] == "tool_use" }
    return false if pending_ids.empty?

    # :failed counts as resolved — run_tool_calls! appends an is_error
    # tool_result for those so the LLM can recover. Otherwise a single
    # failed call would keep the loop alive until MAX_TOOL_ITERATIONS.
    resolved_ids = tool_calls.where(provider_tool_id: pending_ids,
                                    status: %i[succeeded
                                               failed]).pluck(:provider_tool_id).to_set
    pending_ids.any? { |id| !resolved_ids.include?(id) }
  end

  def run_tool_calls!
    tool_calls.where(status: :pending).find_each(&:execute)

    # Index the tool_use_ids that already have a tool_result block once, up
    # front, instead of re-scanning content_blocks per tool_call (O(n*m) →
    # O(n+m)). The set is updated as we append so two tool_calls sharing an id
    # still dedupe correctly within this pass.
    appended_ids = existing_tool_result_ids

    tool_calls.where(status: :succeeded).find_each do |tc|
      next if appended_ids.include?(tc.provider_tool_id)

      content_blocks << {
        "type" => "tool_result",
        "tool_use_id" => tc.provider_tool_id,
        "content" => tc.output.is_a?(Hash) ? tc.output["content"].to_s : tc.output.to_s,
        "is_error" => false
      }
      appended_ids << tc.provider_tool_id
    end
    # Also append a failed tool_result for any tool_calls that failed, so the
    # LLM sees the error and can decide what to do next.
    tool_calls.where(status: :failed).find_each do |tc|
      next if appended_ids.include?(tc.provider_tool_id)

      content_blocks << {
        "type" => "tool_result",
        "tool_use_id" => tc.provider_tool_id,
        "content" => tc.error_message.to_s,
        "is_error" => true
      }
      appended_ids << tc.provider_tool_id
    end
    save!
  end

  def existing_tool_result_ids
    content_blocks.filter_map do |b|
      b["tool_use_id"] if b.is_a?(Hash) && b["type"] == "tool_result"
    end.to_set
  end

  def finalize!(usage)
    self.prompt_tokens         = usage[:prompt_tokens]
    self.completion_tokens     = usage[:completion_tokens]
    self.cache_read_tokens     = usage[:cache_read_tokens]
    self.cache_creation_tokens = usage[:cache_creation_tokens]
    self.cost_usd              = compute_cost
    self.status                = :completed
    transaction do
      save!
      track_event :completed, finish_reason: usage[:finish_reason]
    end
  end
end
