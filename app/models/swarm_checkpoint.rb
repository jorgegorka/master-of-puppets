class SwarmCheckpoint < ApplicationRecord
  belongs_to :swarm_assignment

  # Captures the leading whitespace on the opening marker (\1) and requires
  # the closing marker to be at the same indent. Claude Code's Ink TUI prints
  # assistant output with a 2-space left margin, so every line of a worker-
  # emitted stanza is indented; without this, the parser silently dropped
  # every real worker checkpoint and only matched bare echoes of the kickoff
  # template that surfaced unindented in the input editor.
  MARKER_RE = /^([ \t]*)===HERMES CHECKPOINT===\n(.*?)\n\1===END CHECKPOINT===/m

  # Returns Array<Hash> with symbolised top-level keys. Malformed YAML stanzas
  # are skipped (logged at Rails.logger.warn) — never raise into the
  # orchestrator loop, which would halt the mission.
  def self.parse(raw)
    raw.to_s.scan(MARKER_RE).filter_map do |(indent, body)|
      stripped = indent.empty? ? body : body.gsub(/^#{Regexp.escape(indent)}/, "")
      begin
        yaml = YAML.safe_load(stripped, permitted_classes: [], aliases: false)
        next unless yaml.is_a?(Hash) && yaml["state_label"].is_a?(String)

        {
          state_label:   yaml["state_label"],
          runtime_state: yaml["runtime_state"] || {},
          files_changed: Array(yaml["files_changed"]),
          commands_run:  Array(yaml["commands_run"]),
          result:        yaml["result"],
          blocker:       yaml["blocker"],
          next_action:   yaml["next_action"],
          raw:           "===HERMES CHECKPOINT===\n#{stripped}\n===END CHECKPOINT==="
        }
      rescue Psych::Exception => e
        Rails.logger.warn("[SwarmCheckpoint] skipped malformed stanza: #{e.message}")
        nil
      end
    end
  end
end
