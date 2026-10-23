# A shell-form ENTRYPOINT passes the text preflight, then fails after the build

**Severity:** papercut · **Where:** `lib/shotgun/images.rb` (`validate_contract`)
**Estimated effort:** penny
**Estimated value:** dime

The text preflight accepts `ENTRYPOINT /usr/local/bin/shotgun-entrypoint` (shell form; an existing test asserts that). Podman builds it as `["/bin/sh", "-c", "…"]`, which drops the launch command. The built-image verification then refuses it, but only after a full build. The same happens with extra entrypoint arguments.

**Repro:** a repo Containerfile identical to the default except for a shell-form ENTRYPOINT. Approval and preflight pass, the build runs, and launch stops with `built image must have entrypoint ["/usr/local/bin/shotgun-entrypoint"] in exec form`.

**Impact:** slow feedback. The user waits for a build to learn something the text check could have told them.

**Fix direction:** have `validate_contract` require exec form (`["/usr/local/bin/shotgun-entrypoint"]`) with no extra arguments, and update the test that accepts shell form.

## Decision

Fixed on `cycle/git-escape-hardening` (5c1641d). The text preflight now accepts only the exact exec-form `["/usr/local/bin/shotgun-entrypoint"]` and refuses shell form or extra arguments before any build; the built-image check stays as a backstop and the integration test skips the preflight to exercise it. Unit suite green; the `SHOTGUN_INTEGRATION=1` image test was not run.
