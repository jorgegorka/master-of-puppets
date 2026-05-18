module OpenaiCompat
  # Translates internal `Message::Streamable` stream events into OpenAI
  # Responses-API SSE frame hashes (`{ event:, data: }`). Stateful per stream:
  # the caller threads a `Context` value across calls so we can accumulate the
  # cumulative text needed for the terminal `response.output_text.done` /
  # `response.completed` frames.
  #
  # Tool-call frames (`response.function_call_arguments.delta`,
  # function_call output items) are deferred to Phase 7.5 — the minimum-viable
  # surface for Cursor/Continue/sgpt is text-only.
  module ResponsesTranslator
    # Per-stream state carried across translate() calls. `text_so_far` is
    # appended on every `:text_delta` event so the terminal frames can ship
    # the full assistant message without re-reading the DB on every call.
    Context = Struct.new(:response_id, :model, :text_so_far, :assistant_message, keyword_init: true) do
      def initialize(**kw)
        super
        self.text_so_far ||= +""
      end
    end

    module_function

    # Returns an Array of frame Hashes (`{ event: String, data: Hash }`).
    # Returns `[]` for unhandled event types so the caller can `.each` blindly.
    # NEVER raises — translation failures should fall through rather than
    # killing the HTTP stream.
    #
    # `:message_stop` is intentionally NOT translated here. The terminal
    # `response.completed` frame ships token usage, but `finalize!` only
    # writes usage to the DB AFTER `advance!`'s stream loop has exited —
    # emitting from inside the loop would always read pre-write zeros. The
    # controller calls `completed_frame(ctx)` directly after `advance!`
    # returns, by which time the assistant message has its real token counts.
    def translate(event, ctx)
      case event[:type]
      when :message_start       then [ created_frame(event, ctx) ]
      when :content_block_start then content_block_added_frames(event)
      when :text_delta          then [ output_text_delta_frame(event, ctx) ]
      when :content_block_stop  then [ output_text_done_frame(ctx) ]
      else []
      end
    end

    # --- frame builders ----------------------------------------------------

    def created_frame(event, ctx)
      ctx.response_id = "resp_#{SecureRandom.hex(12)}"
      ctx.model       = event[:model] || ctx.model
      {
        event: "response.created",
        data: {
          type:     "response.created",
          response: {
            id:     ctx.response_id,
            object: "response",
            model:  ctx.model,
            status: "in_progress",
            output: []
          }
        }
      }
    end

    # Only emit an `output_item.added` for text blocks. Tool-use blocks need
    # a different shape (`function_call`) and are deferred — returning `[]`
    # here keeps the stream coherent until that lands.
    def content_block_added_frames(event)
      block = event[:block]
      return [] unless block.is_a?(Hash) && (block[:type] || block["type"]).to_s == "text"

      [ {
        event: "response.output_item.added",
        data: {
          type:         "response.output_item.added",
          output_index: 0,
          item:         {
            id:      "msg_#{SecureRandom.hex(8)}",
            type:    "message",
            role:    "assistant",
            content: []
          }
        }
      } ]
    end

    def output_text_delta_frame(event, ctx)
      ctx.text_so_far << event[:text].to_s
      {
        event: "response.output_text.delta",
        data: {
          type:          "response.output_text.delta",
          output_index:  0,
          content_index: 0,
          delta:         event[:text].to_s
        }
      }
    end

    def output_text_done_frame(ctx)
      {
        event: "response.output_text.done",
        data: {
          type:          "response.output_text.done",
          output_index:  0,
          content_index: 0,
          text:          ctx.text_so_far.dup
        }
      }
    end

    # PUBLIC — called by `Api::V1::ResponsesController#stream_sse` AFTER
    # `advance!` returns (and `finalize!` has written `prompt_tokens` /
    # `completion_tokens` to the DB). `usage_for` reloads the assistant
    # message so the frame ships real token counts, not the pre-write zeros
    # any mid-loop emission would observe.
    def completed_frame(ctx)
      {
        event: "response.completed",
        data: {
          type:     "response.completed",
          response: {
            id:     ctx.response_id,
            object: "response",
            model:  ctx.model,
            status: "completed",
            output: [ {
              type:    "message",
              role:    "assistant",
              content: [ { type: "output_text", text: ctx.text_so_far.dup } ]
            } ],
            usage:  usage_for(ctx)
          }
        }
      }
    end

    # Pull final token counts off the assistant message. We reload because
    # `finalize!` writes them after the `:message_stop` event has fanned
    # through the loop; without a reload we'd ship zeros.
    def usage_for(ctx)
      msg = ctx.assistant_message
      msg = msg.reload if msg.respond_to?(:reload)
      input  = msg&.prompt_tokens.to_i
      output = msg&.completion_tokens.to_i
      {
        input_tokens:  input,
        output_tokens: output,
        total_tokens:  input + output
      }
    end
  end
end
