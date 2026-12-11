module Shotgun
  # What `shotgun skill` prints: a SKILL.md that teaches a coding agent on
  # the host to drive Shotgun unattended. Kept short on purpose; the README
  # holds the rest. Save it with `shotgun skill > <skills dir>/shotgun/SKILL.md`.
  SKILL = <<~MD
    ---
    name: shotgun
    description: Run a coding agent unattended in a rootless Podman sandbox that can write only the repo. Use to delegate work on a repo to a sandboxed agent, then watch, stop and collect it.
    ---

    # shotgun

    Runs an agent (pi, claude, codex) in a container whose only writable host path is the repo. No $HOME, no host container socket.

    ## Launch (unattended)

    ```sh
    shotgun --headless --git --profile repo \\
      --session-id fix-42 --events /tmp/fix-42.jsonl \\
      --agent claude <repo> -- claude -p "fix the failing spec"
    ```

    - `--headless`: never prompt. Exits 75 if a person must approve something; tell the user, don't retry with `--yolo`.
    - `--git`: agent works in a private clone; your checkout is read-only. Needs the `repo` profile.
    - `--profile <p>` pins a narrower profile; `--allow-profiles <p,…>` refuses any other. Both only narrow. See what a repo needs with `shotgun detect <repo>`.
    - `--session-id`: 1-64 of `[A-Za-z0-9_-]`, never reused.
    - `--events <path>`: JSON lines `launch`, `started`, `state` (working|blocked|idle), `exit`. Read the `exit` event's `reason`, not the exit status: the agent may exit 2/3/75 itself.

    Exit: agent's own status; 2 refused; 3 launch failed; 75 approval needed.

    ## Watch, stop, collect

    ```sh
    shotgun sessions [<repo>] --json   # state of each session
    shotgun stop <id>                  # SIGTERM, then SIGKILL after 5s (kill: now)
    shotgun deliver <repo>             # ended git-mode sessions -> shotgun/<id> branches
    shotgun clean --session <id> --yes # drop a delivered session's leftovers
    ```

    `deliver` exits 2 and holds a session back if it has uncommitted work. It never moves an existing branch.

    ## Don't

    - Edit `.pi-sandbox` to widen access, or pass `--yolo`, without the user's say-so. Widening always needs a person.
    - Point `--events` inside the repo (refused).
    - Use `clean --all`: it discards undelivered work.

    Full flags: `shotgun --help`.
  MD
end
