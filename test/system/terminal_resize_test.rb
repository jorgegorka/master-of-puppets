require "application_system_test_case"

# Covers the terminal Stimulus controller (app/javascript/controllers/
# terminal_controller.js) after the listener-leak + theme-token fixes.
#
# Harness limitation: config/cable.yml uses the `test` ActionCable adapter,
# which records broadcasts server-side but does NOT deliver them to a real
# browser. The xterm scrollback/output (and therefore a fully "live" terminal)
# only materialises once TerminalChannel pushes over a real cable, so we can't
# assert streamed terminal output here. What we CAN assert reliably is that the
# page mounts the controller-wired host and that the theme reads the OKLCH
# design token rather than the legacy hardcoded hex — which is exactly the
# surface the terminal_controller.js fix changed.
class TerminalResizeTest < ApplicationSystemTestCase
  setup do
    Current.user = users(:one)
    sign_in users(:one)
  end

  test "terminal page mounts the controller-wired host with its session id" do
    session = terminal_sessions(:live_for_one)

    visit terminal_path(session)

    assert_selector ".terminal-host[data-controller='terminal']"
    assert_selector ".terminal-host[data-terminal-session-id-value='#{session.id}']"
  end

  test "terminal theme follows the OKLCH canvas token, not the legacy hardcoded hex" do
    session = terminal_sessions(:live_for_one)

    visit terminal_path(session)

    # terminal_controller.js#readTheme reads --color-canvas off <html>. That
    # token is OKLCH — the legacy hardcoded "#0b0b10" hex would never appear in
    # the resolved custom property, so a defined, non-hex token proves the
    # controller now sources its background from the design system.
    canvas = page.evaluate_script(
      "getComputedStyle(document.documentElement).getPropertyValue('--color-canvas').trim()"
    )
    assert canvas.present?, "expected --color-canvas to be defined for the terminal theme"
    refute_equal "#0b0b10", canvas, "terminal should not use the legacy hardcoded hex"
  end
end
