class Shotgun::Images
  # The re-approval diff between the approved Containerfile and the current one.
  module Diff
    extend self

    # Unchanged lines kept on each side of a changed run.
    CONTEXT = 3

    # Stands in for an elided stretch of unchanged lines. The "@@" start keeps
    # it from reading as a recipe line: it carries none of the "+ "/"- "/"  "
    # prefixes and echoes the unified-diff hunk header.
    ELISION = "@@ %d unchanged lines @@"

    # Unified-diff-style change lines between the approved and current text,
    # in file order: "+ ..." only in the new text, "- ..." only in the old one
    # (within a changed run, added lines first), "  ..." unchanged context.
    # Order-sensitive (an LCS line diff) because RUN order is behavior: a
    # multiset diff reports nothing for a moved line, so a swap riding along
    # with any addition or deletion would show only the harmless line. A moved
    # line shows as removed at its old place and added at its new one, with
    # CONTEXT lines around each end. Longer unchanged stretches collapse to one
    # ELISION marker. The diff only has to be honest, never minimal: the
    # digest, not the diff, is what gets approved. Texts differing only in line
    # endings diff to nothing but context, so that case renders both sides
    # whole instead.
    # @param old_text [String] the approved bytes  @param new_text [String] the current bytes
    # @return [Array<String>] empty only when the texts are equal
    def changes(old_text, new_text)
      return [] if old_text == new_text

      old_lines = old_text.to_s.lines(chomp: true)
      new_lines = new_text.to_s.lines(chomp: true)
      diff = line_diff(old_lines, new_lines)
      return trim_context(diff) unless diff.all? { |line| line.start_with?("  ") }

      new_lines.map { |line| "+ #{line}" } + old_lines.map { |line| "- #{line}" }
    end

    private

    # LCS line diff of old against new, flushing each changed run as its "+"
    # lines then its "-" lines. Containerfiles are small, so the O(n*m) suffix
    # table is fine.
    # @return [Array<String>] "+ "/"- "/"  " lines; only context when equal
    def line_diff(old_lines, new_lines)
      # lcs[i][j]: length of the LCS of old_lines[i..] and new_lines[j..]
      lcs = Array.new(old_lines.size + 1) { Array.new(new_lines.size + 1, 0) }
      (old_lines.size - 1).downto(0) do |i|
        (new_lines.size - 1).downto(0) do |j|
          lcs[i][j] = if old_lines[i] == new_lines[j]
                        lcs[i + 1][j + 1] + 1
                      else
                        [lcs[i + 1][j], lcs[i][j + 1]].max
                      end
        end
      end

      out = []
      added = []
      removed = []
      flush = lambda do
        out.concat(added.map { |line| "+ #{line}" }, removed.map { |line| "- #{line}" })
        added.clear
        removed.clear
      end
      i = j = 0
      while i < old_lines.size || j < new_lines.size
        if i < old_lines.size && j < new_lines.size && old_lines[i] == new_lines[j]
          flush.call
          out << "  #{old_lines[i]}"
          i += 1
          j += 1
        elsif j >= new_lines.size || (i < old_lines.size && lcs[i + 1][j] >= lcs[i][j + 1])
          removed << old_lines[i]
          i += 1
        else
          added << new_lines[j]
          j += 1
        end
      end
      flush.call
      out
    end

    # Keeps CONTEXT lines around each changed run and replaces each longer
    # unchanged stretch with an ELISION marker; windows that overlap or touch
    # merge. A one-line gap is shown rather than elided, since the marker would
    # save nothing.
    def trim_context(diff)
      keep = Array.new(diff.size, false)
      diff.each_with_index do |line, index|
        next if line.start_with?("  ")

        ([index - CONTEXT, 0].max..[index + CONTEXT, diff.size - 1].min).each { |k| keep[k] = true }
      end

      out = []
      index = 0
      while index < diff.size
        if keep[index]
          out << diff[index]
          index += 1
          next
        end
        stop = index
        stop += 1 while stop < diff.size && !keep[stop]
        out.concat(stop - index == 1 ? [diff[index]] : [format(ELISION, stop - index)])
        index = stop
      end
      out
    end
  end
end
