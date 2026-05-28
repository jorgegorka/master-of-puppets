module Api
  module V1
    # POST /v1/chat/completions — OpenAI Chat Completions API endpoint
    # (the legacy/dominant wire shape: Cursor, Continue, sgpt, and most
    # langchain integrations target this URL, not /v1/responses).
    #
    # Two modes, mirroring `ResponsesController`:
    #
    #   * `stream: true`  → ActionController::Live with text/event-stream.
    #                       Frames are `data: <json>\n\n` only (no
    #                       `event:` lines — chat-completions doesn't use
    #                       named events). Terminates with `data: [DONE]`.
    #
    #   * `stream: false` → blocks until `advance!` returns, then renders a
    #                       single `chat.completion` JSON envelope.
    #
    # Tool-call frames are deferred to Phase 7.5 — the translator only handles
    # text deltas today.
    class ChatCompletionsController < BaseController
      # Each /v1/chat/completions stream pins one Puma thread for the full
      # duration of the LLM turn. Same caveat as ResponsesController: with
      # RAILS_MAX_THREADS=3 only three streamers can run concurrently.
      include ActionController::Live

      before_action -> { require_scope!("chat") }

      def create
        _chat, assistant = OpenaiCompat::ChatCompletionsAdapter.to_internal(
          request.parameters, user: Current.user
        )

        if stream?
          stream_sse(assistant)
        else
          advance_and_render(assistant)
        end
      rescue OpenaiCompat::ChatCompletionsAdapter::InvalidRequestError => e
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
            ctx = OpenaiCompat::ChatCompletionsTranslator::Context.new(
              assistant_message: assistant,
              model:             assistant.model
            )
            render json: OpenaiCompat::ChatCompletionsTranslator.full_response(ctx)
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
          # Tell nginx (and friends) not to buffer the response.
          response.headers["X-Accel-Buffering"] = "no"

          ctx    = OpenaiCompat::ChatCompletionsTranslator::Context.new(
            assistant_message: assistant,
            model:             assistant.model
          )
          writer = ->(event) { write_translated_chunks(ctx, event) }

          assistant.advance!(sse_writer: writer)

          # `finalize!` has now persisted token counts on the assistant
          # message. Emit the terminal finish + usage chunks here — NOT from
          # inside the translator's :message_stop arm, which would always ship
          # zeros (fires before `finalize!` writes).
          OpenaiCompat::ChatCompletionsTranslator.completed_frames(ctx).each do |chunk|
            write_chunk(chunk)
          end

          # OpenAI's stream terminates with this literal sentinel. langchain
          # and Cursor both rely on it to release their stream readers.
          response.stream.write("data: [DONE]\n\n")
        ensure
          response.stream.close
        end

        def write_translated_chunks(ctx, event)
          OpenaiCompat::ChatCompletionsTranslator.translate(event, ctx).each do |chunk|
            write_chunk(chunk)
          end
        end

        def write_chunk(chunk)
          response.stream.write("data: #{JSON.generate(chunk)}\n\n")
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
