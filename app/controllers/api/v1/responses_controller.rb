module Api
  module V1
    # POST /v1/responses — OpenAI Responses API endpoint.
    #
    # Two modes:
    #
    #   * `stream: true`  → ActionController::Live response with
    #                       `text/event-stream`. Each internal stream event is
    #                       translated to one-or-more OpenAI SSE frames and
    #                       flushed to the wire as it happens.
    #
    #   * `stream: false` → blocks until `advance!` returns, then renders a
    #                       single OpenAI-shape JSON envelope. Same wire shape
    #                       as the terminal `response.completed` SSE frame.
    #
    # The chat/message records persist in either case; the SSE mode just
    # multiplexes the existing streaming loop onto the open HTTP socket.
    class ResponsesController < BaseController
      # Each /v1/responses stream pins one Puma thread for the full duration
      # of the LLM turn. With RAILS_MAX_THREADS=3, three concurrent streamers
      # saturate the pool. Bump to a higher thread count (Task 7.14 deploy.yml)
      # before promoting to production.
      include ActionController::Live

      before_action -> { require_scope!("chat") }

      def create
        chat_session, assistant = OpenaiCompat::ResponsesAdapter.to_internal(
          request.parameters, user: Current.user
        )

        if stream?
          stream_sse(assistant)
        else
          advance_and_render(assistant)
        end
      rescue OpenaiCompat::ResponsesAdapter::InvalidRequestError => e
        render_invalid_request(e.message)
      rescue ArgumentError => e
        # Defensive: any coercion path inside the adapter or translator that
        # surfaces as ArgumentError still maps to a 400 OpenAI-shape envelope
        # rather than a 500.
        render_invalid_request(e.message)
      end

      private
        # Synchronous (stream:false) turn. `advance!` re-raises
        # ToolLoopExceeded / StandardError but swallows Llm::RateLimited
        # internally (it enqueues a retry job and flips the message to
        # :rate_limited), so the rate-limit branch is detected from the
        # message's terminal status rather than a rescue.
        def advance_and_render(assistant)
          assistant.advance!

          if assistant.rate_limited?
            render_rate_limited(DEFAULT_RETRY_AFTER)
          elsif assistant.failed?
            render_server_error
          else
            render json: build_completed_envelope(assistant)
          end
        rescue Llm::RateLimited => e
          render_rate_limited(e.retry_after)
        rescue Llm::ToolLoopExceeded
          render_server_error("The model exceeded the maximum number of tool iterations.")
        rescue StandardError
          render_server_error
        end

        # The provider-advised retry interval is not persisted on the message
        # (advance! only carries it into the AdvanceJob's wait), so fall back to
        # a conservative default when we can't recover the exact value.
        DEFAULT_RETRY_AFTER = 5

        def stream?
          ActiveModel::Type::Boolean.new.cast(request.parameters[:stream])
        end

        def stream_sse(assistant)
          response.headers["Content-Type"]      = "text/event-stream"
          response.headers["Cache-Control"]     = "no-cache"
          # Tell nginx (and friends) not to buffer the response. SSE is
          # useless if a proxy holds the whole stream until completion.
          response.headers["X-Accel-Buffering"] = "no"

          ctx    = OpenaiCompat::ResponsesTranslator::Context.new(assistant_message: assistant)
          writer = ->(event) { write_sse_frames(ctx, event) }

          assistant.advance!(sse_writer: writer)

          # `finalize!` has now persisted `prompt_tokens` / `completion_tokens`
          # on the assistant message. Emit the terminal frame here — NOT from
          # inside the translator's `:message_stop` arm, which fires mid-loop
          # (before `finalize!` writes) and would always ship zero tokens.
          write_completed_frame(ctx)
        ensure
          response.stream.close
        end

        # Translate one internal event into 0..N SSE frames and write them to
        # the wire. Errors from a closed stream (client disconnected) bubble
        # up to the `ensure` block in `stream_sse`.
        def write_sse_frames(ctx, event)
          OpenaiCompat::ResponsesTranslator.translate(event, ctx).each do |frame|
            write_frame(frame)
          end
        end

        # Terminal frame. Emitted from the controller (not the translator)
        # so it runs after `advance!` returns — by which time `finalize!`
        # has persisted real token counts to the assistant message.
        def write_completed_frame(ctx)
          write_frame(OpenaiCompat::ResponsesTranslator.completed_frame(ctx))
        end

        def write_frame(frame)
          response.stream.write("event: #{frame[:event]}\n")
          response.stream.write("data: #{JSON.generate(frame[:data])}\n\n")
        end

        # Non-streaming JSON envelope: mirror the `response.completed` SSE
        # frame's `response` payload so the wire shape is identical whether
        # the client chose `stream: true` or not.
        def build_completed_envelope(assistant)
          assistant.reload
          text = collect_output_text(assistant)
          input  = assistant.prompt_tokens.to_i
          output = assistant.completion_tokens.to_i
          {
            id:     "resp_#{SecureRandom.hex(12)}",
            object: "response",
            model:  assistant.model,
            status: "completed",
            output: [ {
              type:    "message",
              role:    "assistant",
              content: [ { type: "output_text", text: text } ]
            } ],
            usage:  {
              input_tokens:  input,
              output_tokens: output,
              total_tokens:  input + output
            }
          }
        end

        def collect_output_text(assistant)
          Array(assistant.content_blocks).filter_map do |block|
            next unless block.is_a?(Hash) && block["type"] == "text"

            block["text"].to_s
          end.join
        end

        def render_invalid_request(message)
          render_openai_error(
            message: message,
            type:    "invalid_request_error",
            code:    "invalid_request",
            status:  :bad_request
          )
        end
    end
  end
end
