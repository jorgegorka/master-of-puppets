import { Controller } from "@hotwired/stimulus"
import { Turbo } from "@hotwired/turbo-rails"

// ⌘K / Ctrl-K palette. Searches across chats, memory, skills, jobs, and
// missions via a JSON endpoint, then renders grouped results into the HUD.
//
// H8 hardening: results are rendered with document.createElement +
// textContent ONLY. NEVER use innerHTML — chat / memory titles come from
// user-controlled records and would XSS through the palette.
const KIND_LABELS = {
  chat:    "Chats",
  memory:  "Memory",
  skill:   "Skills",
  job:     "Jobs",
  mission: "Missions"
}

export default class extends Controller {
  static targets = ["root", "backdrop", "input", "results"]
  static values  = { searchUrl: String }

  initialize() {
    this.activeIndex = -1
    this.flatItems   = []
    this.fetchCtl    = null
    this.debounceId  = null
  }

  connect() {
    this._onGlobalKey = this.onGlobalKey.bind(this)
    this._onOpenEvent = () => (this.isOpen() ? this.close() : this.open())
    document.addEventListener("keydown", this._onGlobalKey)
    document.addEventListener("command-palette:open", this._onOpenEvent)
    this.backdropTarget.addEventListener("click", () => this.close())
  }

  disconnect() {
    document.removeEventListener("keydown", this._onGlobalKey)
    document.removeEventListener("command-palette:open", this._onOpenEvent)
    if (this.fetchCtl) this.fetchCtl.abort()
    clearTimeout(this.debounceId)
  }

  onGlobalKey(event) {
    const isMod = event.metaKey || event.ctrlKey
    if (isMod && event.key.toLowerCase() === "k") {
      event.preventDefault()
      if (this.isOpen()) {
        this.close()
      } else {
        this.open()
      }
    } else if (event.key === "Escape" && this.isOpen()) {
      event.preventDefault()
      this.close()
    }
  }

  open() {
    this.rootTarget.classList.remove("cmdk--hidden")
    this.rootTarget.setAttribute("aria-hidden", "false")
    this.inputTarget.value = ""
    this.inputTarget.focus()
    this.refresh("")
  }

  close() {
    this.rootTarget.classList.add("cmdk--hidden")
    this.rootTarget.setAttribute("aria-hidden", "true")
    this.activeIndex = -1
    this.flatItems   = []
  }

  isOpen() {
    return !this.rootTarget.classList.contains("cmdk--hidden")
  }

  onInput(event) {
    const q = event.target.value
    clearTimeout(this.debounceId)
    this.debounceId = setTimeout(() => this.refresh(q), 120)
  }

  onKey(event) {
    if (event.key === "ArrowDown") {
      event.preventDefault()
      this.move(1)
    } else if (event.key === "ArrowUp") {
      event.preventDefault()
      this.move(-1)
    } else if (event.key === "Enter") {
      event.preventDefault()
      this.activate()
    }
  }

  move(delta) {
    if (this.flatItems.length === 0) return
    this.activeIndex = (this.activeIndex + delta + this.flatItems.length) % this.flatItems.length
    this.updateActive()
  }

  updateActive() {
    const items = this.resultsTarget.querySelectorAll(".cmdk__item")
    items.forEach((el, i) => {
      el.classList.toggle("cmdk__item--active", i === this.activeIndex)
      if (i === this.activeIndex) {
        el.scrollIntoView({ block: "nearest" })
      }
    })
  }

  activate() {
    const item = this.flatItems[this.activeIndex]
    if (item) {
      this.close()
      Turbo.visit(item.url)
    }
  }

  async refresh(q) {
    if (this.fetchCtl) this.fetchCtl.abort()
    this.fetchCtl = new AbortController()
    try {
      const url = `${this.searchUrlValue}?q=${encodeURIComponent(q)}`
      const res = await fetch(url, {
        headers: { Accept: "application/json" },
        signal: this.fetchCtl.signal
      })
      if (!res.ok) return
      const data = await res.json()
      this.render(data)
    } catch (e) {
      if (e.name !== "AbortError") console.error(e)
    }
  }

  // H8: build the result DOM with createElement + textContent.
  // NEVER use innerHTML — titles come from user-controlled records.
  render(data) {
    const root = this.resultsTarget
    while (root.firstChild) root.removeChild(root.firstChild)
    this.flatItems = []

    for (const [kind, items] of Object.entries(data)) {
      if (!items || items.length === 0) continue

      const heading = document.createElement("li")
      heading.classList.add("cmdk__group")
      heading.textContent = KIND_LABELS[kind] || kind
      root.appendChild(heading)

      for (const item of items) {
        const li = document.createElement("li")
        li.classList.add("cmdk__item")
        li.dataset.url = item.url
        li.addEventListener("click", () => {
          this.close()
          Turbo.visit(item.url)
        })

        const kindBadge = document.createElement("span")
        kindBadge.classList.add("cmdk__item-kind")
        kindBadge.textContent = item.kind
        li.appendChild(kindBadge)

        const titleSpan = document.createElement("span")
        titleSpan.classList.add("cmdk__item-title")
        titleSpan.textContent = item.title
        li.appendChild(titleSpan)

        const action = document.createElement("span")
        action.classList.add("cmdk__item-action")
        const kbd = document.createElement("kbd")
        kbd.textContent = "↵"
        action.appendChild(kbd)
        const word = document.createElement("span")
        word.textContent = "open"
        action.appendChild(word)
        li.appendChild(action)

        root.appendChild(li)
        this.flatItems.push({ url: item.url, kind: item.kind })
      }
    }

    if (this.flatItems.length === 0) {
      const hasQuery = this.inputTarget.value.trim().length > 0
      const empty    = document.createElement("li")
      empty.classList.add("cmdk__empty")

      const title = document.createElement("span")
      title.classList.add("cmdk__empty-title")
      title.textContent = hasQuery ? "No matches" : "Search the whole workspace"
      empty.appendChild(title)

      const body = document.createElement("span")
      body.textContent = hasQuery
        ? "Try a different query, or check spelling."
        : "Chats, missions, scheduled jobs, memory notes, and installed skills."
      empty.appendChild(body)

      if (!hasQuery) {
        const hint = document.createElement("span")
        hint.classList.add("cmdk__empty-hint")
        hint.textContent = "Tip: prefix a query with a kind, e.g. \"mission auth\""
        empty.appendChild(hint)
      }

      root.appendChild(empty)
    }

    this.activeIndex = this.flatItems.length > 0 ? 0 : -1
    this.updateActive()
  }
}
