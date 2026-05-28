import { Controller } from "@hotwired/stimulus"
import { Terminal } from "xterm"
import { FitAddon } from "@xterm/addon-fit"
import consumer from "channels/consumer"

export default class extends Controller {
  static values = { sessionId: Number }

  // Bind the listeners ONCE here so add/removeEventListener target the same
  // reference across Turbo connect/disconnect cycles. Re-binding in connect()
  // would leak a listener (holding the xterm instance) per navigation.
  initialize() {
    this.onResize = this.onResize.bind(this)
    this.onThemeChange = this.onThemeChange.bind(this)
  }

  connect() {
    this.term = new Terminal({
      convertEol: true,
      fontFamily: "ui-monospace, SFMono-Regular, Menlo, monospace",
      fontSize: 13,
      cursorBlink: true,
      theme: this.readTheme()
    })
    this.fit = new FitAddon()
    this.term.loadAddon(this.fit)
    this.term.open(this.element)
    this.fit.fit()

    this.subscription = consumer.subscriptions.create(
      { channel: "TerminalChannel", terminal_session_id: this.sessionIdValue },
      {
        connected: () => this.onResize(),
        received: (event) => this.onEvent(event)
      }
    )

    this.term.onData((data) => this.subscription?.perform("receive", { type: "input", data }))
    window.addEventListener("resize", this.onResize)
    // Re-read the OKLCH tokens when the user flips theme/accent. The theme
    // controller mutates data-theme / data-accent on <html>.
    this.themeObserver = new MutationObserver(this.onThemeChange)
    this.themeObserver.observe(document.documentElement, {
      attributes: true,
      attributeFilter: [ "data-theme", "data-accent" ]
    })
  }

  disconnect() {
    window.removeEventListener("resize", this.onResize)
    this.themeObserver?.disconnect()
    this.subscription?.unsubscribe()
    this.term?.dispose()
  }

  onEvent(event) {
    switch (event.type) {
      case "scrollback":
        this.term.clear()
        this.term.write(event.data)
        break
      case "chunk":
        this.term.write(event.data)
        break
    }
  }

  onResize() {
    this.fit?.fit()
    if (this.subscription && this.term) {
      this.subscription.perform("receive", {
        type: "resize",
        cols: this.term.cols,
        rows: this.term.rows
      })
    }
  }

  onThemeChange() {
    if (this.term) this.term.options.theme = this.readTheme()
  }

  // Read the canvas / ink tokens off <html> so the terminal follows the
  // OKLCH theme system instead of hardcoded hex. xterm needs concrete color
  // strings; OKLCH values resolve fine here.
  readTheme() {
    const styles = getComputedStyle(document.documentElement)
    const background = styles.getPropertyValue("--color-canvas").trim()
    const foreground = styles.getPropertyValue("--color-ink").trim()
    const theme = {}
    if (background) theme.background = background
    if (foreground) theme.foreground = foreground
    return theme
  }
}
