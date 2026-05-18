Phase 7 — OpenAI compatibility surface + polish
  
  Audit findings (what was actually done in phases 1–6)
  
  ┌───────────────────────────────────────────────┬───────────────────────────────────────┬──────────────────────────────────────────────────────────────────┐
  │                     Item                      │               Plan says               │                             Reality                              │
  ├───────────────────────────────────────────────┼───────────────────────────────────────┼──────────────────────────────────────────────────────────────────┤
  │ ApiToken model + authenticate                 │ Phase 1 Task 1.6 ships as dead code   │ ✅ Shipped (model + 3 tests), no fixture, no UI, no /v1/* caller │
  ├───────────────────────────────────────────────┼───────────────────────────────────────┼──────────────────────────────────────────────────────────────────┤
  │ Llm::OpenAi outbound adapter                  │ Phase 4 stub, "lands in Phase 7"      │ ❌ Still raise NotImplementedError                               │
  ├───────────────────────────────────────────────┼───────────────────────────────────────┼──────────────────────────────────────────────────────────────────┤
  │ Llm::Ollama outbound adapter                  │ Phase 4 stub, "lands in Phase 4 or 7" │ ❌ Still raise NotImplementedError                               │
  ├───────────────────────────────────────────────┼───────────────────────────────────────┼──────────────────────────────────────────────────────────────────┤
  │ app/services/llm/* layout                     │ Per § 7.1                             │ ⚠️  Refactored to app/clients/llm/* post-Phase-6                  │
  ├───────────────────────────────────────────────┼───────────────────────────────────────┼──────────────────────────────────────────────────────────────────┤
  │ Api::V1::* controllers                        │ Phase 7 deliverable                   │ ❌ Greenfield (no namespace at all)                              │
  ├───────────────────────────────────────────────┼───────────────────────────────────────┼──────────────────────────────────────────────────────────────────┤
  │ Rack::Attack gem                              │ Phase 7 § 15.2                        │ ❌ Not in Gemfile                                                │
  ├───────────────────────────────────────────────┼───────────────────────────────────────┼──────────────────────────────────────────────────────────────────┤
  │ PWA routes                                    │ Rails 8 stubs at app/views/pwa/       │ ⚠️  Stubs exist, routes commented out, manifest unbranded         │
  ├───────────────────────────────────────────────┼───────────────────────────────────────┼──────────────────────────────────────────────────────────────────┤
  │ Kamal deploy.yml                              │ Procfile parity                       │ ❌ Default template, single 192.168.0.1 host, no MOP volume      │
  ├───────────────────────────────────────────────┼───────────────────────────────────────┼──────────────────────────────────────────────────────────────────┤
  │ Phase 6 Task 6.23 (e2e swarm system test)     │ Required                              │ ❌ No test/system/swarm_test.rb                                  │
  ├───────────────────────────────────────────────┼───────────────────────────────────────┼──────────────────────────────────────────────────────────────────┤
  │ Phase 6 Task 6.24 (exit-criteria sweep + tag) │ Required                              │ ❌ No phase-6 tag                                                │
  ├───────────────────────────────────────────────┼───────────────────────────────────────┼──────────────────────────────────────────────────────────────────┤
  │ Phase 6 H1–H12 hardening gate                 │ Must-fix                              │ ❌ Untouched after the "fix issues" + "Refactor." commits        │
  └───────────────────────────────────────────────┴───────────────────────────────────────┴──────────────────────────────────────────────────────────────────┘
  
  Bottom line: Phase 6 didn't actually close. Phase 7 has to open with an epilogue task before any new code.
  
  ---
  Header
  
  - Goal: External clients post to /v1/responses (or /v1/chat/completions) with bearer ApiToken → streaming SSE back. App is installable as PWA, Kamal-deployable, with
   Rack::Attack throttles + API-token UI + command palette + conversation export + real Llm::OpenAi / Llm::Ollama outbound adapters.
  - Architecture: Inbound /v1/* via Api::V1::BaseController + OpenaiCompat::ResponsesAdapter (request → ChatSession+Message) + OpenaiCompat::ResponsesTranslator
  (internal events → OpenAI SSE frames). Message::Streamable#advance! gets a sse_writer: kwarg so the existing event loop fans to both Action Cable (chat UI) AND the
  open HTTP response (external clients), no duplicated streaming infra.
  - Exit criteria (Task 7.17): External HTTP client gets streaming SSE; app installable as PWA; Kamal deploy.yml shape-valid; Rack::Attack returns 429; Phase 6
  carry-overs closed; phase-6 AND phase-7 tagged.
  
  ---
  Task list (18 tasks)
  
  ┌─────┬─────────────────────────────────────────────────────────────────────────────┬────────────────────────────────────────────────────────────────────────────┐
  │  #   │                                    Task                                     │                                    Why                                    │
  ├──────┼─────────────────────────────────────────────────────────────────────────────┼───────────────────────────────────────────────────────────────────────────┤
  │ 7.0  │ Phase 6 epilogue + Phase 7 baseline                                         │ Close 6.23 e2e test + H1/H4/H8/H10 + tag phase-6 BEFORE Phase 7 code      │
  │      │                                                                             │ lands                                                                     │
  ├──────┼─────────────────────────────────────────────────────────────────────────────┼───────────────────────────────────────────────────────────────────────────┤
  │ 7.1  │ Real Llm::OpenAi streaming adapter (Faraday + chat-completions SSE)         │ Phase 4 stub still raises                                                 │
  ├──────┼─────────────────────────────────────────────────────────────────────────────┼───────────────────────────────────────────────────────────────────────────┤
  │ 7.2  │ Real Llm::Ollama streaming adapter (Faraday + NDJSON)                       │ Phase 4 stub still raises                                                 │
  ├──────┼─────────────────────────────────────────────────────────────────────────────┼───────────────────────────────────────────────────────────────────────────┤
  │ 7.3  │ Ollama auto-discovery on /settings/providers (probe :11434)                   │ Phase 7 spec deliverable                                                │
  ├──────┼───────────────────────────────────────────────────────────────────────────────┼─────────────────────────────────────────────────────────────────────────┤
  │ 7.4  │ Settings::ApiTokensController (list / create-shows-once / revoke)             │ First UI for Phase 1's dead-code model                                  │
  ├──────┼───────────────────────────────────────────────────────────────────────────────┼─────────────────────────────────────────────────────────────────────────┤
  │ 7.5  │ Api::V1::BaseController (bearer auth + tenant scoping + OpenAI-shape errors)  │ Foundation for 7.6–7.8                                                  │
  ├──────┼───────────────────────────────────────────────────────────────────────────────┼─────────────────────────────────────────────────────────────────────────┤
  │ 7.6  │ OpenaiCompat::ResponsesAdapter.to_internal (request translation)              │ OpenAI request → ChatSession+Message                                    │
  ├──────┼───────────────────────────────────────────────────────────────────────────────┼─────────────────────────────────────────────────────────────────────────┤
  │ 7.7  │ Api::V1::ResponsesController#create + SSE translator (response translation)   │ The actual endpoint; adds sse_writer: kwarg to                          │
  │      │                                                                               │ Message::Streamable#advance!                                            │
  ├──────┼───────────────────────────────────────────────────────────────────────────────┼─────────────────────────────────────────────────────────────────────────┤
  │ 7.8  │ Api::V1::ChatCompletionsController#create (legacy /v1/chat/completions)       │ Cursor/Continue/sgpt target this shape                                  │
  ├──────┼───────────────────────────────────────────────────────────────────────────────┼─────────────────────────────────────────────────────────────────────────┤
  │ 7.9  │ Rack::Attack throttles for /v1/* and /session                                 │ Brute-force protection (Rails.cache-backed via Solid Cache)             │
  ├──────┼───────────────────────────────────────────────────────────────────────────────┼─────────────────────────────────────────────────────────────────────────┤
  │ 7.10 │ Conversation export (markdown + JSON) as sub-route chat/<id>/export           │ Phase 7 spec deliverable                                                │
  ├──────┼───────────────────────────────────────────────────────────────────────────────┼─────────────────────────────────────────────────────────────────────────┤
  │ 7.11 │ Fork-from-message button on assistant messages                                │ Phase 1's Forkable controller has no UI hookup                          │
  ├──────┼───────────────────────────────────────────────────────────────────────────────┼─────────────────────────────────────────────────────────────────────────┤
  │ 7.12 │ Command palette (Stimulus + multi-resource search, Cmd-K)                     │ Hand-rolled, not cmdk (which is React)                                  │
  ├──────┼───────────────────────────────────────────────────────────────────────────────┼─────────────────────────────────────────────────────────────────────────┤
  │ 7.13 │ PWA manifest + service worker polish + uncomment routes                       │ Brand it, register SW, basic offline shell                              │
  ├──────┼───────────────────────────────────────────────────────────────────────────────┼─────────────────────────────────────────────────────────────────────────┤
  │ 7.14 │ Kamal deploy parity with Procfile (web + job + supervisor roles + storage     │ deploy.yml rewrite                                                      │
  │      │ volume)                                                                       │                                                                         │
  ├──────┼───────────────────────────────────────────────────────────────────────────────┼─────────────────────────────────────────────────────────────────────────┤
  │ 7.15 │ Path-branched Rack::Attack 429 responder (HTML for /session, JSON for /v1/*)  │ UX polish on 7.9                                                        │
  ├──────┼───────────────────────────────────────────────────────────────────────────────┼─────────────────────────────────────────────────────────────────────────┤
  │ 7.16 │ End-to-end OpenAI compat integration test                                     │ The exit-criterion test                                                 │
  ├──────┼───────────────────────────────────────────────────────────────────────────────┼─────────────────────────────────────────────────────────────────────────┤
  │ 7.17 │ Phase 7 exit criteria + verification + tag phase-7                            │                                                                         │
  └──────┴───────────────────────────────────────────────────────────────────────────────┴─────────────────────────────────────────────────────────────────────────┘
  
  ---
  Test-helper conventions (mandatory before tasks start)
  
  1. ApiBearerHelpers — issue_api_token!(user:) + bearer_headers(raw) — added to test_helper.rb in Task 7.5 Step 4.
  2. SseAssertions — assert_sse_event(body, type:, contains:) — parses text/event-stream body into frame hashes. Created in test/support/sse_assertions.rb in Task 7.7.
  3. Faraday + WebMock stubbing for OpenAI/Ollama SSE — fixtures shipped at test/fixtures/files/openai_stream.sse and ollama_stream.ndjson. Never live API per 
  [[feedback_no_production_resources]] and the no-VCR rule from CLAUDE.md.
  
  ---
  Phase 7 hardening gate (H1–H12)
  
  Predicted; refine after a 4-parallel-agent review post-7.17:
  
  - H1 — Cross-tenancy on /v1/* (no chat_session_id honored from untrusted body)
  - H2 — ActionController::Live thread starvation (document + bump RAILS_MAX_THREADS in deploy.yml)
  - H3 — ApiToken.authenticate timing leak (mitigated by per-prefix Rack::Attack)
  - H4 — ResponsesAdapter model coercion robustness
  - H5 — Rack::Attack cache prefix per worker in test env
  - H6 — Cost surfacing in /v1/* response (final event: response.usage frame)
  - H7 — Service worker cache name vs deploy fingerprint
  - H8 — (folded into Task 7.12 directly — Command palette renders with document.createElement + textContent, no innerHTML)
  - H9 — PWA SW must not cache bearer-tokenized requests
  - H10 — Kamal supervisor + web roles share the same storage volume
  - H11 — Conversation export cap (MAX_EXPORT_MESSAGES = 5_000 → 413 with JSON hint)
  - H12 — Chat-completions adapter concatenates multiple role:system messages (OpenAI parity)
  
  ---
  Phase 7.5 slip candidates
  
  1. OAuth device-code flow at /settings/oauth_device_code (parent plan flagged "minimal, deferrable")
  2. Streaming usage frame (event: response.usage mid-stream)
  3. Per-token rate-limit caps via scopes
  4. /v1/models endpoint
  5. /v1/files (skip indefinitely)
  6. WebSocket variant of /v1/responses (only if Cursor demands it)
  7. Auto-promote Ollama to default provider when it's the only one
  
  ---
  Key decisions logged
  
  - ActionController::Live for /v1/*, not job-backed cursor — OpenAI contract requires holding HTTP open.
  - Faraday, not the community openai gem — closer to our anthropic SDK pattern, smaller bundler-audit surface.
  - app/clients/openai_compat/ lives, not app/services/ — Phase 6 refactor moved everything to app/clients/.
  - Bearer scopes stored but not enforced — UX of "what scope does X need?" needs more thought; deferred to follow-up.
  - bin/agents_supervisor is a Kamal role, not solid_queue_in_puma-style embed — mirrors Procfile.dev.
  - Command palette hand-rolled, not cmdk pin (parent plan said cmdk, but cmdk is React).
  - Phase 6 Task 6.23 lands FIRST in Task 7.0 — otherwise a Phase 7 regression in shared Message::Streamable would be invisible.
  - Rack::Attack via Solid Cache — no new infra.
  
  ---
  Sample task structure (Task 7.7, the core one)
  
  ## Task 7.7 — Api::V1::ResponsesController#create + SSE response translation
  
  **Files:**
  - Modify: app/models/message/streamable.rb (add `with_sse_writer:` kwarg)
  - Create: app/controllers/api/v1/responses_controller.rb
  - Create: app/clients/openai_compat/responses_translator.rb
  - Modify: config/routes.rb
  - Create: test/clients/openai_compat/responses_translator_test.rb
  - Create: test/controllers/api/v1/responses_controller_test.rb
  - Create: test/support/sse_assertions.rb
  
  - [ ] Step 1: Failing translator test (3 assertions: text_delta → response.output_text.delta, message_start → response.created, message_stop → response.completed)
  - [ ] Step 2: Translator impl (35-line module, returns nil for unhandled event types)
  - [ ] Step 3: One-line addition to Message::Streamable#advance! signature (`sse_writer: nil` kwarg, threaded recursively, called inside the existing event loop)
  - [ ] Step 4: Controller (ActionController::Live, response.stream.write per frame, ensure-close, rescue ArgumentError → 400 OpenAI-shape)
  - [ ] Step 5: Failing controller test (3 cases: streaming → SSE frames; stream:false → single JSON; missing input → 400)
  - [ ] Step 6: bin/rails test ...
  - [ ] Step 7: Commit "Phase 7 Task 7.7: Api::V1::ResponsesController + SSE translator"
  
  Every task in the plan follows this shape — failing test → minimal impl → run → expected output → commit.
