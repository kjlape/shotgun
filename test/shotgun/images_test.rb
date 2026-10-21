require_relative "../test_helper"
require "digest"
require "json"
require "fileutils"
require "tmpdir"
require_relative "images_test_helper"

class Shotgun::ImagesTest < Minitest::Test
  include Shotgun::ImagesTestHelper

  IMAGE = "quay.io/me/rust-dev:latest"
  MISSING = "localhost/foo:1"

  FIXTURES = File.expand_path("../fixtures", __dir__)

  def test_nil_and_empty_image_are_noops_returning_nil
    calls = []
    runner = ->(argv) { calls << argv; result }
    assert_nil Shotgun::Images.ensure_pulled(nil, runner: runner)
    assert_nil Shotgun::Images.ensure_pulled("", runner: runner)
    assert_empty calls
  end

  def test_existing_image_needs_no_pull
    calls = []
    runner = ->(argv) { calls << argv; result }
    assert_equal IMAGE, Shotgun::Images.ensure_pulled(IMAGE, runner: runner)
    assert_equal [["podman", "image", "exists", IMAGE]], calls
  end

  def test_missing_image_is_pulled_exactly_once
    calls = []
    runner = ->(argv) { calls << argv; argv[1] == "image" ? result(1) : result }
    assert_equal MISSING, Shotgun::Images.ensure_pulled(MISSING, runner: runner)
    assert_equal [
      ["podman", "image", "exists", MISSING],
      ["podman", "pull", MISSING]
    ], calls
  end

  def test_pull_failure_raises_descriptive_error
    runner = ->(_argv) { result(1, err: "unauthorized: access to the requested resource is not authorized") }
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
      runner = ->(argv) { paths << argv[5]; result(1, err: "layer 2/2: something went wrong") }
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
        Shotgun::Images.build(repo, "sandbox/Containerfile", approved: approved(contract_recipe), runner: ->(_) { result })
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
        error = assert_raises(Shotgun::Error, rel) { Shotgun::Images.build(repo, rel, approved: approved(contract_recipe), runner: ->(_) { result }) }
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

  # --- build rechecks the approved bytes immediately before podman ----------

  def test_build_refuses_bytes_that_changed_since_approval
    with_containerfile(contract_recipe) do |repo, rel|
      # the snapshot was taken before the file was edited underneath it
      stale = approved("FROM alpine\nUSER dev\nWORKDIR /workspace\nENTRYPOINT [\"e\"]\n")
      calls = []
      runner = ->(argv) { calls << argv; result }

      error = assert_raises(Shotgun::Error) { Shotgun::Images.build(repo, rel, approved: stale, runner: runner) }
      assert_match(/#{Regexp.escape(rel)}: containerfile changed since approval/, error.message)
      assert_empty calls, "podman must never see bytes the approval didn't cover"
    end
  end

  def test_build_refuses_a_snapshot_of_another_path
    with_containerfile(contract_recipe) do |repo, rel|
      approved = {path: "elsewhere/Containerfile", digest: Shotgun::Images.digest(contract_recipe)}
      error = assert_raises(Shotgun::Error) { Shotgun::Images.build(repo, rel, approved: approved, runner: ->(_) { result }) }
      assert_match(/changed since approval/, error.message)
    end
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

  def test_shell_returns_status_out_and_err
    shell = Shotgun::Images.shell(["sh", "-c", "echo out; echo err >&2; exit 3"])
    assert_equal [3, "out\n", "err\n"], [shell.status, shell.out, shell.err]
  end

end
