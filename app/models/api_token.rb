class ApiToken < ApplicationRecord
  include Eventable

  belongs_to :user, default: -> { Current.user }

  has_secure_password :token, validations: false

  validates :name, presence: true
  validates :prefix, presence: true, uniqueness: true

  scope :recent, -> { order(created_at: :desc) }

  def self.create_with_secret!(user:, name:, scopes: [])
    raw_secret = SecureRandom.hex(16)
    prefix     = SecureRandom.alphanumeric(8).downcase
    record     = create!(user: user, name: name, scopes: scopes, prefix: prefix, token: raw_secret)
    [ record, "#{prefix}.#{raw_secret}" ]
  end

  def self.authenticate(presented)
    prefix, secret = presented.to_s.split(".", 2)
    return nil if prefix.blank? || secret.blank?
    record = find_by(prefix: prefix)
    record&.authenticate_token(secret) || nil
  end

  # True when this token is allowed to exercise `scope`. A token with no
  # declared scopes is unrestricted (legacy/full-access) — narrowing happens
  # only once a token opts into an explicit scope list. Comparison is on the
  # stringified scope name so callers can pass a symbol or string.
  def permits?(scope)
    return true if scopes.blank?

    scopes.map(&:to_s).include?(scope.to_s)
  end

  # How frequently authenticate_used! is allowed to write the last_used_at /
  # :used Event pair. A busy chat API would otherwise emit thousands of rows
  # per token per day; we coalesce within this window.
  USED_EVENT_THROTTLE = 5.minutes

  # Records a "used" event and bumps last_used_at without touching updated_at
  # or running validations/callbacks — called from Api::V1::BaseController on
  # successful bearer-token auth. Throttled so we only write once per
  # USED_EVENT_THROTTLE window (no-op when called more frequently).
  def authenticate_used!
    now      = Time.current
    was_used = last_used_at
    return if was_used && now - was_used < USED_EVENT_THROTTLE

    update_column(:last_used_at, now)
    track_event :used
  end
end
