#!/usr/bin/env bash
# The untrusted half of the fixer: runs everything that executes the repo's
# (freshly updated) dependencies, and holds no write credential. It writes its
# result to OUT for publish.sh, which runs in a separate job.
#
# 1. Scripted fixes (free): a stale rbs collection lockfile.
# 2. Otherwise, regenerate the repo's generated files (bin/generate), then
#    riffer-rig headless, up to MAX_ATTEMPTS fixer commits per branch.
#
# OUT gets `meta.json` ({kind, agent_exit, usage, reason}),
# `patch.diff` (the files changed since the post-setup baseline, diffed against
# the branch) and `reply.md`.
#
# Env: OUT, ACTIONS_TOKEN (read-only GITHUB_TOKEN, for logs), REPO, BRANCH,
# BASE, RUN_ID, MODEL, REASONING, MAX_STEPS, MAX_ATTEMPTS, TOOLING (this repo's
# files), and either the ANTHROPIC_* federation variables (organization, rule
# and service account IDs, optional workspace) or ANTHROPIC_API_KEY.
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

work=$(mktemp -d)
agent_env=(env -u ACTIONS_TOKEN -u ACTIONS_ID_TOKEN_REQUEST_TOKEN -u ACTIONS_ID_TOKEN_REQUEST_URL)

github_identity_token() {
  curl -fsS -H "Authorization: Bearer ${ACTIONS_ID_TOKEN_REQUEST_TOKEN}" \
    "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=https://api.anthropic.com" | jq -r '.value // empty'
}

# The claims the federation rule matches on, for comparing against it when an
# exchange is refused. Reads the identity token on stdin and prints only the
# decoded payload: the token itself is a credential.
summarize_identity_claims() {
  local claims
  claims=$(jq -rR 'split(".")[1] | gsub("-"; "+") | gsub("_"; "/") | @base64d | fromjson
    | {sub, aud, repository_owner, ref, event_name, job_workflow_ref}') || return 0
  summary "Identity token claims:"$'\n\n```json\n'"${claims}"$'\n```'
  printf 'Identity token claims: %s\n' "$(jq -c . <<<"$claims")"
}

# Reads the identity token on stdin and prints the RFC 7523 exchange request.
# Unset IDs are left out: the workspace is needed only when the rule covers
# more than one, and the service account only has to match the rule's.
token_request() {
  jq -Rc '{
    grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
    assertion: .,
    federation_rule_id: env.ANTHROPIC_FEDERATION_RULE_ID,
    organization_id: env.ANTHROPIC_ORGANIZATION_ID,
    service_account_id: env.ANTHROPIC_SERVICE_ACCOUNT_ID,
    workspace_id: env.ANTHROPIC_WORKSPACE_ID
  } | with_entries(select(.value != null and .value != ""))'
}

# Exchanges a fresh GitHub identity token for an Anthropic access token,
# writes it to ANTHROPIC_TOKEN_FILE, and prints its lifetime in seconds.
# Each identity token can be exchanged only once, so every exchange mints one.
# With --summarize, the identity token's claims go in the step summary first.
exchange_anthropic_token() {
  local identity response
  identity=$(github_identity_token) && [[ -n $identity ]] || return 1
  if [[ ${1:-} == --summarize ]]; then
    summarize_identity_claims <<<"$identity"
  fi
  response=$(token_request <<<"$identity" |
    curl -fsS https://api.anthropic.com/v1/oauth/token -H 'content-type: application/json' --data-binary @-) || return 1
  jq -j '.access_token // empty' <<<"$response" >"${ANTHROPIC_TOKEN_FILE}.next"
  [[ -s ${ANTHROPIC_TOKEN_FILE}.next ]] || return 1
  mv "${ANTHROPIC_TOKEN_FILE}.next" "$ANTHROPIC_TOKEN_FILE"
  jq -r '.expires_in | numbers | floor' <<<"$response" | grep -E '^[0-9]+$' || echo 60
}

# Re-exchanges when half the current token's life has gone, or after 30
# seconds when an exchange fails, leaving the previous token in place.
refresh_anthropic_token() {
  local lifetime=$1
  while sleep $((lifetime / 2 > 30 ? lifetime / 2 : 30)); do
    lifetime=$(exchange_anthropic_token) || lifetime=60
  done
}

# riffer sends only a static key, and the access token lasts at most twice
# the identity token's remaining life (about 10 minutes), less than a run can
# take. So the exchange happens here and is repeated for as long as the agent
# runs; riffer/rig.rb sends each request with the token in the file at the
# time.
anthropic_credentials() {
  local name lifetime
  for name in ANTHROPIC_ORGANIZATION_ID ANTHROPIC_FEDERATION_RULE_ID ANTHROPIC_SERVICE_ACCOUNT_ID ANTHROPIC_WORKSPACE_ID ANTHROPIC_API_KEY; do
    [[ -n ${!name:-} ]] || unset "$name"
  done

  if [[ -n ${ANTHROPIC_FEDERATION_RULE_ID:-} ]]; then
    [[ -n ${ACTIONS_ID_TOKEN_REQUEST_URL:-} ]] || {
      credentials_problem="Federation is configured, but the calling workflow doesn't grant \`id-token: write\`."
      return 1
    }
    export ANTHROPIC_TOKEN_FILE=$work/anthropic-token
    lifetime=$(exchange_anthropic_token --summarize) || {
      credentials_problem="Couldn't exchange a GitHub identity token for an Anthropic token; the Console's authentication history for the federation rule says why."
      return 1
    }
    refresh_anthropic_token "$lifetime" >/dev/null 2>&1 &
    trap "kill $! 2>/dev/null || true" EXIT
    # riffer-rig won't start without an Anthropic key, but rig.rb's client
    # replaces the one riffer would build from it, so this is never sent.
    agent_env+=(ANTHROPIC_API_KEY=unused-see-ANTHROPIC_TOKEN_FILE)
    return 0
  fi

  [[ -n ${ANTHROPIC_API_KEY:-} ]] || {
    credentials_problem="No Anthropic credentials are configured (federation inputs or an ANTHROPIC_API_KEY secret)."
    return 1
  }
}

# Setup's installs never belong in a patch. They go in the checkout's own
# exclude file rather than as `git add` pathspecs, because naming a path the
# repo already gitignores (node_modules) makes `git add` fail.
exclude_installs() {
  printf '%s\n' /vendor/ /node_modules/ /.riffer/ /tmp/ >>"$(git rev-parse --git-path info/exclude)"
}

# Setup rewrites tracked files (setup-ruby changes a committed .bundle/config;
# bin/setup's `rbs collection install` can re-resolve rbs_collection.lock.yaml),
# so a local commit of the post-setup tree marks which files the fix changed.
# publish.sh applies the patch to the branch as pushed, though, so those files
# are diffed against the branch's commit: diffed against the baseline, a file
# setup had already rewritten wouldn't apply.
commit_baseline() {
  branch_commit=$(git rev-parse HEAD)
  git add --all
  git -c user.name=baseline -c user.email=baseline@invalid commit --quiet --allow-empty --no-verify --message baseline
}

write_patch() {
  local files
  git add --all
  mapfile -d '' -t files < <(git diff --cached --name-only --no-renames -z HEAD)
  if ((${#files[@]} == 0)); then
    : >"$OUT/patch.diff"
    return 0
  fi
  git --literal-pathspecs diff --cached --binary "$branch_commit" -- "${files[@]}" >"$OUT/patch.diff"
}

write_context() {
  {
    printf '## Failed CI log\n\n```\n'
    GH_TOKEN=$ACTIONS_TOKEN gh run view "$RUN_ID" --repo "$REPO" --log-failed | tail -c 60000
    printf '\n```\n\n## Dependency changes\n\n```\n'
    git diff --stat "origin/${BASE}...origin/${BRANCH}"
    git diff "origin/${BASE}...origin/${BRANCH}" -- Gemfile Gemfile.lock '*.gemspec' package.json | head -c 40000
    printf '\n```\n'
  } >"$work/context.md"
}

# riffer talks to Anthropic without an SDK gem. Any ~/.riffer/rig.rb already
# there (setup ran the repo's code) is replaced.
install_riffer() {
  gem install riffer-rig --no-document --silent
  mkdir -p ~/.riffer
  jq -n --arg catalog "$TOOLING/riffer/models.json" '{catalog_files: [$catalog]}' >~/.riffer/settings.json
  cp "$TOOLING/riffer/rig.rb" ~/.riffer/rig.rb
}

run_agent() {
  set +e
  "${agent_env[@]}" \
    riffer -p --no-save --json \
      --model "anthropic/${MODEL}" --reasoning "$REASONING" --max-steps "$MAX_STEPS" \
      "$(cat "$TOOLING/prompts/fix.md")" <"$work/context.md" >"$work/riffer.ndjson" 2>"$work/riffer.stderr"
  agent_exit=$?
  set -e

  jq -rs '
    ([.[] | select(.type == "text_done")] | last | .content)
    // ([.[] | select(.type == "error")] | last | select(.) | "riffer failed: \(.message)")
    // "(no reply)"' "$work/riffer.ndjson" >"$OUT/reply.md"
  agent_usage=$(jq -cs '[.[] | select(.type == "turn_end")] | last | .usage // {}' "$work/riffer.ndjson")
}

finish() {
  local kind=$1 reason=${2:-}
  jq -n --arg kind "$kind" --arg reason "$reason" \
    --argjson agent_exit "${agent_exit:-null}" --argjson usage "${agent_usage:-null}" \
    '{kind: $kind, reason: $reason, agent_exit: $agent_exit, usage: $usage}' >"$OUT/meta.json"
  summary "Attempt result: ${kind}${reason:+ (${reason})}"
}

main() {
  mkdir -p "$OUT"
  : >"$OUT/patch.diff"
  : >"$OUT/reply.md"

  [[ -x bin/setup ]] && bin/setup
  exclude_installs
  commit_baseline

  if [[ -f rbs_collection.yaml ]] && bundle exec rbs collection update && ! git diff --quiet "$branch_commit" -- rbs_collection.lock.yaml; then
    write_patch
    finish mechanical
    return 0
  fi
  git checkout --quiet -- .

  attempts=$(fixer_attempts)
  if ((attempts >= MAX_ATTEMPTS)); then
    finish gave-up
    return 0
  fi

  if ! anthropic_credentials; then
    finish no-credentials "$credentials_problem"
    return 0
  fi

  [[ -x bin/generate ]] && bin/generate
  write_context
  install_riffer
  run_agent
  write_patch
  finish agent
}

# Sourcing (for tests) defines the functions without running.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
