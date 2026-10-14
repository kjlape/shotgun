# Verify the built sandbox image's actual contract

**Priority:** normal · **Where:** `lib/shotgun/images.rb` (`validate_contract`, `build`)

**Scenario:** a repo Containerfile declares `USER dev`, `WORKDIR /workspace`, and the expected entrypoint, but creates `dev` with a uid/gid other than 65535, inherits an incompatible user database, or installs a missing/non-executable entrypoint. The current text preflight can accept these declarations without proving the resulting image is usable by the launcher. For the sandbox-image-config cycle, the user explicitly accepted this weaker guarantee; this follow-up strengthens it.

**Proposal:** after a successful build and before launch, validate the resulting image rather than only the recipe text. Check the effective user and actual uid/gid, working directory, and expected executable entrypoint; fail with a message naming the unmet expectation. Retain the cheap text preflight for early feedback. Until the image itself is verified, the text preflight should at least not be satisfied by heredoc body lines. Today a recipe with a heredoc is shown verbatim on first approval (`Images.instructions`, `HEREDOC`, `lib/shotgun/images.rb:26`), but `validate_contract` still reads it through `parsed_instructions`. A body line such as `USER dev` inside `RUN <<EOF … EOF` therefore counts as a directive (found in the 2026-10-14 review fixes on `cycle/sandbox-image-config`). Validation must not add host mounts, expose protected paths or host sockets, or grant additional sandbox capabilities. Add regression tests for recipes whose declarations pass preflight but whose built image violates the contract, alongside passing tests for the default recipe and scaffold.

**Open questions:**
- Which expectations can image metadata establish, and which require inspecting the filesystem or a tightly sandboxed probe? A probe must not execute an untrusted image on the host or trust an image's self-reported identity.
- Should validation cover only repo-built images initially, or also images named with `image`?
- How should validation tie to the exact built image identity so a mutable tag cannot invalidate the result before launch?
- Which entrypoint/layout expectations are mandatory across profiles, and which need profile-specific checks?
- For recipes containing heredocs, should the text preflight refuse outright, skip heredoc bodies (which requires modeling the heredoc grammar), or defer entirely to built-image verification?
