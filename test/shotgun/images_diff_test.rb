require_relative "../test_helper"
require_relative "images_test_helper"

class Shotgun::ImagesDiffTest < Minitest::Test
  include Shotgun::ImagesTestHelper

  def test_changes_reports_added_and_removed_instruction_lines
    old = "FROM alpine\nUSER dev\nWORKDIR /workspace\nENTRYPOINT [\"e\"]\n"
    appended = old.sub("USER dev", "RUN apk add chromium\nUSER dev")
    context = ["  USER dev", "  WORKDIR /workspace", "  ENTRYPOINT [\"e\"]"]
    assert_equal ["  FROM alpine", "+ RUN apk add chromium", *context], Shotgun::Images::Diff.changes(old, appended)
    assert_equal ["  FROM alpine", "- RUN apk add chromium", *context], Shotgun::Images::Diff.changes(appended, old)
    # a rewritten line shows both sides, new first
    assert_equal ["  FROM alpine", "+ USER 65535", "- USER dev", "  WORKDIR /workspace", "  ENTRYPOINT [\"e\"]"],
                 Shotgun::Images::Diff.changes(old, old.gsub("USER dev", "USER 65535"))
    assert_empty Shotgun::Images::Diff.changes(old, old)
  end

  # A pure reorder — same lines, different order — is a behavior change (RUN
  # order matters), so it must never read as no change: the moved line shows
  # as removed from its old place and added at its new one, with the
  # unchanged lines as context so its new position is visible.
  def test_changes_reports_a_reorder_instead_of_nothing
    old = "RUN echo one\nRUN echo two\nUSER dev\n"
    swapped = "RUN echo two\nRUN echo one\nUSER dev\n"
    assert_equal ["- RUN echo one", "  RUN echo two", "+ RUN echo one", "  USER dev"],
                 Shotgun::Images::Diff.changes(old, swapped)
  end

  # Bytes that differ only in line endings still change the digest, so the
  # report is never empty: with no line-level difference it shows both sides.
  def test_changes_never_reports_nothing_for_differing_bytes
    assert_equal ["+ USER dev", "- USER dev"], Shotgun::Images::Diff.changes("USER dev\n", "USER dev\r\n")
  end

  # REVIEW.md finding 2: a move hidden among an addition must still show. A
  # multiset diff sees the two RUN lines on both sides and reports only the
  # LABEL, though the swap changes what the build does. The unchanged rm
  # stays as context between the two touch lines, so touch visibly moves
  # from before rm to after it.
  def test_changes_shows_a_move_alongside_an_addition
    old = "RUN touch /tmp/marker\nRUN rm /tmp/marker\n"
    new = "RUN rm /tmp/marker\nRUN touch /tmp/marker\nLABEL extra=added\n"
    assert_equal ["- RUN touch /tmp/marker", "  RUN rm /tmp/marker", "+ RUN touch /tmp/marker",
                  "+ LABEL extra=added"],
                 Shotgun::Images::Diff.changes(old, new)
  end

  def test_changes_shows_a_move_alongside_a_deletion
    old = "RUN echo one\nRUN echo two\nRUN echo three\n"
    new = "RUN echo two\nRUN echo one\n"
    assert_equal ["- RUN echo one", "  RUN echo two", "+ RUN echo one", "- RUN echo three"],
                 Shotgun::Images::Diff.changes(old, new)
  end

  # Unchanged contract directives around the move show as context, not
  # change, and the moved RUN still shows on both sides of the rm.
  def test_changes_shows_a_move_between_unchanged_contract_directives
    head = "FROM alpine\nUSER dev\nWORKDIR /workspace\n"
    tail = "ENTRYPOINT [\"e\"]\n"
    old = "#{head}RUN touch /tmp/marker\nRUN rm /tmp/marker\n#{tail}"
    new = "#{head}RUN rm /tmp/marker\nRUN touch /tmp/marker\nLABEL extra=added\n#{tail}"
    assert_equal ["  FROM alpine", "  USER dev", "  WORKDIR /workspace",
                  "- RUN touch /tmp/marker", "  RUN rm /tmp/marker", "+ RUN touch /tmp/marker",
                  "+ LABEL extra=added", "  ENTRYPOINT [\"e\"]"],
                 Shotgun::Images::Diff.changes(old, new)
  end

  # A one-line edit in a long recipe shows only a window of context around
  # it, with each elided stretch collapsed to a marker that no prefix or
  # Containerfile instruction could be mistaken for.
  def test_changes_trims_context_around_a_single_edit_in_a_long_recipe
    lines = (1..30).map { |n| "RUN echo #{n}" }
    old = "#{lines.join("\n")}\n"
    new = old.sub("RUN echo 15\n", "RUN echo fifteen\n")
    assert_equal ["@@ 11 unchanged lines @@", "  RUN echo 12", "  RUN echo 13", "  RUN echo 14",
                  "+ RUN echo fifteen", "- RUN echo 15",
                  "  RUN echo 16", "  RUN echo 17", "  RUN echo 18", "@@ 12 unchanged lines @@"],
                 Shotgun::Images::Diff.changes(old, new)
  end

  # A move whose ends are far apart gets a context window around each end, so
  # both its old neighbors and its new ones are visible.
  def test_changes_shows_context_around_both_ends_of_a_far_move
    lines = (1..30).map { |n| "RUN echo #{n}" }
    old = "#{lines.join("\n")}\n"
    moved = lines.dup
    moved.insert(24, moved.delete_at(4)) # "RUN echo 5" now runs after "RUN echo 25"
    assert_equal ["  RUN echo 1", "  RUN echo 2", "  RUN echo 3", "  RUN echo 4", "- RUN echo 5",
                  "  RUN echo 6", "  RUN echo 7", "  RUN echo 8", "@@ 14 unchanged lines @@",
                  "  RUN echo 23", "  RUN echo 24", "  RUN echo 25", "+ RUN echo 5",
                  "  RUN echo 26", "  RUN echo 27", "  RUN echo 28", "@@ 2 unchanged lines @@"],
                 Shotgun::Images::Diff.changes(old, "#{moved.join("\n")}\n")
  end

  # Windows that overlap or touch merge, and a one-line gap between them is
  # shown rather than replaced by a marker that saves nothing.
  def test_changes_merges_nearby_windows_and_shows_a_one_line_gap
    lines = (1..9).map { |n| "RUN echo #{n}" }
    old = "#{lines.join("\n")}\n"
    new = old.sub("RUN echo 1\n", "RUN echo one\n").sub("RUN echo 9\n", "RUN echo nine\n")
    assert_equal ["+ RUN echo one", "- RUN echo 1", *(2..8).map { |n| "  RUN echo #{n}" },
                  "+ RUN echo nine", "- RUN echo 9"],
                 Shotgun::Images::Diff.changes(old, new)
  end
end
