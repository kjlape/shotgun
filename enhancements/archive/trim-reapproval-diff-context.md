# Trim context in the Containerfile re-approval diff

**Priority:** low · **Where:** `lib/shotgun/images.rb:181` (`changes`, `line_diff`), rendered by `lib/shotgun/approval.rb:70`

**Scenario:** when a repo's approved Containerfile changes, the re-approval prompt now shows an order-sensitive diff with *every* unchanged line as context, so a moved instruction's new position is visible (REVIEW.md finding 2, fixed on `cycle/sandbox-image-config` in `13b8756`). For today's small recipes that's fine. For a long Containerfile, though, a one-line edit prints the whole file, and the actual change is easy to miss in the prompt.

**Proposal:** show a fixed window of context lines (for example 3) around each changed run, as unified diff does, with a marker line for elided ranges. Keep the guarantees the finding 2 fix established:
- a moved line appears as `-` at its old position and `+` at its new one
- the context still shows what the moved line now runs before or after
- identical text gives an empty diff
- a line-ending-only change still renders something

Keep the `"+ "`, `"- "` and `"  "` prefixes, so `approval.rb` stays unchanged. Add tests for a long recipe with a single edit and for a move whose two ends are far apart.

**Open questions:**
- When a move's two ends are far apart, is a context window around each end enough for a reviewer to understand the reorder? Or should moves force wider context, or both full versions as before?
- Does an elision marker need to be visually distinct in the PTY prompt so it can't be mistaken for a recipe line, for example by not matching any valid instruction?

## Decision

Implemented in `40ca7b5`. The diff keeps 3 context lines around each changed line, and windows that overlap or touch merge. A longer unchanged stretch becomes one `@@ N unchanged lines @@` marker; a one-line gap is shown instead. A far move gets a window around each end. The marker can't pass for a recipe line, because every recipe line in the prompt carries a `"+ "`, `"- "` or `"  "` prefix. The line-ending-only fallback still shows both versions in full. `approval.rb` is unchanged.
