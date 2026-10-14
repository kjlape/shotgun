---
status: completed
completed: 2026-09-26
audited: ~
wave: 2
---

# Slice 03 — Launch the `repo` profile in rootless Podman

**Depends on:** 01-detect-profile
**Parallel with:** 02-override-file

**Done when:** `bundle exec rake test` passes unit tests over the assembled podman argv; with `SHOTGUN_INTEGRATION=1`, `exe/shotgun run <repo-with-repo-profile> -- echo hello` starts a rootless container visible in `podman ps` that prints `hello`, mounts the repo at `/workspace` read-write, and mounts a per-project named volume at the agent-state path; inside the container, `ls /home/dev/.ssh` and `ls /home/<user>` show no host home-directory contents (acceptance check asserted by the integration test).

---

## Deliverables

### Argv assembly — `lib/shotgun/launch.rb`

Functional core: build the podman argv for the `repo` profile. Pure method — takes resolved inputs, returns an array of strings; nothing is executed.

```ruby
RepoLaunch = Struct.new(:repo_dir, :state_volume, :image, :command, keyword_init: true)
# image defaults to "localhost/shotgun-agent:latest"; command is argv to run inside
# (empty → agent entrypoint)

class Shotgun::Launch
  # PodmanArgs emits: podman run --rm -it --userns=keep-id
  #   -v <repo_dir>:/workspace:Z -v <state_volume>:/home/dev/.pi -w /workspace
  #   <image> -- <command>. Exactly these mounts — never $HOME, never a socket.
  # @param launch [RepoLaunch]
  # @return [Array<String>]
  def self.podman_args(launch); end
end
```

### Project slug & volume naming — `lib/shotgun/slug.rb`

Functional core: deterministic per-project volume name from the repo path (basename + short hash), so two projects never share agent state (No Go: shared state across projects).

```ruby
class Shotgun::Slug
  # Maps an absolute repo dir to e.g. "shotgun-clientrails-a1b2c3".
  # Deterministic across processes (Digest::SHA256 of the path, first 6 hex chars).
  # @param repo_dir [String] @return [String]
  def self.state_volume(repo_dir); end
end
```

### Runner (imperative shell) — `lib/shotgun/runner.rb`

Executes the argv with a real PTY (interactive TUI support is a pitch requirement), inheriting stdio, forwarding signals, and propagating the container's exit code.

```ruby
class Shotgun::Runner
  # Execs podman with the given argv under a PTY.
  # @param argv [Array<String>]
  # @return [Integer] container exit code
  # @raise [Shotgun::Error] if podman is not installed or fails to start
  def self.run(argv); end
end
```

### CLI subcommand — `exe/shotgun`

`shotgun run <repo> [-- <args>]`: detect profile, refuse non-`repo` profiles for now (print `profile <x> not supported yet`), assemble argv, print the two-line mount summary, run.

---

## Tests

- `Shotgun::Launch.podman_args` emits exactly the keep-id/`-v`/`-w` flags for a sample `RepoLaunch`; repo mount is `:Z` rw; state volume mounts at `/home/dev/.pi`
- `Shotgun::Launch.podman_args` never contains the string `$HOME`, `/var/run/docker.sock`, or any mount outside repo + state volume (invariant test over generated argv)
- `Shotgun::Slug.state_volume` is deterministic and differs for two different repo paths
- CLI: `exe/shotgun run <fixture>` on a compose-detected fixture exits non-zero with `profile compose not supported yet`
- Integration (`SHOTGUN_INTEGRATION=1`): `exe/shotgun run <fixture> -- echo hello` exits 0, prints `hello`; inside the container `test -f /workspace/README.md` passes and `ls /home/dev/.ssh` fails (path absent); the named volume appears in `podman volume ls`
