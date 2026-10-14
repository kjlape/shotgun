# Review: sandbox image configuration

**Branch:** `cycle/sandbox-image-config`  
**Reviewed HEAD:** `3104318fb83aa2d69453db2625c144d2f82e04fb`  
**Base:** `master` at `d58078de043fb302691ef2fd8d4ab3d45129a12b`  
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
