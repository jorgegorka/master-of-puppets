# Phase 4 § 15.7: application-wide CSP. The directives are chosen to support
# xterm.js (inline styles), the (future) Monaco editor via esm.sh, and the
# Action Cable WebSocket. Each directive is scoped tightly — bumping it
# requires a comment line explaining what new surface needs it.

Rails.application.config.content_security_policy do |policy|
  policy.default_src :self
  # style-src: self + inline (xterm.js / monaco) + Google Fonts CSS endpoint
  # for the editorial-grotesque + mono pairing (Geist / Geist Mono). Can be
  # tightened to self-only once Geist is self-hosted under public/fonts.
  policy.style_src   :self, :unsafe_inline, "https://fonts.googleapis.com"
  policy.script_src  :self, "https://esm.sh", "https://ga.jspm.io" # Monaco + chart.js CDNs
  policy.worker_src  :self, :blob                           # Monaco workers
  policy.connect_src :self, "wss:", "ws:"                   # Action Cable
  policy.img_src     :self, :data, :blob
  policy.media_src   :self, :data
  # font-src: self + data: + gstatic for Geist woff2 delivery (paired with
  # the googleapis style-src entry above). Same self-hosting follow-up
  # applies — when fonts move to public/fonts, drop the gstatic entry.
  policy.font_src    :self, :data, "https://fonts.gstatic.com"
  policy.object_src  :none
  policy.base_uri    :self
  policy.frame_ancestors :none
end

Rails.application.config.content_security_policy_nonce_generator = ->(_request) { SecureRandom.base64(16) }
Rails.application.config.content_security_policy_nonce_directives = %w[script-src]
Rails.application.config.content_security_policy_report_only = false
