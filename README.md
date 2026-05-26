# Master of Puppets

_I'm pulling your strings_

A self-hosted LLM chat and agent orchestration platform built on Rails 8.1.

Master of Puppets (MoP) is a single-Rails-process + sidecar-supervisor application that lets a technical operator run real multi-agent LLM work — multi-turn chat with tool use, cron-scheduled prompts, multi-agent "swarm" missions, tmux-backed terminals, MCP tool calls, and per-user skill packs — without renting any of it from a vendor. Everything lives on disk in a workspace you own; the database is SQLite; the queue, cache, and pub-sub are all `solid_*` gems on the same SQLite cluster. No Redis, no Node bundler, no external services other than the LLM provider(s) you choose to talk to.

It is single-user by default (the first account to register becomes the bootstrap admin), but the data model is multi-tenant from the ground up — `Current.user` for ownership, `Current.project` for the working-directory the operator is acting on.

## What it does

- **Projects** — every chat, scheduled job, swarm mission, and terminal belongs to a `Project`, which pins a working directory on disk. Switch projects from the navbar and the next chat's `run_shell`, the next mission's tmux workers, and the next terminal all land in the project's `working_directory`. A default project is auto-created for each user on first sign-in; add more from `/projects` to juggle several codebases without a re-login.
- **Chat** — multi-turn LLM conversations with streaming responses, internal tools, MCP tools, and per-user skill packs that inject SKILL.md content + tools into the prompt. Fork from any assistant message; export the conversation to Markdown or JSON.
- **Scheduled Jobs** — cron prompts that run on the LLM on a recurring schedule. Each execution records a `JobRun` with cost, latency, and output, so a scheduled prompt is a first-class artifact reviewable later from the dashboard.
- **Swarm** — give the system a goal; it decomposes the goal into `SwarmAssignment`s and dispatches each to an `AgentProfile` running in its own tmux worker rooted in the active project's directory. A live kanban tracks progress. Auto-mode advances the mission on a recurring orchestrator tick; manual-mode advances on a keystroke.
- **Skills** — Markdown `SKILL.md` files on disk, indexed in SQLite FTS, installable and enableable per user. A skill can declare LLM tools that get merged into the chat tool list when enabled.
- **Memory** — Markdown notes under `${MOP_HOME}/memory/`, FTS-indexed, hot-reloaded the instant a file changes on disk. The `MEMORY.md` index is always loaded into context.
- **Terminals** — tmux-backed PTY sessions piped to ActionCable for live in-browser interaction. Sessions persist across reloads; an admin-only `run_shell` tool lets chat drive bounded commands.
- **MCP servers** — outbound HTTP MCP tool calls, configured per user. Connect external systems (issue trackers, search, internal APIs) and their tools become available in every chat and swarm assignment.
- **OpenAI-compatible API** — `/v1/chat/completions` and `/v1/responses` endpoints for using MoP as a drop-in backend from any OpenAI-SDK client. Per-user bearer tokens, throttling, and usage tracking apply.
- **Dashboard + Command Palette** — keyboard-first operations console with `⌘K`, live status pulses, run rollups, and recent activity at a glance.

### Example workflows

- **Switch codebases without switching tabs.** Add a second project at `/projects` pointing at another repo on disk, flip to it from the navbar dropdown, and the same chat / jobs / swarm UI now operates on that codebase — `run_shell` lands there, swarm workers spawn there, terminals open there.
- **Morning digest, automatic.** A scheduled job runs at 09:00 every weekday, calls a `git log` tool and a Linear MCP tool, and summarizes both into a short report. Open the dashboard, read the latest run, drill into the `JobRun` for cost and latency.
- **Decompose, dispatch, intervene.** Open `/swarm/missions/new` and type a goal ("Audit the auth module and draft a migration plan"). MoP decomposes it into assignments, dispatches each to an agent profile running in tmux rooted in the active project, and shows them progressing on a kanban. Pause, edit, or take over any card without leaving the page.
- **Drop-in OpenAI replacement.** Point any OpenAI-SDK client at `https://your-mop-host/v1` with a MoP API token. Requests route through your configured Anthropic / OpenAI / Ollama backend with your skills and tools active, and every call lands in your usage ledger.
- **A skill that ships in seconds.** Write a `SKILL.md` under `${MOP_HOME}/skills/my-skill/` and save it. The watcher reindexes within a second; the skill appears in the install list, and once enabled, its tools are live on the next chat turn — no rebuild, no restart.
- **Long-running terminal at hand.** Open a terminal in the browser, attach to a persistent tmux session running on the server, and keep it alive across tabs and reloads.

### Why Master of Puppets

- **Self-hosted, with the workspace on disk.** Skills, memory, profiles, and artifacts live as plain files under `${MOP_HOME}`. Edit them in any editor; version them in any repo. No vendor account on the agent layer.
- **Auditable.** Every action emits an `Event`; every LLM call records tokens and cost. Nothing happens off the books.
- **One process, one sidecar.** No Redis, no Node bundler, no microservices. `bin/dev` runs the whole stack on a laptop; Kamal ships the same three roles in production.
- **Multi-tenant from the model layer up.** Bootstrap as a single user today; add users tomorrow without a rewrite. `Current.user` scopes ownership; `Current.project` scopes the working directory. Both are picked up automatically by lambda defaults on `belongs_to`.
- **Provider-agnostic.** Anthropic, OpenAI, and Ollama sit behind one adapter interface. Switch the model on a chat without touching the prompt.
- **Keyboard-first.** `⌘K` reaches every surface; hover-only functionality is treated as a bug.

The product surface is described in [`PRODUCT.md`](PRODUCT.md) and the visual design direction in [`DESIGN.md`](DESIGN.md). For developer guidance and code conventions, see [`CLAUDE.md`](CLAUDE.md).

## Architecture at a glance

```
┌──────────────────────────────────────────────────────────┐
│  Rails 8.1 (Puma)                                        │
│  ├── Hotwire (Turbo + Stimulus, importmap, custom CSS)   │
│  ├── ActionCable: Chat, Jobs, Swarm, Terminal, Dashboard │
│  ├── Solid Queue worker (recurring jobs in-process)      │
│  └── LLM adapters: Anthropic, OpenAI, Ollama             │
└──────────────────────────────────────────────────────────┘
              │ JSON-RPC 2.0 over UNIX socket
              ▼
┌──────────────────────────────────────────────────────────┐
│  bin/agents_supervisor (Ruby sidecar)                    │
│  ├── tmux session bridges (terminals + swarm workers)    │
│  ├── shell.run (rlimits, env scrubbing, admin-only)      │
│  └── Listen-based watchers for memory + skills           │
└──────────────────────────────────────────────────────────┘
              │
              ▼
┌──────────────────────────────────────────────────────────┐
│  ${MOP_HOME}/                                            │
│  ├── memory/    Markdown notes, FTS-indexed              │
│  ├── skills/    SKILL.md files, FTS-indexed              │
│  ├── profiles/  Agent profiles authored on disk          │
│  ├── projects/  Optional per-project scratch dirs        │
│  ├── artifacts/ Run outputs                              │
│  └── logs/                                               │
└──────────────────────────────────────────────────────────┘
```

### Key architectural choices

- **Multi-database SQLite.** Five Rails 8 databases (`primary`, `content`, `cache`, `queue`, `cable`) backed by SQLite. `solid_cache` / `solid_queue` / `solid_cable` provide the cache / job queue / pub-sub layers. The `content` database holds FTS indexes for memory and skills.
- **Sidecar supervisor for things Rails can't safely own.** `bin/agents_supervisor` owns the tmux bridges, the bounded `shell.run` implementation, and the file watchers. Rails talks to it over a UNIX socket using line-delimited JSON-RPC 2.0; every value flowing into a tmux argv passes through `Integer(...)` at a single chokepoint.
- **LLM provider abstraction.** `Llm::Client.for(provider:)` returns an adapter (Anthropic / OpenAI / Ollama) that implements one streaming interface. Tests stub at this boundary — never against a live API, never via VCR.
- **Message advance loop.** `Message::Streamable#advance!` streams from the model, executes any emitted tool calls (internal + MCP + skill-provided), appends tool results, and recurses up to a bounded depth.
- **Multi-tenancy via `Current`.** `Current.user` and `Current.project` are set per request; models lean on `belongs_to :user, default: -> { Current.user }` and a `HasProject` concern (`belongs_to :project, default: -> { Current.project }`) so user + project scoping happens automatically. `Project#working_directory` is the cwd `run_shell` runs in and the directory swarm tmux workers spawn from.
- **Background jobs as `_now` / `_later` pairs.** Every domain method that can run in the background is exposed twice — once synchronous, once enqueueing — so tests can drive them inline.
- **RESTful nesting, never custom action routes.** Pause / start / archive / cancel are modeled as singular sub-resources with `create` / `destroy`.

## Requirements

- **Ruby 3.4.8** (see `.ruby-version`).
- **SQLite ≥ 2.1**, with FTS5 enabled (the standard `sqlite3` gem build includes it).
- **tmux** in `$PATH` (required for terminals and swarm workers).
- **foreman** (for `bin/dev`, which runs the three Procfile processes).
- **Optional:** an [Anthropic](https://anthropic.com) / [OpenAI](https://openai.com) / [Ollama](https://ollama.ai) endpoint plus credentials. Provider credentials are configured **per user** through the in-app Provider Configs UI — there is no `ANTHROPIC_API_KEY` environment variable to set globally.

## Quick start

```bash
# Idempotent: installs gems, prepares all five databases, runs seeds
bin/setup --skip-server

# Run web + Solid Queue worker + agents supervisor under foreman
bin/dev
```

Then open <http://localhost:3000>, register the first account (it becomes the bootstrap admin), add a Provider Config with your LLM API key, and start a chat. A default project pinned to the repo root is created for you on first sign-in; add more from `/projects` if you want to run MoP against other codebases.

To reset everything (drop databases, re-seed, copy seed skills into `${MOP_HOME}/skills/`):

```bash
bin/setup --reset
```

### Why three processes

`Procfile.dev` runs:

| Process      | Command                            | Purpose                                                        |
|--------------|------------------------------------|----------------------------------------------------------------|
| `web`        | `bin/rails server -p 3000`         | Puma — serves HTTP + ActionCable.                              |
| `worker`     | `bin/rails solid_queue:start`      | Solid Queue worker + recurring jobs from `config/recurring.yml`. |
| `supervisor` | `bin/agents_supervisor`            | tmux bridges, `shell.run`, memory + skills watchers.           |

All three are required for the full app to function locally. The supervisor is talked to by Rails over a UNIX socket — if it's not running, terminals and swarm workers won't come up.

## Configuration

The app reads only a handful of environment variables; most configuration lives in the database (provider credentials, scheduled jobs, MCP servers, skills) and on disk under `${MOP_HOME}`.

| Variable                                | Default                              | Purpose                                                                 |
|-----------------------------------------|--------------------------------------|-------------------------------------------------------------------------|
| `MOP_HOME`                              | `storage/workspace/`                 | Workspace root: `memory/`, `skills/`, `profiles/`, `artifacts/`, `logs/`. |
| `MOP_SUPERVISOR_SOCKET`                 | `tmp/sockets/agents_supervisor.sock` | UNIX socket the supervisor listens on (mode `0600`).                    |
| `MOP_ENABLE_RUN_SHELL`                  | `false` in production                | Enables the admin-only `run_shell` internal tool.                       |
| `MOP_DEFAULT_MODEL`                     | —                                    | Forces a specific default Anthropic model (must be in `Llm::Pricing::TABLE`). |
| `MOP_RACK_ATTACK_ENABLED`               | off in dev, on in prod               | Toggles `Rack::Attack` throttling.                                      |
| `MOP_RACK_ATTACK_SIGN_IN_LIMIT`         | `5`                                  | Sign-in attempts per period.                                            |
| `MOP_RACK_ATTACK_API_V1_LIMIT`          | `60`                                 | `/v1/*` requests per period.                                            |

The workspace bootstraps itself on first boot: `config/initializers/workspace_bootstrap.rb` creates the directory tree and copies `db/seeds/skills/**/SKILL.md` into `${MOP_HOME}/skills/`. The on-disk file is always the source of truth — seed copy never clobbers an existing file.

## Testing

```bash
bin/rails test                                # parallelized minitest suite
bin/rails test test/models/skill_test.rb      # single file
bin/rails test test/models/skill_test.rb:42   # by line
bin/rails test:system                         # Capybara / Selenium
```

The full CI pipeline:

```bash
bin/ci    # rubocop + bundler-audit + importmap audit + brakeman + tests + seed sanity check
```

Tests **never** hit a live LLM API and **never** use VCR cassettes. All LLM streaming is stubbed at the adapter boundary via `LlmStubs#with_stubbed_llm`. `webmock` blocks net access except for loopback (so chromedriver works).

## Deployment

Deployment is configured for [Kamal](https://kamal-deploy.org) (`config/deploy.yml`). The container image is built from the included `Dockerfile`. The Kamal config defines three roles — `web`, `worker`, `supervisor` — matching the local Procfile, and pins a shared volume so all three roles see the same `${MOP_HOME}`.

## Project layout

```
app/
├── channels/         ActionCable channels: chat, jobs, swarm, terminal, dashboard
├── clients/llm/      LLM adapter interface + Anthropic / OpenAI / Ollama implementations + pricing
├── controllers/      Thin controllers; sub-resources nested under module: parent_resource
├── jobs/             ApplicationJob subclasses; *_later pairs for every sync action
├── models/
│   ├── concerns/     Shared mixins: Eventable, Searchable
│   └── <model>/      Per-model concerns (e.g. message/streamable.rb, swarm_mission/decomposable.rb)
├── tools/            Internal tools + MCP tool wrapper
└── views/            ERB + Hotwire; custom-CSS design system (no Tailwind, no Bootstrap)

bin/
├── agents_supervisor   The sidecar process (tmux + shell.run + file watchers)
├── dev                 foreman-driven web + worker + supervisor
├── setup               idempotent local setup
└── ci                  rubocop + bundler-audit + importmap audit + brakeman + tests

config/
├── database.yml        primary + content + cache + queue + cable
├── recurring.yml       scheduler_tick, swarm_orchestrator, sweeps, event_prune
├── routes.rb           RESTful, sub-resources nested under module:
└── initializers/       workspace_bootstrap, agents_supervisor_client, rack_attack, ...

db/
├── seeds.rb            bootstrap admin (in dev), default provider configs, …
├── seeds/agent_profiles.yml
└── seeds/skills/**     SKILL.md files copied into ${MOP_HOME}/skills/ on first boot

docs/
├── patterns-and-best-practices.md   Code conventions (concerns, scopes, *_now/*_later)
├── style-guide.md                   Custom-CSS design system reference
└── testing-guide.md
```

## Conventions

The code follows the conventions in [`docs/patterns-and-best-practices.md`](docs/patterns-and-best-practices.md) (concern-driven models, intention-revealing APIs, business-language scopes, thin controllers, `_now` / `_later` job pattern, multi-tenancy via `Current`) and [`docs/style-guide.md`](docs/style-guide.md) (custom CSS with `@layer`, OKLCH color, semantic custom properties, logical properties). Ruby style is `rubocop-rails-omakase`.

If you are using Claude Code or another AI assistant in this repo, see [`CLAUDE.md`](CLAUDE.md) — it captures the architectural assumptions an assistant needs in order to make safe changes (especially around the supervisor / shell / tmux boundary).

## Security notes

- The `run_shell` internal tool is admin-only and disabled by default in production (`MOP_ENABLE_RUN_SHELL=false`).
- Every value flowing from JSON-RPC params into a shell-evaluated tmux argument is coerced via `Integer(...)` at the chokepoint in `bin/agents_supervisor`. Do not add a method that bypasses this.
- The supervisor UNIX socket is created mode `0600`.
- `run_shell` env scrubbing (`SCRUBBED` in `ShellBridge`) is the canonical list of secrets that must never reach a child process — add to it if you introduce new env-borne secrets.
- `Rack::Attack` throttles sign-in and `/v1/*` traffic in production by default.

## Contributing

This is an open source project. Issues and pull requests are welcome. Before submitting a PR:

1. Run `bin/ci` locally and make sure it's green.
2. Match the conventions in `docs/patterns-and-best-practices.md` and `docs/style-guide.md`.
3. Keep tests stubbed at the LLM adapter boundary — no live API calls, no cassettes.
4. If your change touches the supervisor / shell / tmux paths, re-read the relevant section of `CLAUDE.md` first; that surface has hard rules.
