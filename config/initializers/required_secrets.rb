# Fail-fast on boot in production when secrets the app cannot function without
# are missing, so a misconfigured deploy crashes loudly at startup instead of
# 500ing on the first request (or, worse, silently running with a generated
# throwaway secret_key_base that invalidates every signed cookie on restart).
#
# Scope: only ENV/credentials-backed secrets that are required at boot.
# Per-provider LLM API keys live in the `provider_configs` DB table
# (ProviderConfig#encrypts :api_key) and are therefore configured at runtime,
# not at boot — a missing provider row is a normal "not set up yet" state and is
# intentionally NOT checked here.
#
# Active Record encryption keys are included because ProviderConfig encrypts its
# api_key column; without them the app boots but blows up the moment a provider
# key is read or written. They derive from encrypted credentials (which require
# RAILS_MASTER_KEY / config/master.key) or from the matching ENV overrides.
#
# Runs in production only. Development and test deliberately skip this so the
# local app and the test suite keep booting without a full secret set.
if Rails.env.production?
  Rails.application.config.after_initialize do
    missing = []

    missing << "secret_key_base" if Rails.application.secret_key_base.blank?

    encryption = Rails.application.config.active_record.encryption
    if encryption.primary_key.blank?
      missing << "active_record.encryption.primary_key"
    end
    if encryption.deterministic_key.blank?
      missing << "active_record.encryption.deterministic_key"
    end
    if encryption.key_derivation_salt.blank?
      missing << "active_record.encryption.key_derivation_salt"
    end

    if missing.any?
      raise "Missing required production secret(s): #{missing.join(", ")}. " \
        "Provide them via encrypted credentials (RAILS_MASTER_KEY) or the " \
        "corresponding ENV overrides before booting in production."
    end
  end
end
