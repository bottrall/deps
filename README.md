> [!IMPORTANT]
> deps has moved into [bottrall/workshop](https://github.com/bottrall/workshop): the Renovate preset is its `default.json`, and the fixer and runner live in its `upkeep/` folder and `.github/workflows/`. This repo is archived. Extend `github>bottrall/workshop` and call `bottrall/workshop/.github/workflows/fix.yml@main` instead.

# deps

Dependency updates for bottrall's repos that don't need looking after: self-hosted [Renovate](https://docs.renovatebot.com/) opens one grouped PR a week that merges itself when CI passes (plus one for lockfile maintenance, which also merges itself), and when CI is red a [riffer-rig](https://github.com/bottrall/riffer-rig) agent (Claude Haiku 5.5, `xhigh` reasoning) tries to fix it.

```text
Renovate (every 2h, new PRs Monday mornings, auto-merge on)
  └─ PR ── CI ──┬─ green ─────────────► merged: by GitHub where checks are required, otherwise by Renovate
                └─ red ── deps-fix ─┬─ rbs lockfile stale ──► scripted fix, CI reruns
                                    ├─ otherwise ──► bin/generate + riffer-rig fix, CI reruns
                                    │     ├─ green, safe files only ─► merged
                                    │     ├─ code changed ───────────► auto-merge off, labelled deps-review
                                    │     └─ still red after 2 tries ► auto-merge off, labelled needs-human
                                    └─ attempt crashed ──────────────► auto-merge off, labelled needs-human
```

## What's here

| Path | What it does |
| ---- | ------------ |
| `default.json` | The shared Renovate preset: a grouped PR for non-major updates, merged automatically once CI passes; majors get their own PR and are never merged automatically; linter and formatter updates (oxlint, oxfmt, `eslint-plugin-*`, RuboCop and its plugins) get their own grouped PR, so a new rule or a formatting change can't hold up everything else; a release must be 3 days old, except bottrall's own packages (`@bottrall/*` and the `rubocop-bottrall` gem), which arrive straight away; lockfile maintenance gets a weekly PR that merges itself once CI passes, held to the same 3-day wait by Bundler's `cooldown` and pnpm's `minimumReleaseAge` (set in `renovate.yml`), and it moves `Gemfile.lock` to the latest Bundler, which nothing else updates; gemspec dependencies are covered too (Renovate's bundler manager only reads the `Gemfile`), with `Gemfile.lock` refreshed in the same commit |
| `.github/workflows/renovate.yml` | Runs Renovate for every repo the GitHub App is installed on that has a `renovate.json` |
| `renovate.json` | Keeps this repo's own action pins current, Renovate's included, through the shared preset, but none of its PRs merge themselves: a person reviews every one, because these workflows hold the App's write token and mint Anthropic tokens, and every repo runs `fix.yml` from `main`. There's no `deps.yml` here, since deps has no CI to hook onto, so a red update is fixed by hand |
| `.github/workflows/fix.yml` | Reusable workflow each repo calls when its CI finishes on a `renovate/*` branch |
| `scripts/` | `attempt.sh` and `publish.sh` (the two halves of a fix), `merge.sh`, and `onboard.sh` for adding a repo |
| `prompts/fix.md` | What the agent is asked to do |
| `riffer/models.json` | Haiku 5.5 prices, so each run's cost shows up in the PR comment |
| `riffer/rig.rb` | Installed as `~/.riffer/rig.rb` for the agent: sends each request with the current federated Anthropic token |

A fix runs as two jobs on separate machines, because it executes freshly updated dependencies, any of which could be malicious. `attempt` runs them (setup, the rbs update, `bin/generate`, the agent) with only read-only GitHub credentials and a short-lived Anthropic token, and hands over a patch. `publish` holds the App's write token but runs none of the repo's code: it refuses patches that touch `.github/`, add symlinks or submodules, or rename files, then commits and pushes.

The fixer's commits only merge without review when every file they touch matches the `safe-paths` input: by default `Gemfile.lock`, `pnpm-lock.yaml`, `rbs_collection.lock.yaml` and `.rbs` files under `sig/`. Anything else waits for you with the `deps-review` label, including tests and RuboCop config, since CI runs those as code.

## Adding a repo

`scripts/onboard.sh <repo> [ci-workflow-file]` does steps 1–4 apart from installing the App, and opens a PR in the repo. By hand:

1. Install the GitHub App on the repo, and add it to the `RENOVATE_REPOSITORIES` variable on this repo (comma-separated `owner/name`).
2. Add the repo secrets `DEPS_APP_CLIENT_ID` and `DEPS_APP_PRIVATE_KEY`. No Anthropic secret is needed (see [Anthropic credentials](#anthropic-credentials)).
3. Add `renovate.json`:

   ```json
   { "extends": ["github>bottrall/deps"] }
   ```

4. Add `.github/workflows/deps.yml`, naming the CI workflow in `workflows`:

   ```yaml
   name: deps

   on:
     workflow_run:
       workflows: [ci]
       types: [completed]
       branches: ["renovate/**"]

   permissions:
     actions: read
     contents: read
     id-token: write

   jobs:
     deps:
       uses: bottrall/deps/.github/workflows/fix.yml@main
       secrets: inherit
   ```

For GitHub itself to merge Renovate's PRs, turn on **Allow auto-merge** and require the CI checks on the default branch (a ruleset, or branch protection). Without them, as on private repos on the Free plan, Renovate merges each PR itself on its next run after CI passes.

The preset pins GitHub Actions to commit digests, with the tag in a comment. Each repo gets one "Pin Dependencies" PR for that, which isn't merged automatically; after it, digest and version bumps ride in the grouped PR. Calls to this repo's `fix.yml` stay on `main`, because the Anthropic federation rule only accepts that ref.

## Setup (once)

This repo needs the secrets `DEPS_APP_CLIENT_ID` and `DEPS_APP_PRIVATE_KEY` for a GitHub App with these repository permissions: Contents, Pull requests, Issues, Commit statuses, Workflows and Checks (read and write), plus Actions and Metadata (read). The App's tokens are what make Renovate's and the fixer's pushes trigger CI, which pushes made with `GITHUB_TOKEN` don't.

This repo is public so its Actions minutes are free. Renovate's logs here name the repos in `RENOVATE_REPOSITORIES` and the dependencies it updates.

## Anthropic credentials

The agent authenticates with [Workload Identity Federation](https://platform.claude.com/docs/en/manage-claude/wif-providers/github-actions): each run exchanges the job's GitHub identity token for an Anthropic token that lasts minutes, so there is no API key to store or leak, and one federation rule covers every repo. riffer reads only a static key, and a token lasts at most twice the identity token's remaining life (about 10 minutes), so `attempt.sh` does the exchange itself and repeats it with a fresh identity token whenever half the current token's life has gone; `riffer/rig.rb` gives riffer a client that reads the current token from a file on every request. The fix workflow's `anthropic-*` inputs default to that rule's IDs; they aren't secret, because the rule only accepts tokens from this repo's fix workflow on `main`.

In the Claude Console, the `GitHub automation` workspace (with a monthly spend limit) holds everything GitHub-driven, `bottrall-bot` is the service account all bot jobs act as, and each job gets its own rule under **Workload identity**. This job's rule, `deps-fixer`:

| Field | Value |
| ----- | ----- |
| Issuer | `github-actions`: `https://token.actions.githubusercontent.com` (discovery) |
| Service account | `bottrall-bot` |
| Workspace | `GitHub automation` only |
| Subject prefix | `repo:bottrall@75273444/*`. GitHub's subjects carry the owner's and repo's immutable IDs (`repo:bottrall@75273444/riffer-rig@1248766665:ref:refs/heads/main`), so a renamed or re-registered `bottrall` can't match |
| Audience | `https://api.anthropic.com` |
| Claims | `repository_owner` = `bottrall`, `ref` = `refs/heads/main`, `event_name` = `workflow_run`, `job_workflow_ref` = `bottrall/deps/.github/workflows/fix.yml@refs/heads/main` |
| Scope | `workspace:developer` |
| Token lifetime | 600 seconds |

A new job that needs Claude gets a new rule for its own workflow, targeting the same service account and workspace.

With the `anthropic-*` inputs empty, the fixer falls back to an `ANTHROPIC_API_KEY` secret on the calling repo.
