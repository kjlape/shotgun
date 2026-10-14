require_relative "../test_helper"
require "digest"
require "json"
require "fileutils"
require "tmpdir"

class Shotgun::ImagesTest < Minitest::Test
  IMAGE = "quay.io/me/rust-dev:latest"
  MISSING = "localhost/foo:1"

  FIXTURES = File.expand_path("../fixtures", __dir__)

  def test_nil_and_empty_image_are_noops_returning_nil
    calls = []
    runner = ->(argv) { calls << argv; [0, ""] }
    assert_nil Shotgun::Images.ensure_pulled(nil, runner: runner)
    assert_nil Shotgun::Images.ensure_pulled("", runner: runner)
    assert_empty calls
  end

  def test_existing_image_needs_no_pull
    calls = []
    runner = ->(argv) { calls << argv; [0, ""] }
    assert_equal IMAGE, Shotgun::Images.ensure_pulled(IMAGE, runner: runner)
    assert_equal [["podman", "image", "exists", IMAGE]], calls
  end

  def test_missing_image_is_pulled_exactly_once
    calls = []
    runner = ->(argv) { calls << argv; argv[1] == "image" ? [1, ""] : [0, ""] }
    assert_equal MISSING, Shotgun::Images.ensure_pulled(MISSING, runner: runner)
    assert_equal [
      ["podman", "image", "exists", MISSING],
      ["podman", "pull", MISSING]
    ], calls
  end

  def test_pull_failure_raises_descriptive_error
    runner = ->(_argv) { [1, "unauthorized: access to the requested resource is not authorized"] }
    error = assert_raises(Shotgun::Error) { Shotgun::Images.ensure_pulled(IMAGE, runner: runner) }
    assert_match(/failed to pull image #{Regexp.escape(IMAGE)}/, error.message)
    assert_match(/unauthorized/, error.message)
  end

  def test_default_shell_runner_uses_podman
    skip "podman not installed" unless system("podman", "--version", out: File::NULL, err: File::NULL)
    assert_equal Shotgun::Launch::DEFAULT_IMAGE, Shotgun::Images.ensure_pulled(Shotgun::Launch::DEFAULT_IMAGE)
  end

  # --- per-repo containerfile builds ---------------------------------------

  def test_repo_image_is_stable_for_a_repo_and_differs_across_repos
    a = File.join(FIXTURES, "plain-repo")
    b = File.join(FIXTURES, "image-repo")
    assert_equal Shotgun::Images.repo_image(a), Shotgun::Images.repo_image(a)
    refute_equal Shotgun::Images.repo_image(a), Shotgun::Images.repo_image(b)
    assert_match(/\Alocalhost\/shotgun-.+:repo\z/, Shotgun::Images.repo_image(a))
  end

  # Podman builds from a private copy of the approved bytes, never from the
  # writable original: -f points at a 0600 tempfile outside the repo, its
  # content is the exact validated text, the context stays the repo root, and
  # the copy is gone when build returns.
  def test_build_feeds_podman_a_private_copy_of_the_approved_bytes
    Dir.mktmpdir do |tmp|
      repo = File.join(File.realpath(tmp), "repo")
      FileUtils.mkdir_p(File.join(repo, "sandbox"))
      original = File.join(repo, "sandbox", "Containerfile")
      File.write(original, contract_recipe)
      calls = []
      reads = []
      modes = []
      podman = fake_podman
      runner = ->(argv) {
        if argv[1] == "build"
          calls << argv
          reads << File.read(argv[5])
          modes << File.stat(argv[5]).mode
        end
        podman.(argv)
      }

      id = Shotgun::Images.build(repo, "sandbox/Containerfile", approved: approved(contract_recipe), runner: runner)

      assert_equal IMAGE_ID, id
      tag = Shotgun::Images.repo_image(repo)
      argv = calls.fetch(0)
      assert_equal ["podman", "build", "-t", tag, "-f", argv[5], "--iidfile", argv[7], repo], argv
      refute File.exist?(argv[7]), "the iidfile is removed after the build"
      refute_equal original, argv[5], "podman must never see the writable original path"
      refute argv[5].start_with?(File.realpath(repo) + File::SEPARATOR), "the private copy lives outside the repo"
      assert_equal contract_recipe, reads.fetch(0), "podman reads the exact approved bytes"
      assert_equal 0o600, modes.fetch(0) & 0o777, "the private copy is owner-only"
      refute File.exist?(argv[5]), "the private copy is removed after the build"
      assert_equal contract_recipe, File.read(original), "the original is left in place for the next run's recheck"
    end
  end

  # The approval race, made deterministic: the runner (standing in for podman)
  # rewrites the writable original between build's digest check and its own
  # read of the -f path — podman still builds the approved bytes. The edit
  # stays behind for the next run's recheck to catch and re-prompt.
  def test_build_reads_the_approved_bytes_even_when_the_original_changes_under_podman
    with_containerfile(contract_recipe) do |repo, rel|
      original = File.join(repo, "sandbox", "Containerfile")
      read_by_podman = nil
      podman = fake_podman
      runner = ->(argv) {
        if argv[1] == "build"
          File.write(original, "USER 0\nWORKDIR /workspace\nWORKDIR /workspace\nENTRYPOINT [\"#{Shotgun::Images::ENTRYPOINT}\"]\n")
          read_by_podman = File.read(argv[5])
        end
        podman.(argv)
      }

      Shotgun::Images.build(repo, rel, approved: approved(contract_recipe), runner: runner)
      assert_equal contract_recipe, read_by_podman, "podman builds the bytes the approval covered"
      refute_equal contract_recipe, File.read(original), "the racy edit stays for the next run's recheck to catch"
    end
  end

  def test_build_failure_raises_with_podmans_stderr
    with_containerfile(contract_recipe) do |repo, rel|
      paths = []
      runner = ->(argv) { paths << argv[5]; [1, "layer 2/2: something went wrong"] }
      error = assert_raises(Shotgun::Error) { Shotgun::Images.build(repo, rel, approved: approved(contract_recipe), runner: runner) }
      assert_match(/failed to build #{Regexp.escape(rel)}/, error.message)
      assert_match(/something went wrong/, error.message)
      assert paths.all? { |path| !File.exist?(path) }, "a failed build removes its private copy too"
    end
  end

  def test_build_raises_when_the_containerfile_does_not_exist
    Dir.mktmpdir do |tmp|
      repo = File.join(File.realpath(tmp), "repo")
      FileUtils.mkdir_p(repo)
      error = assert_raises(Shotgun::Error) do
        Shotgun::Images.build(repo, "sandbox/Containerfile", approved: approved(contract_recipe), runner: ->(_) { [0, ""] })
      end
      assert_match(/sandbox\/Containerfile: containerfile not found/, error.message)
    end
  end

  def test_build_rejects_paths_that_leave_the_repo
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      repo = File.join(tmp, "repo")
      FileUtils.mkdir_p(File.join(repo, "sandbox"))
      File.write(File.join(tmp, "outside"), contract_recipe)
      File.symlink(File.join(tmp, "outside"), File.join(repo, "sandbox", "Containerfile"))

      ["/etc/passwd", "../outside", "sandbox/Containerfile"].each do |rel|
        error = assert_raises(Shotgun::Error, rel) { Shotgun::Images.build(repo, rel, approved: approved(contract_recipe), runner: ->(_) { [0, ""] }) }
        assert_match(/containerfile must live inside the repo/, error.message, rel)
      end
    end
  end

  # --- built-image verification ---------------------------------------------

  # After the build, the image is checked by its immutable ID — never the
  # mutable tag — first by metadata, then by a probe container that gets
  # strictly less than any launch: no mounts, no network, no capabilities.
  def test_build_verifies_the_built_image_id_and_returns_it
    with_containerfile(contract_recipe) do |repo, rel|
      calls = []
      podman = fake_podman
      id = Shotgun::Images.build(repo, rel, approved: approved(contract_recipe),
                                            runner: ->(argv) { calls << argv; podman.(argv) })
      assert_equal IMAGE_ID, id
      assert_equal %w[build image run], calls.map { |argv| argv[1] }
      assert_equal ["podman", "image", "inspect", "--format", "json", IMAGE_ID], calls[1]
      probe = calls[2]
      assert_equal IMAGE_ID, probe[probe.index("--entrypoint=/bin/sh") + 1], "the probe runs the ID right after its flags"
      refute_includes probe, Shotgun::Images.repo_image(repo), "never the mutable tag"
      %w[--rm --pull=never --network=none --cap-drop=all --security-opt=no-new-privileges --read-only].each do |flag|
        assert_includes probe, flag
      end
      assert probe.any? { |a| a.start_with?("--timeout=") }, "the probe is time-limited"
      refute probe.any? { |a| a == "-v" || a.start_with?("--volume", "--mount", "--device", "--privileged", "--cap-add") },
             "the probe gets no host mounts, devices or capabilities: #{probe.inspect}"
    end
  end

  def test_build_fails_closed_without_an_image_id
    with_containerfile(contract_recipe) do |repo, rel|
      error = assert_raises(Shotgun::Error) do
        Shotgun::Images.build(repo, rel, approved: approved(contract_recipe), runner: fake_podman(iid: ""))
      end
      assert_match(/failed to build #{Regexp.escape(rel)}: podman reported no image ID/, error.message)
    end
  end

  def test_verify_names_a_wrong_image_user
    assert_verify_error(/built image must run as user 'dev' with uid\/gid 65535 \(found: user app\)/,
                        config: {"User" => "app"})
    assert_verify_error(/built image must run as user 'dev' .*\(found: no user \(root\)\)/, config: {"User" => ""})
    assert verifies(config: {"User" => "65535:65535"})
  end

  def test_verify_names_a_wrong_working_directory
    assert_verify_error(/built image must have working directory \/workspace \(found: \/srv\)/,
                        config: {"WorkingDir" => "/srv"})
  end

  # Exactly [ENTRYPOINT]: a shell-form ENTRYPOINT passes the text preflight
  # but builds as /bin/sh -c …, which swallows the launch command.
  def test_verify_names_a_wrong_entrypoint
    ep = Shotgun::Images::ENTRYPOINT
    assert_verify_error(/built image must have entrypoint \["#{Regexp.escape(ep)}"\] in exec form \(found: \["\/bin\/sh","-c","#{Regexp.escape(ep)}"\]\)/,
                        config: {"Entrypoint" => ["/bin/sh", "-c", ep]})
    assert_verify_error(/in exec form \(found: \["#{Regexp.escape(ep)}","extra"\]\)/, config: {"Entrypoint" => [ep, "extra"]})
    assert_verify_error(/in exec form \(found: none\)/, config: {"Entrypoint" => nil})
  end

  # Declarations can pass while the user database disagrees: the probe's
  # answers are what count.
  def test_verify_names_a_wrong_uid_or_gid
    assert_verify_error(/built image's user must have uid\/gid 65535 \(found: uid 1000, gid 1000\)/,
                        probe: "1000\n1000\ndev\nexecutable\n")
    assert_verify_error(/\(found: uid 65535, gid 0\)/, probe: "65535\n0\ndev\nexecutable\n")
  end

  def test_verify_names_a_wrong_user_database_entry
    assert_verify_error(/built image's uid 65535 must be named 'dev' in its user database \(found: app\)/,
                        probe: "65535\n65535\napp\nexecutable\n")
    assert_verify_error(/\(found: no entry\)/, probe: "65535\n65535\n\nexecutable\n")
  end

  def test_verify_names_a_missing_or_non_executable_entrypoint
    assert_verify_error(/built image's entrypoint #{Regexp.escape(Shotgun::Images::ENTRYPOINT)} is missing or not executable by 'dev'/,
                        probe: "65535\n65535\ndev\nmissing\n")
  end

  # No shell or no id in the image: nothing could be checked, so refuse.
  def test_verify_fails_closed_when_the_probe_cannot_run
    assert_verify_error(/could not verify the built image's user and entrypoint .*executable file `\/bin\/sh` not found/,
                        probe_status: 127, probe: "", probe_err: "crun: executable file `/bin/sh` not found")
    assert_verify_error(/could not verify/, probe: "\n\ndev\nexecutable\n")
    assert_verify_error(/could not verify .*exit 1/, probe_status: 1, probe: "")
  end

  def test_verify_fails_closed_when_the_image_cannot_be_inspected
    runner = ->(argv) { argv[1] == "image" ? [125, "no such image", ""] : [0, "", ""] }
    error = assert_raises(Shotgun::Error) { Shotgun::Images.verify(IMAGE_ID, path: "sandbox/Containerfile", runner: runner) }
    assert_match(/could not inspect the built image #{IMAGE_ID}: no such image/, error.message)
    runner = ->(_argv) { [0, "", "[]"] }
    error = assert_raises(Shotgun::Error) { Shotgun::Images.verify(IMAGE_ID, path: "sandbox/Containerfile", runner: runner) }
    assert_match(/could not read the built image's metadata/, error.message)
  end

  # --- approval snapshot: exact bytes, digest, prompt and diff ---------------

  def test_digest_is_the_stable_sha256_of_the_exact_bytes
    assert_equal Digest::SHA256.hexdigest(contract_recipe), Shotgun::Images.digest(contract_recipe)
    assert_equal Shotgun::Images.digest(contract_recipe), Shotgun::Images.digest(contract_recipe)
    # a single byte change is a different digest — that's the whole re-prompt
    refute_equal Shotgun::Images.digest(contract_recipe), Shotgun::Images.digest("#{contract_recipe} ")
    assert_match(/\A[0-9a-f]{64}\z/, Shotgun::Images.digest("x"))
  end

  def test_snapshot_hashes_and_contract_checks_the_exact_bytes
    with_containerfile(contract_recipe) do |repo, rel|
      assert_equal({path: rel, digest: Shotgun::Images.digest(contract_recipe), text: contract_recipe},
                   Shotgun::Images.snapshot(repo, rel))
    end
  end

  def test_snapshot_refuses_a_contract_break
    with_containerfile("USER app\nWORKDIR /workspace\nENTRYPOINT [\"e\"]\n") do |repo, rel|
      error = assert_raises(Shotgun::Error) { Shotgun::Images.snapshot(repo, rel) }
      assert_match(/must run as user 'dev'/, error.message)
    end
  end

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

  def test_changes_reports_added_and_removed_instruction_lines
    old = "FROM alpine\nUSER dev\nWORKDIR /workspace\nENTRYPOINT [\"e\"]\n"
    appended = old.sub("USER dev", "RUN apk add chromium\nUSER dev")
    context = ["  USER dev", "  WORKDIR /workspace", "  ENTRYPOINT [\"e\"]"]
    assert_equal ["  FROM alpine", "+ RUN apk add chromium", *context], Shotgun::Images.changes(old, appended)
    assert_equal ["  FROM alpine", "- RUN apk add chromium", *context], Shotgun::Images.changes(appended, old)
    # a rewritten line shows both sides, new first
    assert_equal ["  FROM alpine", "+ USER 65535", "- USER dev", "  WORKDIR /workspace", "  ENTRYPOINT [\"e\"]"],
                 Shotgun::Images.changes(old, old.gsub("USER dev", "USER 65535"))
    assert_empty Shotgun::Images.changes(old, old)
  end

  # A pure reorder — same lines, different order — is a behavior change (RUN
  # order matters), so it must never read as no change: the moved line shows
  # as removed from its old place and added at its new one, with the
  # unchanged lines as context so its new position is visible.
  def test_changes_reports_a_reorder_instead_of_nothing
    old = "RUN echo one\nRUN echo two\nUSER dev\n"
    swapped = "RUN echo two\nRUN echo one\nUSER dev\n"
    assert_equal ["- RUN echo one", "  RUN echo two", "+ RUN echo one", "  USER dev"],
                 Shotgun::Images.changes(old, swapped)
  end

  # Bytes that differ only in line endings still change the digest, so the
  # report is never empty: with no line-level difference it shows both sides.
  def test_changes_never_reports_nothing_for_differing_bytes
    assert_equal ["+ USER dev", "- USER dev"], Shotgun::Images.changes("USER dev\n", "USER dev\r\n")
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
                 Shotgun::Images.changes(old, new)
  end

  def test_changes_shows_a_move_alongside_a_deletion
    old = "RUN echo one\nRUN echo two\nRUN echo three\n"
    new = "RUN echo two\nRUN echo one\n"
    assert_equal ["- RUN echo one", "  RUN echo two", "+ RUN echo one", "- RUN echo three"],
                 Shotgun::Images.changes(old, new)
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
                 Shotgun::Images.changes(old, new)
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
                 Shotgun::Images.changes(old, new)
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
                 Shotgun::Images.changes(old, "#{moved.join("\n")}\n")
  end

  # Windows that overlap or touch merge, and a one-line gap between them is
  # shown rather than replaced by a marker that saves nothing.
  def test_changes_merges_nearby_windows_and_shows_a_one_line_gap
    lines = (1..9).map { |n| "RUN echo #{n}" }
    old = "#{lines.join("\n")}\n"
    new = old.sub("RUN echo 1\n", "RUN echo one\n").sub("RUN echo 9\n", "RUN echo nine\n")
    assert_equal ["+ RUN echo one", "- RUN echo 1", *(2..8).map { |n| "  RUN echo #{n}" },
                  "+ RUN echo nine", "- RUN echo 9"],
                 Shotgun::Images.changes(old, new)
  end

  # --- build rechecks the approved bytes immediately before podman ----------

  def test_build_refuses_bytes_that_changed_since_approval
    with_containerfile(contract_recipe) do |repo, rel|
      # the snapshot was taken before the file was edited underneath it
      stale = approved("FROM alpine\nUSER dev\nWORKDIR /workspace\nENTRYPOINT [\"e\"]\n")
      calls = []
      runner = ->(argv) { calls << argv; [0, ""] }

      error = assert_raises(Shotgun::Error) { Shotgun::Images.build(repo, rel, approved: stale, runner: runner) }
      assert_match(/#{Regexp.escape(rel)}: containerfile changed since approval/, error.message)
      assert_empty calls, "podman must never see bytes the approval didn't cover"
    end
  end

  def test_build_refuses_a_snapshot_of_another_path
    with_containerfile(contract_recipe) do |repo, rel|
      approved = {path: "elsewhere/Containerfile", digest: Shotgun::Images.digest(contract_recipe)}
      error = assert_raises(Shotgun::Error) { Shotgun::Images.build(repo, rel, approved: approved, runner: ->(_) { [0, ""] }) }
      assert_match(/changed since approval/, error.message)
    end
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
    assert validates("USER dev:dev\nWORKDIR /workspace\nENTRYPOINT #{Shotgun::Images::ENTRYPOINT}\n")
  end

  def test_contract_names_the_broken_expectation
    # wrong user, the slice's canonical message shape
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
                          /must declare ENTRYPOINT #{Regexp.escape(Shotgun::Images::ENTRYPOINT)} \(found: ENTRYPOINT #{Regexp.escape("[/bin/sh]")}\)/)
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

  # --- shell hardening ------------------------------------------------------

  def test_shell_raises_when_the_program_is_missing
    error = assert_raises(Shotgun::Error) { Shotgun::Images.shell(["/nonexistent/shotgun-podman", "version"]) }
    assert_match(/could not run/, error.message)
  end

  def test_shell_never_treats_a_signal_as_success
    pid = Process.spawn("sleep", "30")
    Process.kill("TERM", pid)
    Process.wait(pid)
    killed = $?
    assert killed.termsig, "setup: expected a signaled status"

    Open3.stub(:capture3, ->(*) { ["", "boom", killed] }) do
      error = assert_raises(Shotgun::Error) { Shotgun::Images.shell(["podman", "build"]) }
      assert_match(/killed by signal/, error.message)
    end
  end

  private

  IMAGE_ID = "sha256:#{"ab" * 32}"
  GOOD_CONFIG = {"User" => "dev", "WorkingDir" => "/workspace",
                 "Entrypoint" => [Shotgun::Images::ENTRYPOINT]}.freeze

  # A podman stand-in for build + verify: `build` writes the iidfile,
  # `image inspect` answers the given Config overrides, the probe `run`
  # answers the given lines. Returns [status, stderr, stdout] like shell.
  def fake_podman(iid: IMAGE_ID, config: {}, probe: "65535\n65535\ndev\nexecutable\n",
                  probe_status: 0, probe_err: "")
    lambda do |argv|
      case argv[1]
      when "build"
        File.write(argv[argv.index("--iidfile") + 1], iid)
        [0, "", ""]
      when "image" then [0, "", JSON.generate([{"Config" => GOOD_CONFIG.merge(config)}])]
      when "run" then [probe_status, probe_err, probe]
      else flunk "unexpected podman call #{argv.inspect}"
      end
    end
  end

  # @return [Boolean] true when verify accepts the faked image
  def verifies(**fake)
    Shotgun::Images.verify(IMAGE_ID, path: "sandbox/Containerfile", runner: fake_podman(**fake))
    true
  end

  def assert_verify_error(expectation, **fake)
    error = assert_raises(Shotgun::Error) do
      Shotgun::Images.verify(IMAGE_ID, path: "sandbox/Containerfile", runner: fake_podman(**fake))
    end
    assert_match(/\Asandbox\/Containerfile: /, error.message)
    assert_match(expectation, error.message)
  end

  # A contract-passing recipe (unit builds never run podman, so it needs no
  # real base or companions).
  def contract_recipe
    <<~CONTAINERFILE
      FROM docker.io/library/alpine:3.24
      USER dev
      WORKDIR /workspace
      ENTRYPOINT ["#{Shotgun::Images::ENTRYPOINT}"]
    CONTAINERFILE
  end

  # Writes a containerfile at sandbox/Containerfile in a fresh repo and yields
  # the repo and rel path.
  def with_containerfile(text)
    Dir.mktmpdir do |tmp|
      repo = File.join(File.realpath(tmp), "repo")
      FileUtils.mkdir_p(File.join(repo, "sandbox"))
      File.write(File.join(repo, "sandbox", "Containerfile"), text)
      yield repo, "sandbox/Containerfile"
    end
  end

  # The approval snapshot build expects: the path as written plus the digest
  # of these exact bytes.
  def approved(text)
    {path: "sandbox/Containerfile", digest: Shotgun::Images.digest(text)}
  end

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
