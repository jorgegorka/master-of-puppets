require "test_helper"
require "socket"

# Spawns bin/agents_supervisor as a subprocess against an isolated UNIX
# socket and a sandbox MOP_HOME, then exercises the swarm.* RPC family.
# Mirrors the SupervisorV2Test harness so the boot/teardown contract stays
# uniform across versions. Skips on hosts without tmux installed.
class SupervisorV3Test < ActiveSupport::TestCase
  BOOT_WAIT = 5.0

  setup do
    skip "tmux missing on this host" unless system("which tmux >/dev/null 2>&1")

    suffix    = "#{Process.pid}_#{object_id}"
    @socket   = Rails.root.join("tmp/sockets/agents_supervisor_v3_test_#{suffix}.sock")
    @mop_home = Rails.root.join("tmp/test_mop_home_v3_#{suffix}")
    # Per-test tmux server socket. Parallel workers all share the host's
    # default tmux server, so the kill-server branch below would otherwise
    # evict every other worker's swarm sessions and produce flaky
    # "internal error" responses on unrelated send_keys/close_worker calls.
    @tmux_socket = "mop-v3-#{suffix}"
    # Per-test stub-bin directory: tests that exercise the claude-cli
    # readiness wait drop a fake `claude` script here and prepend the
    # directory to the supervisor's PATH.
    @stub_bin = Rails.root.join("tmp/test_stub_bin_v3_#{suffix}")
    FileUtils.rm_f(@socket)
    FileUtils.mkdir_p(@mop_home.join("memory"))
    FileUtils.mkdir_p(@mop_home.join("skills"))
    FileUtils.mkdir_p(@stub_bin)

    env = {
      "MOP_SUPERVISOR_SOCKET"    => @socket.to_s,
      "MOP_HOME"                 => @mop_home.to_s,
      "MOP_TMUX_SOCKET"          => @tmux_socket,
      "RAILS_ENV"                => Rails.env,
      # Planted secrets: the shell.run allowlist test asserts none of these
      # reach the child process spawned by ShellBridge#run.
      "ANTHROPIC_API_KEY"        => "sk-ant-leak-canary",
      "DATABASE_URL"             => "postgres://leak-canary",
      "AWS_SECRET_ACCESS_KEY"    => "leak-canary",
      # Absolute-path override avoids zsh/login-shell rc files resetting
      # PATH inside the tmux-spawned worker shell and silently routing the
      # readiness-wait tests to the host's real `claude` binary.
      "MOP_CLAUDE_BINARY"        => @stub_bin.join("claude").to_s,
      # Short timeouts keep the readiness-wait tests fast without bleeding
      # default values into the rest of the supervisor's RPC behaviour.
      "MOP_CLAUDE_READY_TIMEOUT" => "2",
      "MOP_CLAUDE_READY_POLL"    => "0.05",
      "MOP_CLAUDE_READY_GRACE"   => "0.05"
    }
    @pid = Process.spawn(env, Rails.root.join("bin/agents_supervisor").to_s, out: File::NULL, err: File::NULL)

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + BOOT_WAIT
    until @socket.exist? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.05
    end
    skip "supervisor failed to boot within #{BOOT_WAIT}s" unless @socket.exist?

    # Track ids so teardown can kill any stray tmux sessions even if the test
    # bailed before its own close_worker.
    @spawned_assignment_ids = []
  end

  teardown do
    @spawned_assignment_ids&.each do |id|
      system("tmux -L #{@tmux_socket} kill-session -t mop-swarm-#{id} 2>/dev/null")
    end
    # Drop the per-test tmux server outright — cheaper than tracking sessions
    # and guarantees no zombie sessions outlive the test.
    system("tmux -L #{@tmux_socket} kill-server 2>/dev/null") if @tmux_socket
    Process.kill("TERM", @pid) rescue nil
    Process.wait(@pid) rescue nil
    FileUtils.rm_f(@socket)
    FileUtils.rm_rf(@mop_home)
    FileUtils.rm_rf(@stub_bin)
  end

  test "swarm.spawn_worker creates a mop-swarm-<id> tmux session and returns fifo" do
    id = unique_assignment_id
    response = rpc(method: "swarm.spawn_worker",
                   params: { assignment_id: id, profile_slug: "test",
                             cwd: @mop_home.to_s, cols: 100, rows: 30 },
                   timeout: 5)
    result = response.dig("result")
    assert_equal "mop-swarm-#{id}", result["tmux_session_name"]
    assert File.exist?(result["fifo"]), "expected FIFO to exist at #{result['fifo']}"

    close = rpc(method: "swarm.close_worker", params: { assignment_id: id }, timeout: 5)
    assert close.dig("result", "ok"), "close_worker should report ok=true"
  end

  test "swarm.close_worker is idempotent" do
    id = unique_assignment_id
    rpc(method: "swarm.spawn_worker",
        params: { assignment_id: id, profile_slug: "test", cwd: @mop_home.to_s, cols: 80, rows: 24 },
        timeout: 5)

    first  = rpc(method: "swarm.close_worker", params: { assignment_id: id }, timeout: 5)
    second = rpc(method: "swarm.close_worker", params: { assignment_id: id }, timeout: 5)
    assert first.dig("result", "ok")
    assert second.dig("result", "ok"), "second close should still report ok (idempotent), got #{second.inspect}"
  end

  # Under parallel-test load, the host tmux server can shut down (or its
  # socket can vanish) between two close calls because some *other* test
  # finished cleanup at the same time. tmux then emits "no current target"
  # or "error connecting to .../<socket> (No such file or directory)" —
  # both outside the close handler's earlier idiom list. Reproduce the
  # scenario deterministically by killing this test's own tmux server
  # between calls. Killing the host's default server here would tear down
  # every parallel worker's swarm/terminal sessions, so the supervisor
  # runs against a per-test socket (MOP_TMUX_SOCKET) and we kill that one.
  test "swarm.close_worker tolerates tmux server vanishing between calls" do
    id = unique_assignment_id
    rpc(method: "swarm.spawn_worker",
        params: { assignment_id: id, profile_slug: "test", cwd: @mop_home.to_s, cols: 80, rows: 24 },
        timeout: 5)

    system("tmux -L #{@tmux_socket} kill-server 2>/dev/null")
    # Also remove the socket file — under heavy parallel load this gets
    # cleaned up before the next close call lands. Without rm-ing it here
    # the test only hits the "no server running" idiom (which the old code
    # happened to match) and misses "error connecting to .../<socket>".
    Dir["/tmp/tmux-*/#{@tmux_socket}", "/private/tmp/tmux-*/#{@tmux_socket}"].each { |p| File.unlink(p) rescue nil }

    response = rpc(method: "swarm.close_worker", params: { assignment_id: id }, timeout: 5)
    assert response.dig("result", "ok"), "close_worker should be idempotent when the tmux server has vanished, got #{response.inspect}"
  end

  test "swarm.send_keys delivers input to the worker session" do
    id = unique_assignment_id
    rpc(method: "swarm.spawn_worker",
        params: { assignment_id: id, profile_slug: "test", cwd: @mop_home.to_s, cols: 80, rows: 24 },
        timeout: 5)

    response = rpc(method: "swarm.send_keys",
                   params: { assignment_id: id, data: "echo from-swarm\n" },
                   timeout: 5)
    assert response.dig("result", "ok"), "send_keys should report ok=true, got #{response.inspect}"

    rpc(method: "swarm.close_worker", params: { assignment_id: id }, timeout: 5)
  end

  test "swarm.ensure_pipe re-attaches pipe-pane after the forwarder dies" do
    id = unique_assignment_id
    rpc(method: "swarm.spawn_worker",
        params: { assignment_id: id, profile_slug: "test", cwd: @mop_home.to_s, cols: 80, rows: 24 },
        timeout: 5)

    # Force the forwarder down: `pipe-pane` with no command toggles it off,
    # mirroring what happens when the Rails-side FIFO reader closes and the
    # upstream `cat` exits on SIGPIPE.
    system("tmux -L #{@tmux_socket} pipe-pane -t mop-swarm-#{id} 2>/dev/null")
    before = `tmux -L #{@tmux_socket} display-message -p -t mop-swarm-#{id} '\#{pane_pipe}'`.strip
    assert_equal "0", before, "precondition: pipe-pane is off after manual toggle"

    response = rpc(method: "swarm.ensure_pipe", params: { assignment_id: id }, timeout: 5)
    assert response.dig("result", "ok"), "ensure_pipe should report ok=true, got #{response.inspect}"

    after = `tmux -L #{@tmux_socket} display-message -p -t mop-swarm-#{id} '\#{pane_pipe}'`.strip
    assert_equal "1", after, "ensure_pipe must re-attach the forwarder so pane_pipe goes back to 1"

    rpc(method: "swarm.close_worker", params: { assignment_id: id }, timeout: 5)
  end

  test "spawn_worker with provider=claude-cli waits for the readiness banner before returning" do
    write_claude_stub("#!/bin/sh\nprintf 'Claude Code v0.0-test\\n'\nexec sleep 60\n")
    id = unique_assignment_id

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    response = rpc(method: "swarm.spawn_worker",
                   params: { assignment_id: id, profile_slug: "test",
                             cwd: @mop_home.to_s, cols: 80, rows: 24,
                             provider: "claude-cli", model: "sonnet" },
                   timeout: 10)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert response.dig("result", "tmux_session_name"), "spawn_worker should have returned ok, got #{response.inspect}"
    # Banner-print + 50ms grace dominates; ensure we actually waited for it
    # (i.e. the call didn't return before the stub printed "Claude Code v").
    assert elapsed >= 0.05, "spawn_worker returned too quickly (#{elapsed}s) — readiness wait likely skipped"
    assert elapsed < 5, "spawn_worker took #{elapsed}s — banner detection took longer than expected"

    rpc(method: "swarm.close_worker", params: { assignment_id: id }, timeout: 5)
  end

  test "spawn_worker with provider=claude-cli reports error and cleans up when the banner never appears" do
    write_claude_stub("#!/bin/sh\nexec sleep 60\n")
    id = unique_assignment_id

    response = rpc(method: "swarm.spawn_worker",
                   params: { assignment_id: id, profile_slug: "test",
                             cwd: @mop_home.to_s, cols: 80, rows: 24,
                             provider: "claude-cli", model: "sonnet" },
                   timeout: 10)
    refute_nil response["error"], "spawn_worker should have returned an error, got #{response.inspect}"

    # The half-spawned tmux session and FIFO must be cleaned up — leaving
    # them behind would jam re-dispatch (new-session would fail on the
    # duplicate name) and leak a writer-blocked `cat` per failed attempt.
    has_session = system("tmux -L #{@tmux_socket} has-session -t mop-swarm-#{id} 2>/dev/null")
    refute has_session, "tmux session mop-swarm-#{id} should have been killed after readiness timeout"
    refute File.exist?(Rails.root.join("tmp/sockets/swarm-#{id}.fifo")),
      "FIFO for failed assignment should have been removed"
  end

  test "swarm.capture returns pane scrollback for an active worker session" do
    id = unique_assignment_id
    rpc(method: "swarm.spawn_worker",
        params: { assignment_id: id, profile_slug: "test", cwd: @mop_home.to_s, cols: 80, rows: 24 },
        timeout: 5)

    rpc(method: "swarm.send_keys",
        params: { assignment_id: id, data: "echo recovered-pane-content\n" },
        timeout: 5)
    # Let the shell render the echo before capturing.
    sleep 0.3

    response = rpc(method: "swarm.capture",
                   params: { assignment_id: id, lines: 200 },
                   timeout: 5)
    text = response.dig("result", "text")
    refute_nil text, "capture should return a text field, got #{response.inspect}"
    assert_includes text, "recovered-pane-content",
                    "captured pane should contain the previously-sent input echo"

    rpc(method: "swarm.close_worker", params: { assignment_id: id }, timeout: 5)
  end

  test "swarm.ensure_pipe reports session missing instead of raising when the worker is gone" do
    id = unique_assignment_id
    # Never spawned — the tmux session for this id does not exist.
    response = rpc(method: "swarm.ensure_pipe", params: { assignment_id: id }, timeout: 5)
    refute_nil response["result"], "ensure_pipe must not raise — got #{response.inspect}"
    assert_equal false,             response.dig("result", "ok")
    assert_equal "session missing", response.dig("result", "reason")
  end

  # SECURITY: ShellBridge#run must spawn the child with an allowlisted env and
  # unsetenv_others: true so server secrets (API keys, DB URLs, MOP_* incl.
  # MOP_SUPERVISOR_SOCKET) never reach the command. The supervisor's process
  # env carries the planted canaries from setup; the child must not see them.
  test "shell.run spawns the child with an allowlisted env that withholds secrets" do
    # `env` with no args prints the full child environment. Absolute path so it
    # resolves even though the test only relies on PATH for the lookup.
    response = rpc(method: "shell.run",
                   params: { command: "/usr/bin/env", cwd: @mop_home.to_s, timeout: 5 },
                   timeout: 10)
    result = response["result"]
    refute_nil result, "shell.run should return a result, got #{response.inspect}"

    stdout = result["stdout"].to_s
    assert_equal 0, result["exit_code"], "env should exit cleanly; stderr=#{result['stderr'].inspect}"

    %w[ANTHROPIC_API_KEY DATABASE_URL AWS_SECRET_ACCESS_KEY MOP_SUPERVISOR_SOCKET MOP_HOME].each do |secret|
      refute_includes stdout, secret,
        "child env must not contain #{secret} — leak via #{response.inspect}"
    end
    # The allowlist still forwards PATH so the command could be found at all.
    assert_includes stdout, "PATH=", "PATH must survive the allowlist so commands resolve"
  end

  test "shell.run reaches the command via PATH despite unsetenv_others" do
    response = rpc(method: "shell.run",
                   params: { command: "echo allowlist-ok", cwd: @mop_home.to_s, timeout: 5 },
                   timeout: 10)
    assert_equal "allowlist-ok\n", response.dig("result", "stdout"),
      "a bare command must still resolve via the forwarded PATH, got #{response.inspect}"
  end

  private
    def unique_assignment_id
      id = "#{Process.pid}#{rand(10_000)}".to_i
      @spawned_assignment_ids << id
      id
    end

    def write_claude_stub(script)
      path = @stub_bin.join("claude")
      File.write(path, script)
      File.chmod(0o755, path)
    end

    def rpc(method:, params: {}, id: 1, timeout: 2)
      socket = UNIXSocket.open(@socket.to_s)
      socket.write({ jsonrpc: "2.0", id: id, method: method, params: params }.to_json + "\n")
      line = read_line(socket, timeout: timeout)
      JSON.parse(line) if line
    ensure
      socket&.close rescue nil
    end

    def read_line(socket, timeout:)
      Timeout.timeout(timeout) { socket.gets }
    rescue Timeout::Error
      nil
    end
end
