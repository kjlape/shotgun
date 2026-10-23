require_relative "../test_helper"
require_relative "images_test_helper"

class Shotgun::ImagesContainerfileTest < Minitest::Test
  include Shotgun::ImagesTestHelper

  def test_instructions_list_logical_lines_without_comments_or_blanks
    text = "# a comment\n\nFROM docker.io/library/alpine:3.24\nRUN apk add curl \\\n  --no-cache\n\nUSER dev\n"
    assert_equal ["FROM docker.io/library/alpine:3.24", "RUN apk add curl --no-cache", "USER dev"],
                 Shotgun::Images.instructions(text)
  end

  # A continuation fragment may itself end in a marker: the three-line RUN is
  # one instruction, not a truncated two-line one plus junk.
  def test_instructions_join_every_line_of_an_ongoing_continuation
    text = "RUN apk add curl \\\n  --no-cache \\\n  chromium\nUSER dev\n"
    assert_equal ["RUN apk add curl --no-cache chromium", "USER dev"], Shotgun::Images.instructions(text)
  end

  # Podman drops comment lines before it joins continuations, so a comment
  # ending in a backslash continues nothing: the RUN after it is a real step
  # and must reach the approval list (REVIEW.md finding 1).
  def test_instructions_never_let_a_comment_swallow_the_next_instruction
    text = "FROM localhost/shotgun-agent:latest\n# merely a comment \\\nRUN echo REVIEW_HIDDEN_INSTRUCTION\n" \
           "USER dev\nWORKDIR /workspace\nENTRYPOINT [\"/usr/local/bin/shotgun-entrypoint\"]\n"
    assert_includes Shotgun::Images.instructions(text), "RUN echo REVIEW_HIDDEN_INSTRUCTION"
    assert_equal 5, Shotgun::Images.instructions(text).size
  end

  # A comment (or blank line) inside a continuation neither continues nor
  # ends the instruction: podman runs `RUN echo a b` here.
  def test_instructions_skip_comments_and_blanks_inside_a_continuation
    text = "RUN echo a \\\n   # mid comment \\\n\n  b\nUSER dev\n"
    assert_equal ["RUN echo a b", "USER dev"], Shotgun::Images.instructions(text)
  end

  # Podman continues on a backslash followed by trailing blanks, and still
  # runs an instruction whose last line continues into end-of-file.
  def test_instructions_follow_podman_on_trailing_blanks_and_a_final_continuation
    text = "RUN echo e \\  \n  f\nRUN echo z \\"
    assert_equal ["RUN echo e f", "RUN echo z"], Shotgun::Images.instructions(text)
  end

  # A `# escape=` parser directive changes the continuation marker: a
  # backslash is then literal, so the following line is its own instruction.
  def test_instructions_honor_the_escape_parser_directive
    text = "# escape=`\nFROM localhost/shotgun-agent:latest\nRUN echo a `\n  b\nRUN echo d \\\nRUN echo e\n"
    assert_equal ["FROM localhost/shotgun-agent:latest", "RUN echo a b", "RUN echo d \\", "RUN echo e"],
                 Shotgun::Images.instructions(text)
  end

  # Heredoc bodies are not instructions and their `#` lines are content, not
  # comments; the parser does not model them, so the prompt shows the whole
  # recipe verbatim rather than a list that drops part of it.
  def test_instructions_show_a_heredoc_recipe_verbatim
    text = "FROM localhost/shotgun-agent:latest\nCOPY <<EOF /etc/motd\n# not a comment\nhello\nEOF\nUSER dev\n"
    assert_equal ["FROM localhost/shotgun-agent:latest", "COPY <<EOF /etc/motd", "# not a comment",
                  "hello", "EOF", "USER dev"], Shotgun::Images.instructions(text)
  end

  # Effective-value contract: only the LAST USER/WORKDIR/ENTRYPOINT counts —
  # a comment mentioning one or an earlier overridden directive proves nothing.
  def test_contract_checks_effective_instructions_not_comments_or_earlier_stages
    # comment-only mentions don't satisfy the contract
    assert_contract_error("# WORKDIR /workspace\nUSER dev\nENTRYPOINT [\"#{Shotgun::Images::ENTRYPOINT}\"]\n", /no WORKDIR instruction/)
    # an earlier broken stage overridden by a correct one passes
    assert validates("USER app\nUSER dev\nWORKDIR /workspace\nENTRYPOINT [\"#{Shotgun::Images::ENTRYPOINT}\"]\n")
    # a later WORKDIR replaces an earlier one
    assert_contract_error("USER dev\nWORKDIR /workspace\nWORKDIR /srv\nENTRYPOINT [\"#{Shotgun::Images::ENTRYPOINT}\"]\n", /found: WORKDIR \/srv/)
  end

  def test_contract_accepts_the_uid_gid_forms_of_the_expectation
    assert validates("USER dev\nWORKDIR /workspace\nENTRYPOINT [\"#{Shotgun::Images::ENTRYPOINT}\"]\n")
    assert validates("USER 65535:65535\nWORKDIR /workspace\nENTRYPOINT [\"#{Shotgun::Images::ENTRYPOINT}\"]\n")
    assert validates("USER dev:dev\nWORKDIR /workspace\nENTRYPOINT [\"#{Shotgun::Images::ENTRYPOINT}\"]\n")
  end

  def test_contract_names_the_broken_expectation
    # wrong user, the canonical message shape
    assert_contract_error("FROM x\nUSER app\nWORKDIR /workspace\nENTRYPOINT [\"e\"]\n",
                          /sandbox\/Containerfile: must run as user 'dev' with uid\/gid 65535 \(found: USER app\)/)
    # wrong uid, same expectation named
    assert_contract_error("USER 65534\nWORKDIR /workspace\nENTRYPOINT [\"e\"]\n",
                          /must run as user 'dev' with uid\/gid 65535 \(found: USER 65534\)/)
    # wrong group
    assert_contract_error("USER dev:root\nWORKDIR /workspace\nENTRYPOINT [\"e\"]\n",
                          /must run as user 'dev' with uid\/gid 65535 \(found: USER dev:root\)/)
    # no USER at all
    assert_contract_error("WORKDIR /workspace\nENTRYPOINT [\"e\"]\n", /no USER instruction/)
    # missing workdir entirely
    assert_contract_error("USER dev\nENTRYPOINT [\"e\"]\n", /must set WORKDIR \/workspace \(found: no WORKDIR instruction\)/)
    # missing entrypoint entirely
    assert_contract_error("USER dev\nWORKDIR /workspace\n", /must declare ENTRYPOINT/)
    # a substitute entrypoint breaks the compose plumbing silently, so it must
    # be exactly the contract's
    assert_contract_error("USER dev\nWORKDIR /workspace\nENTRYPOINT [/bin/sh]\n",
                          /must declare ENTRYPOINT \["#{Regexp.escape(Shotgun::Images::ENTRYPOINT)}"\] in exec form \(found: ENTRYPOINT #{Regexp.escape("[/bin/sh]")}\)/)
    # shell form builds as /bin/sh -c and drops the launch command; extra
    # arguments change what the entrypoint runs
    ep = Shotgun::Images::ENTRYPOINT
    assert_contract_error("USER dev\nWORKDIR /workspace\nENTRYPOINT #{ep}\n", /in exec form \(found: ENTRYPOINT #{Regexp.escape(ep)}\)/)
    assert_contract_error("USER dev\nWORKDIR /workspace\nENTRYPOINT [\"#{ep}\", \"extra\"]\n", /in exec form/)
  end

  def test_contract_resolves_relative_workdirs_to_the_final_directory
    assert_contract_error("USER dev\nWORKDIR /srv\nWORKDIR workspace\nENTRYPOINT [\"e\"]\n",
                          /found: WORKDIR \/srv\/workspace/)
  end

  def test_contract_honors_backslash_continuations
    assert_contract_error("USER dev \\\n  65534\nWORKDIR /workspace\nENTRYPOINT [\"e\"]\n",
                          /found: USER dev\s+65534/)
  end

  # A FROM starts a new stage: only the final stage's values reach the image
  # that runs, so an earlier stage can neither satisfy nor break the contract
  # for the final one.
  def test_contract_resets_at_each_from
    assert validates("FROM a\nUSER app\nWORKDIR /srv\nFROM b\nUSER dev\nWORKDIR /workspace\nENTRYPOINT [\"#{Shotgun::Images::ENTRYPOINT}\"]\n")
    assert_contract_error("FROM a\nUSER dev\nWORKDIR /workspace\nENTRYPOINT [\"#{Shotgun::Images::ENTRYPOINT}\"]\nFROM b\nWORKDIR /workspace\nENTRYPOINT [\"#{Shotgun::Images::ENTRYPOINT}\"]\n",
                          /no USER instruction/)
    assert_contract_error("FROM a\nUSER dev\nWORKDIR /workspace\nENTRYPOINT [\"#{Shotgun::Images::ENTRYPOINT}\"]\nFROM b\nUSER dev\n",
                          /no WORKDIR instruction/)
  end

  # A heredoc body is content, not instructions: a `USER dev` (or WORKDIR,
  # ENTRYPOINT) line inside one must not satisfy the contract.
  def test_contract_ignores_directives_inside_a_heredoc_body
    ep = "ENTRYPOINT [\"#{Shotgun::Images::ENTRYPOINT}\"]"
    assert_contract_error("FROM a\nRUN <<EOF\nUSER dev\nEOF\nWORKDIR /workspace\n#{ep}\n", /no USER instruction/)
    assert_contract_error("FROM a\nUSER dev\nCOPY <<'END' /etc/motd\nWORKDIR /workspace\n#{ep}\nEND\n",
                          /no WORKDIR instruction/)
    # <<- lets the terminator be tab-indented; the quoted form names the same word
    assert_contract_error("FROM a\nUSER dev\nWORKDIR /workspace\nRUN <<-\"EOF\"\n\t#{ep}\n\tEOF\n",
                          /must declare ENTRYPOINT/)
    # a body line that only looks like a later terminator does not end it early
    assert_contract_error("FROM a\nRUN <<EOF\n  EOF\nUSER dev\nEOF\nWORKDIR /workspace\n#{ep}\n", /no USER instruction/)
  end

  # Directives after the terminator count again, comments in a body are
  # content, and several heredocs on one instruction are consumed in order.
  def test_contract_resumes_after_each_heredoc_terminator
    ep = "ENTRYPOINT [\"#{Shotgun::Images::ENTRYPOINT}\"]"
    assert validates("FROM a\nRUN <<EOF\n# not a comment \\\nUSER root\nEOF\nUSER dev\nWORKDIR /workspace\n#{ep}\n")
    assert validates("FROM a\nRUN <<ONE bash && <<TWO sh\nUSER root\nONE\nWORKDIR /srv\nTWO\n" \
                     "USER dev\nWORKDIR /workspace\n#{ep}\n")
    assert_contract_error("FROM a\nUSER dev\nWORKDIR /workspace\n#{ep}\nRUN <<ONE cat && <<TWO cat\nx\nONE\n" \
                          "y\nTWO\nUSER root\n", /found: USER root/)
  end

  # Only RUN/COPY/ADD take heredocs, and an opener glued to other text is not
  # one: the lines after it are real instructions.
  def test_contract_treats_non_heredoc_double_angles_as_text
    ep = "ENTRYPOINT [\"#{Shotgun::Images::ENTRYPOINT}\"]"
    assert_contract_error("FROM a\nUSER dev\nRUN echo \"<<EOF\"\nUSER root\nWORKDIR /workspace\n#{ep}\n",
                          /found: USER root/)
    assert_contract_error("FROM a\nUSER dev\nLABEL note=<<EOF\nUSER root\nWORKDIR /workspace\n#{ep}\n",
                          /found: USER root/)
  end

  # An unterminated heredoc hides everything after it, which fails closed.
  def test_contract_fails_closed_on_an_unterminated_heredoc
    assert_contract_error("FROM a\nRUN <<EOF\nUSER dev\nWORKDIR /workspace\nENTRYPOINT [\"#{Shotgun::Images::ENTRYPOINT}\"]\n",
                          /no USER instruction/)
  end

  private

  # @return [Boolean] true when the text passes the contract
  def validates(text)
    Shotgun::Images.validate_contract(text, path: "sandbox/Containerfile")
    true
  end

  # @param text [String]  @param expectation [Regexp] the error must match
  def assert_contract_error(text, expectation)
    error = assert_raises(Shotgun::Error) { Shotgun::Images.validate_contract(text, path: "sandbox/Containerfile") }
    assert_match(expectation, error.message)
  end
end
