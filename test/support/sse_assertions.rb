# Test helpers for asserting against `text/event-stream` response bodies.
# /v1/responses (and friends) flush SSE frames as the stream runs; the
# integration-test response.body holds the whole sequence, which we parse
# into an Array of `{ event:, data: }` hashes for inspection.
module SseAssertions
  # Split a text/event-stream body into frame hashes. Each "frame" is a block
  # of lines separated from the next by a blank line. We pull the `event:`
  # field and parse the `data:` field as JSON (multi-line `data:` blocks fold
  # in via the `m` flag).
  def parse_sse(body)
    body.to_s.split("\n\n").reject(&:empty?).map do |frame|
      event = frame[/^event:\s*(\S+)/, 1]
      data  = frame[/^data:\s*(.+)$/m, 1]
      { event: event, data: data && JSON.parse(data) }
    end
  end

  # Variant for endpoints that emit chat-completions-style SSE: `data: <json>`
  # only, no `event:` lines. The literal `data: [DONE]` sentinel is returned
  # as `{ data: "[DONE]" }` so test code can assert on it.
  def parse_sse_data_only(body)
    body.to_s.split("\n\n").reject(&:empty?).filter_map do |frame|
      data = frame[/^data:\s*(.+)$/m, 1]
      next nil if data.nil?
      stripped = data.strip
      next { data: "[DONE]" } if stripped == "[DONE]"

      { data: JSON.parse(stripped) }
    end
  end

  # Assert that the body contains at least one SSE frame with the named
  # event type. `contains:` (optional) further requires the frame's JSON
  # serialization to include the given substring — handy for asserting that
  # a specific delta carried specific text.
  def assert_sse_event(body, type:, contains: nil)
    frames  = parse_sse(body)
    matches = frames.select { |f| f[:event] == type }
    refute_empty matches,
      "Expected SSE frame with event=#{type} in body; saw #{frames.map { |f| f[:event] }.uniq.inspect}"
    return if contains.nil?

    assert(
      matches.any? { |f| JSON.generate(f[:data]).include?(contains.to_s) },
      "Expected event=#{type} frame containing #{contains.inspect}; bodies were #{matches.map { |f| f[:data] }.inspect}"
    )
  end
end

class ActionDispatch::IntegrationTest
  include SseAssertions
end
