require_relative "../test_helper"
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

  def test_build_invokes_the_runner_with_podman_build_and_returns_the_tag
    Dir.mktmpdir do |tmp|
      repo = File.join(File.realpath(tmp), "repo")
      FileUtils.mkdir_p(File.join(repo, "sandbox"))
      File.write(File.join(repo, "sandbox", "Containerfile"), contract_recipe)
      calls = []
      runner = ->(argv) { calls << argv; [0, ""] }

      tag = Shotgun::Images.build(repo, "sandbox/Containerfile", runner: runner)

      assert_equal Shotgun::Images.repo_image(repo), tag
      assert_equal [["podman", "build", "-t", tag, "-f",
                     File.join(repo, "sandbox", "Containerfile"), repo]], calls
    end
  end

  def test_build_failure_raises_with_podmans_stderr
    with_containerfile(contract_recipe) do |repo, rel|
      runner = ->(_argv) { [1, "layer 2/2: something went wrong"] }
      error = assert_raises(Shotgun::Error) { Shotgun::Images.build(repo, rel, runner: runner) }
      assert_match(/failed to build #{Regexp.escape(rel)}/, error.message)
      assert_match(/something went wrong/, error.message)
    end
  end

  def test_build_raises_when_the_containerfile_does_not_exist
    Dir.mktmpdir do |tmp|
      repo = File.join(File.realpath(tmp), "repo")
      FileUtils.mkdir_p(repo)
      error = assert_raises(Shotgun::Error) do
        Shotgun::Images.build(repo, "sandbox/Containerfile", runner: ->(_) { [0, ""] })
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
        error = assert_raises(Shotgun::Error, rel) { Shotgun::Images.build(repo, rel, runner: ->(_) { [0, ""] }) }
        assert_match(/containerfile must live inside the repo/, error.message, rel)
      end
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
