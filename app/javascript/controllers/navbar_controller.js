import { Controller } from "@hotwired/stimulus"

// Manages mobile navbar state. Desktop is pure CSS — this only kicks in
// below the 56rem breakpoint where the nav collapses behind a hamburger.
export default class extends Controller {
  connect() {
    this._onResize    = this.onResize.bind(this)
    this._onTurboLoad = () => this.close()
    window.addEventListener("resize", this._onResize)
    document.addEventListener("turbo:visit", this._onTurboLoad)
  }

  disconnect() {
    window.removeEventListener("resize", this._onResize)
    document.removeEventListener("turbo:visit", this._onTurboLoad)
  }

  toggleNav(event) {
    event.preventDefault()
    const open = this.element.classList.toggle("navbar--open")
    const btn = event.currentTarget
    if (btn) btn.setAttribute("aria-expanded", String(open))
  }

  close() {
    this.element.classList.remove("navbar--open")
    const btn = this.element.querySelector(".navbar__menu")
    if (btn) btn.setAttribute("aria-expanded", "false")
  }

  onResize() {
    if (window.innerWidth > 56 * 16) this.close()
  }
}
