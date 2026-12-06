# Development workflow

## Setup

- Ruby ≥ 3.2 and Bundler: `bundle install`. Runtime deps: `toml-rb`. Test deps: `minitest`, `rake`.
- Rootless Podman, needed only for integration tests and real launches.
- Agent image, needed only for integration tests and real launches:
  ```sh
  podman build -t localhost/shotgun-agent:latest container/
  ```
  Rebuild after any change under `container/`.

## Running

```sh
exe/shotgun detect <repo> [--paths]      # print the detected profile (and whitelisted paths)
exe/shotgun [--yolo|--headless] [--egress] [--git] [--profile <p>] [--agent pi|claude|codex] <repo> [--] [cmd…]  # launch (default: the agent); --egress: allowlist egress; --git/--profile: narrow without approval
SHOTGUN_NO_LAUNCH=1 exe/shotgun <repo> sh # print summary + "would run: podman …" on stderr, no launch
exe/shotgun deliver [<repo>] [--clean]    # land ended git-mode sessions as shotgun/<id> branches (--clean: then remove their volumes)
exe/shotgun clean [<repo>|--session <id>|--everywhere] [--dry-run] [--yes] [--json]  # remove ended sessions' leftovers
exe/shotgun [--session-id <id>] [--events <path>] <repo>  # name the session; JSON lines about it to path
exe/shotgun sessions [<repo>] [--json]    # list sessions and their state
exe/shotgun stop|kill <id>                # end a session started by any shotgun process
exe/shotgun signing create --name NAME --email EMAIL [--expires 30d|4w|YYYY-MM-DD]  # make the agent signing key
exe/shotgun signing status                # show it (exit 1: missing or expired)
exe/shotgun signing remove [--yes]        # delete it (also remove it from your forge)
```

`SHOTGUN_NO_LAUNCH` is the fastest way to see the argv a change produces.

## Testing

```sh
bundle exec rake                                           # full unit suite (~7s)
bundle exec ruby -Itest test/shotgun/scan_test.rb          # one file
bundle exec ruby -Itest test/shotgun/scan_test.rb -n /cargo/  # matching tests
SHOTGUN_INTEGRATION=1 bundle exec rake                     # also run real podman launches
```

- Tests live in `test/shotgun/<module>_test.rb`, one file per `lib/shotgun/<module>.rb`. The `cli_*_test.rb` files shell out to `exe/shotgun`.
- Fixture repos are in `test/fixtures/<scenario>/`. Add a directory there for each new detection or override case.
- `*_integration_test.rb` include `Shotgun::IntegrationTest` (`test/integration_helper.rb`) and pass every repo they launch through `sandbox_repo`, so teardown removes its podman volumes (and any container still using them). A run that leaves a `shotgun-*` volume behind prints a warning.
- `*_integration_test.rb` skip unless `SHOTGUN_INTEGRATION=1` is set and podman is installed. They need the image built. Run them after changing `launch.rb`, `compose_launch.rb`, `gui_launch.rb`, `runner.rb`, `session.rb`, `lifecycle.rb`, `deliver.rb`, `egress.rb`, `agent.rb`, `state_broker.rb`, `limits.rb`, `clean.rb`, `key_transport/`, `signing.rb`, or `container/`. `state_broker_integration_test.rb` runs Claude Code, Codex and pi offline (a fake key or token, a dead local URL; no model is called). `egress_integration_test.rb` also needs outbound network access (it reaches `api.anthropic.com` through the proxy). So does `unattended_acceptance_integration_test.rb`, the roadmap's acceptance check in one headless `--agent claude` launch. `key_transport_integration_test.rb`, `signing_clone_integration_test.rb` and `signing_acceptance_integration_test.rb` need host `ssh-keygen` (they skip without it), and the last two the default image rebuilt with `openssh-keygen`; the acceptance test launches a real `signing = true` session, delivers it, verifies the commit's signature on the host and checks no `shotgun-signing-*` secret is left. Their tmp `$HOME` holds the key store; podman stays on the real store (`podman_engine_env`). `rails_app_recipe_integration_test.rb` builds `test/fixtures/rails-app-containerfile/` (base images, apk, npm, a gem from rubygems): minutes the first time, seconds from podman's layer cache after that; it removes only its own per-repo tag.
- `egress_proxy_test.rb` runs `container/egress-proxy.mjs` with the host's node inside `unshare -rn` (an upstream on an address on `lo`), so the proxy's request handling is tested without podman, the image or the internet; it skips without node or unprivileged user namespaces.
- Tests that touch `$HOME`, like the approval, paths and harness tests, point it at a tmpdir. Don't let them touch the real one.
- Cleanup tests never remove the machine's own podman state: `clean_integration_test.rb` removes only volumes its own sessions made, runs `clean --everywhere` only as a dry run, and untags only tags it created. Untag by `podman untag <tag> <tag>`; `podman untag <tag>` alone strips every name from the image.
- `test/test_helper.rb` drops every `HERDR_*` variable, so a run from a herdr pane never reports into a real pane; herdr tests use `test/fake_herdr.rb`, a fake socket.
- Write the test first when fixing an escape. The repro in the matching `bugs/*.md` file usually translates directly into one.

## Making a change

1. Find the file in the table in [ARCHITECTURE.md](ARCHITECTURE.md).
2. Match the local style. Each public class method has a doc comment with `@param`, `@return` and `@raise`, and the comments explain *why* (kernel, podman or SELinux quirks). Keep those comments accurate when behavior changes.
3. If what the sandbox can reach changes, update `docs/profiles.md`. If you add forwarded config, update the audit comment in `lib/shotgun/harness.rb`.
4. Run `bundle exec rake` before committing.

## Commits

- One logical change per commit, with a lowercase imperative subject that describes the behavior, e.g. `mount git hooks and config read-only in the sandbox`.
- Develop on a branch. Worktrees go under `worktrees/`, which is gitignored.

## Tracking work

- **Bugs:** `bugs/<slug>.md` with a title, `**Severity:** … · **Where:** file:line`, then a description, **Repro**, **Impact**, and **Fix direction**. When a bug is concluded — fixed and verified, or explicitly punted — `git mv` it to `bugs/archive/<slug>.md` with a closing **Decision** section recording the outcome. Never delete a bug file; an archived one found unresolved moves back out.
- **Enhancements:** `enhancements/<slug>.md` with **Priority**, **Where**, **Scenario**, **Proposal**, and **Open questions**.
- **Larger features:** use a Shape Up pitch in `pitches/<slug>.md` (frontmatter `status`), broken into vertical slices under `slices/<slug>/` (`00-overview.md` plus numbered slice files).
