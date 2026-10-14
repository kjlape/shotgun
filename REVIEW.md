# Review: sandbox image configuration

**Branch:** `cycle/sandbox-image-config`\
**Reviewed HEAD:** `3104318fb83aa2d69453db2625c144d2f82e04fb`\
**Base:** `master` at `d58078de043fb302691ef2fd8d4ab3d45129a12b`\
**Recommendation:** changes requested before landing, particularly the three P1 findings below.

Reviewed the five slices, their overview and reconciliation decisions, the pitch, workflow, changed implementation, tests, and security documentation. No product code was changed, and no branches were merged or pushed.

## Findings

### 1. P1 — A comment ending in `\` hides a real build instruction from first approval

**Where:** `lib/shotgun/images.rb:274–292` (`parsed_instructions`), consumed by `lib/shotgun/approval.rb`'s initial instruction list.

The parser joins continuation lines **before** checking whether a line is a comment. Podman does not continue comment lines. Consequently, a comment ending in a backslash swallows the next real instruction in Shotgun's display, although Podman executes it. A repo can ask the user to approve a seemingly innocuous recipe while hiding a `RUN` instruction.

**Verified repro:**

```dockerfile
FROM localhost/shotgun-agent:latest
# merely a comment \
RUN echo REVIEW_HIDDEN_INSTRUCTION
USER dev
WORKDIR /workspace
ENTRYPOINT ["/usr/local/bin/shotgun-entrypoint"]
```

`Images.instructions` returns only `FROM`, `USER`, `WORKDIR`, and `ENTRYPOINT`. The contract check accepts the file. A real `Images.build` of these bytes succeeds and reports:

```text
STEP 2/5: RUN echo REVIEW_HIDDEN_INSTRUCTION
REVIEW_HIDDEN_INSTRUCTION
```

The digest/tempfile protections correctly preserve the bytes, but cannot compensate for a misleading approval display. This is distinct from the accepted text-only **built-image contract** limitation.

**Fix direction:** discard comment-only lines before continuation handling, including comments within an ongoing logical instruction. Make the approval display faithful to Podman's syntax; for unsupported syntax, showing the complete raw recipe is safer than silently omitting content. Add this regression at the parser and approval/CLI levels, with a real-Podman parser comparison where practical.

### 2. P1 — Mixed reorders and additions conceal behavior changes in re-approval

**Where:** `lib/shotgun/images.rb:166–174` (`changes`).

The multiset comparison cannot detect instruction moves. The whole-file fallback handles a *pure* reorder, but the early return bypasses it whenever any line is also added or removed. Thus, adding a harmless comment or label while moving existing instructions hides the substantive behavior change in the approval diff.

**Verified repro:**

Old:

```dockerfile
RUN touch /tmp/marker
RUN rm /tmp/marker
```

New:

```dockerfile
RUN rm /tmp/marker
RUN touch /tmp/marker
LABEL extra=added
```

`Images.changes(old, new)` returns only:

```text
+ LABEL extra=added
```

The unchanged surrounding contract directives do not affect this result. The old sequence leaves no marker; the new sequence can fail at its first command or leave a marker, depending on base state. More consequential instruction moves can be hidden the same way. The user does get a prompt, but is not shown the changed behavior they are approving.

**Fix direction:** use an order-sensitive line diff, or conservatively show both complete versions when retained lines have changed order, even if additions/removals also exist. Add mixed reorder-plus-addition and reorder-plus-deletion tests, not just the existing pure-reorder test.

### 3. P1 — Scaffold's checked config path can be swapped into an outside write

**Where:** `lib/shotgun/scaffold.rb:200–212, 430–433` (config symlink check and subsequent writes).

Containment is checked earlier, but the final `File.write(config_path, new_config)` follows whatever symlink exists at write time. An agent in an already-running sandbox can replace `.pi-sandbox` after validation with a symlink to a host path. The host-side scaffold then truncates/writes that outside file, including paths forbidden by Shotgun's protected-path policy. No additional grant or prompt is required.

**Verified deterministic race repro:** in a temporary repo with a regular `.pi-sandbox` containing `profile = "repo"`, create an outside sentinel file containing `DO NOT OVERWRITE`. At the final config-write boundary, replace `.pi-sandbox` with a symlink to that sentinel, then allow the original `File.write` to proceed. `Scaffold.run` returns success, and the **outside** sentinel becomes:

```toml
profile = "repo"
containerfile = "sandbox/Containerfile"
```

The sentinel was only a temporary test file; no real credentials or host config were targeted. Static symlink rejection tests do not cover this writable-workspace race. The target Containerfile also uses a check-then-`File.write` sequence, so its no-overwrite guarantee needs equivalent race-safe handling.

**Fix direction:** make writes race-safe, rather than relying on earlier path checks. Atomically replace the config using a private temporary file in a trusted/pinned parent directory without following the destination symlink; create the Containerfile exclusively, and guard against ancestor-directory swaps. Preserve the existing config if writing fails. Add deterministic symlink-swap and concurrent-target-creation regressions asserting that outside files and competing files remain untouched.

### 4. P2 — Real-Podman integration tests change the engine's storage via `HOME`

**Where:** `test/shotgun/cli_image_integration_test.rb:130–148, 170–176, 201–210`.

The CLI gets a temporary `HOME` to isolate approvals, but the real Podman wrapper inherits it too. Without `XDG_DATA_HOME` explicitly set, Podman therefore uses a fresh image/volume store under that temporary home. The prebuilt default image is invisible to the named-local-image test; scaffold tests populate a different store; teardown invokes Podman under the parent's real `HOME`, targeting the wrong store. Removing the temporary directory can also fail on subordinate-uid-owned overlay contents and mask the original test result.

**Observed:** the documented clean test environment, with no `XDG_DATA_HOME`, produced **7 runs, 47 assertions, 1 failure, 4 errors** for the two new integration files. The named-local-image case attempted to pull from `localhost` and failed with connection refused, despite `podman image exists localhost/shotgun-agent:latest` succeeding under the actual host home. Four cases raised `Errno::ENOTEMPTY` during temporary-directory cleanup, leaving about 653 MB each. Those four test directories were subsequently removed with a scoped `podman unshare` cleanup.

Preserving storage with `XDG_DATA_HOME=/home/kjlape/.local/share` made the same seven tests pass: **53 assertions, no failures/errors/skips**. This confirms an environment/cleanup defect in the harness, not a demonstrated failure of the ordinary image launch path.

**Fix direction:** separate the CLI's temporary approval home from Podman's explicit engine environment/storage. Use that same engine configuration for setup, launches, and teardown. Register build tags before operations that can fail, and clean images/volumes before deleting temporary storage. Add coverage with `XDG_DATA_HOME` unset so the acceptance matrix does not depend on an undocumented inherited variable.

### 5. P2 — A scaffold destination equal to `.pi-sandbox` is overwritten by the config write

**Where:** `lib/shotgun/scaffold.rb:186–233, 430–433`.

The target and config paths are checked independently, but never checked for equality. In a repo with no config, `shotgun scaffold --file .pi-sandbox` writes the template, immediately overwrites it with its config line, and reports success. The next launch then tries to parse TOML as a Containerfile and fails.

**Verified repro:** `Scaffold.run(repo, rel_path: ".pi-sandbox")` returns `.pi-sandbox`, but the file contains only `containerfile = ".pi-sandbox"`. `Images.snapshot` then raises `must run as user 'dev' ... (found: no USER instruction)`.

**Fix direction:** reject a target resolving to the config path before any writes, including normalized aliases such as `sandbox/../.pi-sandbox`. Add unit and CLI tests asserting a descriptive refusal and no created files.

## Verification

All commands below ran in the cycle workspace. Ruby/Bundler used this environment prefix:

```sh
env PATH=/home/linuxbrew/.linuxbrew/bin:/usr/bin:/bin \
  GEM_HOME=/home/linuxbrew/.linuxbrew/lib/ruby/gems/4.0.0 \
  GEM_PATH=/home/linuxbrew/.linuxbrew/lib/ruby/gems/4.0.0 \
  WAYLAND_DISPLAY=wayland-0 XDG_RUNTIME_DIR=/run/user/1000
```

- `bundle exec rake`: **339 runs, 1,939 assertions, 0 failures, 0 errors, 21 skips**. Integration tests are skipped by default.
- `SHOTGUN_INTEGRATION=1 bundle exec ruby -Itest -e 'require_relative "test/shotgun/cli_image_integration_test"; require_relative "test/shotgun/images_integration_test"'`: **7 runs, 47 assertions, 1 failure, 4 errors**, as described in finding 4.
- Same integration command with `XDG_DATA_HOME=/home/kjlape/.local/share`: **7 runs, 53 assertions, 0 failures, 0 errors, 0 skips**.
- Separate named-local-image test with storage preserved: **1 run, 7 assertions, green**.
- Direct harmless real-Podman build reproduced finding 1; its per-repo tag was removed afterward. Ruby probes reproduced findings 2, 3, and 5 using temporary files.
- `git diff --check master...HEAD`: passes.

The entire pre-existing real-Podman suite was **not** rerun. A separate read-only review-agent attempt did not complete; the findings above were manually checked/reproduced rather than treated as independently endorsed.

## Plan alignment / accepted risks

The cycle delivers named-image wiring, approval-before-build ordering, private-copy build input, scaffold convenience, help, and the documentation/integration matrix within the planned modules. Planning remains Podman-free for image preparation. Serialization of slices 03/04 is justified by their shared ownership of `exe/shotgun`.

The explicitly human-accepted text-only image-contract preflight and its follow-up (`enhancements/verify-built-image-contract.md`) are **not** new blockers in this review. Likewise, approvals not covering mutable `COPY` inputs/downloads, no image caching/pruning policy, and the existing open git/SELinux bugs remain documented/out of scope. Nothing here requests digest pinning, image publishing, capability expansion, or changes to the default image.

## Resolution (2026-10-14)

The review text above is kept as written. Its original form is commit `ec6fe16`; the only edit since is that the header's trailing-space line breaks became backslash breaks, so `git diff --check` passes. All five findings are fixed on `cycle/sandbox-image-config`. Each fix was built by one Builder, on its own branch and worktree created with `bin/cycle builder`. Writes were serialized by file ownership:

- `images.rb`: finding 1, then finding 2
- `scaffold.rb`: finding 5, then finding 3
- finding 4 ran in parallel and touched only the integration harness

Each Builder wrote its regression test first and showed it failing on the unfixed code. The Manager then reran each red/green pair independently against the cycle branch's previous implementation before merging with `bin/cycle merge`.

**Deviation:** the Builders ran as Claude Code general-purpose agents, given `.pi/agents/Builder.md` as binding instructions. The `bin/builders` roster contains only pi/openrouter models, which this session's `Agent` tool cannot select. The human approved this deviation. Finding 5 ran on Sonnet; findings 1–4 ran on Opus.

| # | Fix commit(s) | Merge | Regression evidence (red → green) |
|---|---|---|---|
| 1 | `f9201b1` drop comment lines before joining containerfile continuations | `b8c0063` | 6 unit/CLI failures on the old parser → green. A real-Podman comparison (`images_integration_test.rb`, `test_every_step_podman_runs_is_on_the_approval_list`) asserts that Podman's `STEP n/m:` list equals `Images.instructions`. |
| 2 | `ab67301` show moved containerfile lines in the re-approval diff; `13b8756` show unchanged lines as context | `2fa79b2` | 6 failures on the old `changes` → green. The REVIEW repro now renders `- RUN touch`, `  RUN rm`, `+ RUN touch`, `+ LABEL extra=added`. |
| 3 | `fa9e749` write scaffold files race-safely without following swapped paths | `f15a946` | The old write path, given only the test hook seam, had 5 failures: the outside sentinel was overwritten, a file was created in an outside directory, and a planted target was clobbered. With the fix, green. |
| 4 | `dac7918` keep the cli image integration tests on the parent podman store | `60c479d` | With `XDG_DATA_HOME` unset, the old harness gave 7 runs, 1 failure, 4 errors (pull refused, `ENOTEMPTY`). It now passes 9/9. A new guard test asserts that the CLI's Podman `GraphRoot` equals the parent's. |
| 5 | `5804220` refuse a scaffold target that is the sandbox config file | `e255163` | 4 failures (unit and CLI) → green. Covers `.pi-sandbox`, `./.pi-sandbox`, `sandbox/../.pi-sandbox`, and an in-repo symlink to the config. |

**How each fix works:**

1. Comment and blank lines are dropped *before* continuations are joined, which matches Podman. The parser also stopped hiding steps in two related ways, both fixed:
   - a continuation still open at end-of-file was dropped
   - a `# escape=` directive was ignored

   Recipes with a heredoc are shown verbatim in the first-approval prompt, because the parser does not model heredoc bodies.
2. `Images.changes` is now an order-sensitive LCS line diff with full context (`"  "` for unchanged lines), so a moved instruction shows both where it was removed and where it now runs.
3. The scaffold's write phase pins the repo root and each target parent with no-follow directory opens. It writes relative to those descriptors through `/proc/self/fd`, creates the Containerfile with `O_EXCL|O_NOFOLLOW`, and replaces `.pi-sandbox` by writing an exclusive temp file and then `rename(2)`. If anything fails, the original config bytes are kept.
4. The test's Podman shim pins `XDG_DATA_HOME` and `XDG_CONFIG_HOME` to the parent's values (`podman_engine_env` in `test/integration_helper.rb`). The CLI keeps its temporary approvals `HOME`. Built tags are registered for cleanup before the first build.
5. A target that resolves to the config path, either lexically or by inode, is refused before anything is written.

### Verification on the integrated branch (`2fa79b2`)

All commands used the environment prefix above.

- `bundle exec rake`: **362 runs, 2,036 assertions, 0 failures, 0 errors, 23 skips**.
- New real-Podman matrix (`cli_image_integration_test` + `images_integration_test`):
  - `XDG_DATA_HOME` **unset**: **9 runs, 64 assertions, 0 failures, 0 errors, 0 skips**.
  - `XDG_DATA_HOME=/home/kjlape/.local/share`: **9 runs, 64 assertions, 0 failures, 0 errors, 0 skips**.
  - No `shotgun-*` volumes and no temporary directories were left behind.
- Full `SHOTGUN_INTEGRATION=1 bundle exec rake` with `XDG_DATA_HOME` set: **362 runs, 2,237 assertions, 1 failure**. The failure is in `GuiIntegrationTest#test_gui_compose_keeps_wayland_socket_and_nested_engine`, and it was an environment artifact. The prefix above hard-codes `WAYLAND_DISPLAY=wayland-0`, but this host's socket is `wayland-1`. Rerunning `gui_integration_test.rb` with `WAYLAND_DISPLAY=wayland-1` gives **2 runs, 8 assertions, 0 failures**. (An earlier version of this section called it a pre-existing failure; that was wrong.)
- Full `SHOTGUN_INTEGRATION=1 bundle exec rake` with `XDG_DATA_HOME` unset: 5 failures in `run_integration_test.rb` and `deliver_integration_test.rb`. They try to pull `localhost/shotgun-agent:latest`, and the same 5 tests fail on `master` with `XDG_DATA_HOME` unset. They come from finding 4's defect in harness files outside this cycle. Filed as `bugs/run-deliver-integration-tests-move-podman-store-via-home.md`.
- `git diff --check master...HEAD`: passes.

### Remaining risks and follow-ups

- **Image tag leak:** `images_integration_test.rb#test_builds_a_copy_of_the_default_recipe` leaves one `localhost/shotgun-repo-*:repo` tag per run. This is pre-existing and filed as `bugs/images-integration-test-leaks-a-repo-image-per-run.md`. Tags left by this verification were removed by hand; older `shotgun-repo-*` tags on the host predate it and were left alone.
- **Other integration files:** `run_integration_test.rb` and `deliver_integration_test.rb` should adopt `podman_engine_env`. Filed as `bugs/run-deliver-integration-tests-move-podman-store-via-home.md`.
- **Contract check under heredocs:** with a heredoc, only the *display* falls back to the verbatim recipe. The text-only contract check still parses heredoc body lines as instructions. This falls under the accepted text-only contract limitation (`enhancements/verify-built-image-contract.md`), and the contract check was not widened.
- **Scaffold behavior changes:**
  - An in-repo `.pi-sandbox` symlink is now refused, where it used to be followed.
  - Replacing the config by rename splits hard links and resets ownership to the invoking user. Mode bits are kept.
  - The scaffold now requires Linux `/proc`; without it the scaffold fails cleanly rather than writing.
  - An agent that moves a pinned parent directory *within* the repo mid-scaffold can make the Containerfile land in the moved directory. That is still inside the repo, so it is not an outside write.
- **Long prompts:** the re-approval prompt now prints the whole Containerfile as context, which grows long for large recipes. When several minimal diffs are equally valid, the LCS tie-break picks one, but each of them is correct.
