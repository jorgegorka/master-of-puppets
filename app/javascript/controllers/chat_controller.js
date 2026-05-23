import { Controller } from "@hotwired/stimulus"
import consumer from "channels/consumer"

export default class extends Controller {
  static values = { chatSessionId: Number }

  connect() {
    this.subscription = consumer.subscriptions.create(
      { channel: "ChatChannel", chat_session_id: this.chatSessionIdValue },
      { received: (event) => this.dispatchEvent(event) }
    )
  }

  disconnect() {
    this.subscription?.unsubscribe()
  }

  dispatchEvent(event) {
    switch (event.type) {
      case "content_block_start": return this.beginBlock(event)
      case "text_delta":          return this.appendText(event)
      case "thinking_delta":      return this.appendThinking(event)
      case "tool_use_input_delta":return this.appendToolInput(event)
      case "content_block_stop":  return this.endBlock(event)
      case "message_stop":        return this.finalize(event)
      case "error":               return this.showError(event)
    }
  }

  get streamingMessage() {
    return this.element.querySelector(".message--streaming, .message--pending")
  }

  beginBlock({ index, block }) {
    const target = this.streamingMessage
    if (!target) return
    const blockClass = block.type === "tool_use" ? "tool-use" : block.type
    const rootTag = block.type === "thinking" ? "details" : "div"
    // Tool_use bodies render JSON, so the body element must be <pre> for the
    // CSS rules (.block--tool-use pre { mono font, padding, overflow }) to apply.
    const bodyTag = block.type === "tool_use" ? "pre" : "span"
    const el = document.createElement(rootTag)
    el.dataset.blockIndex = index
    el.dataset.blockType = block.type
    el.className = `block block--${blockClass}`
    if (block.type === "thinking") {
      const summary = document.createElement("summary")
      summary.textContent = "Thinking"
      el.appendChild(summary)
    }
    if (block.type === "tool_use") el.dataset.toolName = block.name
    // Every block has a dedicated body node mutated as deltas arrive, so
    // streaming text never clobbers sibling chrome (e.g. the <summary>) by
    // going through textContent on the block root.
    const body = document.createElement(bodyTag)
    body.className = "block__body"
    // Claude CLI delivers tool_use blocks fully assembled (input populated up
    // front), so render the JSON now instead of waiting for input deltas that
    // never arrive — otherwise the panel stays empty until page reload.
    if (block.type === "tool_use" && block.input && Object.keys(block.input).length > 0) {
      body.textContent = JSON.stringify(block.input, null, 2)
    }
    el.appendChild(body)
    target.appendChild(el)
  }

  // Scope block lookups to the streaming turn — earlier completed turns
  // re-use the same block indices (every message's first block is index 0),
  // so an unscoped querySelector would write deltas into the oldest message.
  findBlockBody(index, type) {
    return this.streamingMessage?.querySelector(`[data-block-index="${index}"][data-block-type="${type}"] > .block__body`)
  }

  appendText({ index, text }) {
    const target = this.findBlockBody(index, "text")
    if (target) target.append(text)
  }

  appendThinking({ index, thinking }) {
    const target = this.findBlockBody(index, "thinking")
    if (target) target.append(thinking)
  }

  appendToolInput({ index, partial_json }) {
    const target = this.findBlockBody(index, "tool_use")
    if (target) target.dataset.input = (target.dataset.input ?? "") + partial_json
  }

  endBlock({ index }) {
    // SDK adapters stream tool_use input piecewise as JSON fragments — finish
    // by parsing the accumulated buffer and pretty-printing it once, so the
    // panel reads identically to the server-rendered partial after reload.
    const body = this.streamingMessage?.querySelector(`[data-block-index="${index}"][data-block-type="tool_use"] > .block__body`)
    const partial = body?.dataset.input
    if (!body || !partial || body.textContent.length > 0) return
    try {
      body.textContent = JSON.stringify(JSON.parse(partial), null, 2)
    } catch (_) {
      body.textContent = partial
    }
  }

  finalize() {
    const target = this.streamingMessage
    if (!target) return
    target.classList.remove("message--streaming", "message--pending")
    target.classList.add("message--completed")
    target.querySelector(".message-status")?.remove()
  }

  showError({ message }) {
    const streaming = this.streamingMessage
    if (streaming) {
      streaming.classList.remove("message--streaming", "message--pending")
      streaming.classList.add("message--failed")
      streaming.querySelector(".message-status")?.remove()
    }
    const banner = document.createElement("p")
    banner.className = "chat-error txt-negative"
    banner.textContent = message
    this.element.appendChild(banner)
  }

  submitOnCmdEnter(event) {
    if (event.key !== "Enter" || !(event.metaKey || event.ctrlKey)) return
    event.preventDefault()
    event.currentTarget.form?.requestSubmit()
  }

  resetComposer(event) {
    if (event.detail?.success) event.target.reset()
  }
}
