# Images integration test leaks a per-repo image tag on every run

**Severity:** papercut · **Where:** `test/shotgun/images_integration_test.rb:12`
**Estimated effort:** penny
**Estimated value:** dime

`test_builds_a_copy_of_the_default_recipe` builds the default recipe into `Shotgun::Images.repo_image(repo)`, a tag of the form `localhost/shotgun-repo-<hash>:repo`. It never removes that tag. The hash comes from a fresh tmpdir path, so every run leaves one new tag behind. The other test in the same file that builds an image already removes its tag in an `ensure` block (`:70–71`).

**Repro:**
```sh
podman images --format '{{.Repository}}:{{.Tag}}' | sort > before
SHOTGUN_INTEGRATION=1 bundle exec ruby -Itest test/shotgun/images_integration_test.rb
podman images --format '{{.Repository}}:{{.Tag}}' | sort | comm -13 before -
```
The comparison prints one new `localhost/shotgun-repo-*:repo` tag. This was seen on each matrix run during the 2026-10-14 review-fix verification.

**Impact:** the developer's Podman store slowly fills with stale per-repo tags. They share layers with the default image, so disk use is small, but they clutter `podman images`, and the leak hides any tag a real failure leaves behind.

**Fix direction:** wrap the build in `begin … ensure system("podman", "rmi", "-f", Shotgun::Images.repo_image(repo), …)`, matching `:70–71`.

## Open Questions

- The host has roughly 40 older `shotgun-repo-*:repo` tags. It is not known how many came from this test and how many from other runs, so they were left alone.

## Decision

Fixed in `2bac07b`: the test now removes the per-repo tag in an `ensure` block. Verified with the repro above: one leaked tag before the fix, none after. The host's older `shotgun-repo-*:repo` tags were left alone.
