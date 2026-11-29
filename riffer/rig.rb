# frozen_string_literal: true

# Installed as ~/.riffer/rig.rb by scripts/attempt.sh, which riffer-rig loads
# (trusted) in every session, headless included.
#
# With workload identity federation, attempt.sh exchanges the job's GitHub
# identity token for an Anthropic access token itself and keeps the current
# one in ANTHROPIC_TOKEN_FILE, re-exchanging before it expires. riffer reads
# only a static key, but it resolves a Proc client on every request, so each
# request is sent with whatever token the file holds then.
token_file = ENV.fetch('ANTHROPIC_TOKEN_FILE', nil)

if token_file
  base_url = ENV.fetch('ANTHROPIC_BASE_URL', nil)

  Riffer.config.anthropic.client = lambda do
    token = File.read(token_file).strip
    raise "#{token_file} holds no Anthropic access token" if token.empty?

    options = { api_key: token, base_url: base_url }.compact
    Riffer::Providers::Anthropic::Client.new(**options)
  end
end
