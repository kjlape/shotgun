require_relative "../test_helper"
require "open3"
require "fileutils"
require "json"
require "shellwords"
require "tmpdir"
require "pty"
require "English"

module Shotgun
  # Containerfile builds through the CLI. The dry run (SHOTGUN_NO_LAUNCH)
  # stays side-effect-free — contract checked, tag derived, approval checks
  # retained — while the real build waits behind the approval gate. Podman is
  # replaced by a PATH shim that logs every invocation, so the tests can
  # prove exactly which podman calls a run made: a declined, terminal-less or
  # changed-bytes run must never reach `podman build`, and a built tag is
  # never pulled or re-probed.
  class CliContainerfileTest < Minitest::Test
    FIXTURE = File.expand_path("../fixtures/containerfile-repo", __dir__)
    # Beyond logging, the shim answers what build's verification asks: the
    # build writes its --iidfile, `image inspect` reports contract metadata,
    # and the probe run (the one with --network=none) reports uid/gid
    # $SHIM_UID (default 65535), user dev and an executable entrypoint.
    IMAGE_ID = "sha256:#{"0" * 64}"
    SHIM = <<~SH
      #!/bin/sh
      echo "$*" >> "$PODMAN_LOG"
      case "$1" in
        build)
          while [ $# -gt 0 ]; do
            if [ "$1" = --iidfile ]; then printf '%s' '#{IMAGE_ID}' > "$2"; fi
            shift
          done ;;
        image)
          printf '%s' '[{"Config":{"User":"dev","WorkingDir":"/workspace","Entrypoint":["#{Shotgun::Images::ENTRYPOINT}"]}}]' ;;
        run)
          case "$*" in
            *--network=none*) printf '%s\n' "${SHIM_UID:-65535}" "${SHIM_UID:-65535}" dev executable ;;
          esac ;;
      esac
      exit 0
    SH

    def setup
      @tmp = File.realpath(Dir.mktmpdir)
      @home = File.join(@tmp, "home")
      @repo = File.join(@tmp, "repo")
      @shim = File.join(@tmp, "bin")
      @log = File.join(@tmp, "podman.log")
      FileUtils.mkdir_p([@home, @repo, @shim])
      File.write(File.join(@shim, "podman"), SHIM)
      File.chmod(0o755, File.join(@shim, "podman"))
      @recipe = "FROM docker.io/library/alpine:3.24\nUSER dev\nWORKDIR /workspace\n" \
                "ENTRYPOINT [\"#{Shotgun::Images::ENTRYPOINT}\"]\n"
      FileUtils.mkdir_p(File.join(@repo, "sandbox"))
      File.write(File.join(@repo, "sandbox", "Containerfile"), @recipe)
      File.write(File.join(@repo, ".pi-sandbox"), "containerfile = \"sandbox/Containerfile\"\n")
    end

    def teardown
      FileUtils.rm_rf(@tmp)
    end

    def test_dry_run_prints_the_built_from_summary_and_argv_without_building
      approve_in_store(File.read(File.join(FIXTURE, "sandbox", "Containerfile")), repo: FIXTURE)
      out, err, status = Open3.capture3(dry_env, exe, "run", FIXTURE)
      assert_equal 0, status.exitstatus, err
      assert_match(/detected profile: repo\nbackend: podman \(rootless\)\nimage: localhost\/shotgun-.+:repo \(built from sandbox\/Containerfile\)/, out)
      assert_match(/would run: .*localhost\/shotgun-.+:repo$/, err)
      assert_empty podman_calls, "the dry run derives the tag without podman"
    end

    # approval checks are retained in the dry run: an unapproved build grant
    # refuses, exactly like on the real path
    def test_dry_run_refuses_an_unapproved_containerfile_without_a_terminal
      out, err, status = Open3.capture3(dry_env, exe, "run", @repo)
      assert_equal 2, status.exitstatus
      assert_empty out
      assert_match(/^shotgun: .*asks for more than the detected default/, err)
      assert_match(/build sandbox image from: sandbox\/Containerfile \(4 instructions\)/, err)
      assert_match(/^shotgun: not launching/, err)
      refute_match(/would run/, err)
      assert_empty podman_calls, "no podman side effect may follow the refusal"
    end

    def test_dry_run_reports_a_contract_break_instead_of_a_plan
      Dir.mktmpdir do |tmp|
        repo = File.join(tmp, "repo")
        FileUtils.mkdir_p(File.join(repo, "sandbox"))
        File.write(File.join(repo, ".pi-sandbox"), "containerfile = \"sandbox/Containerfile\"\n")
        File.write(File.join(repo, "sandbox", "Containerfile"), "USER app\nWORKDIR /workspace\nENTRYPOINT [\"e\"]\n")

        out, err, status = Open3.capture3(dry_env, exe, "run", repo)
        assert_equal 2, status.exitstatus
        assert_empty out
        assert_match(/must run as user 'dev' with uid\/gid 65535 \(found: USER app\)/, err)
      end
    end

    # The real path on a PTY: the prompt shows the instruction list, a yes
    # saves the exact bytes and builds — exactly one podman build, no pull.
    def test_first_run_prompts_builds_once_and_never_pulls
      out, status = pty_run("y\n")
      assert_equal 0, status.exitstatus, out
      assert_match(/build sandbox image from: sandbox\/Containerfile \(4 instructions\)/, out)
      assert_match(/approve and remember for this repo\? \[y\/N\]/, out)
      record = JSON.parse(File.read(store))
      assert_equal({"path" => "sandbox/Containerfile",
                    "digest" => Shotgun::Images.digest(@recipe),
                    "text" => @recipe}, record[File.realpath(@repo)]["containerfile"])
      assert_equal 1, podman_builds
      assert podman_calls.any? { |argv| argv.start_with?("run ") }, "the launch follows the build"
      assert_empty podman_calls.grep(/\Apull/), "a built tag is never pulled"
      assert_empty podman_calls.grep(/image exists/), "a built tag is never probed for a pull"
    end

    # REVIEW.md finding 1: a comment ending in a backslash must not hide the
    # RUN podman executes after it from the first-approval prompt.
    def test_first_approval_prompt_lists_a_run_hidden_behind_a_continued_comment
      File.write(File.join(@repo, "sandbox", "Containerfile"),
                 @recipe.sub("USER dev\n", "# merely a comment \\\nRUN echo REVIEW_HIDDEN_INSTRUCTION\nUSER dev\n"))

      out, status = pty_run("n\n")
      assert_equal 2, status.exitstatus, out
      assert_match(/build sandbox image from: sandbox\/Containerfile \(5 instructions\)/, out)
      assert_match(/^\s*RUN echo REVIEW_HIDDEN_INSTRUCTION$/, out)
      assert_equal 0, podman_builds, "a declined grant must not build"
    end

    def test_second_unchanged_run_is_silent_and_still_builds
      pty_run("y\n")
      builds_before = podman_builds

      _out, err, status = Open3.capture3(real_env, exe, "run", @repo)
      assert_equal 0, status.exitstatus, err
      refute_match(/approve and remember/, err)
      refute_match(/build sandbox image from/, err)
      assert_equal builds_before + 1, podman_builds, "the unchanged run still builds"
    end

    def test_edited_containerfile_reprompts_with_the_change_and_a_decline_builds_nothing
      pty_run("y\n")
      builds_before = podman_builds
      File.write(File.join(@repo, "sandbox", "Containerfile"), @recipe + "RUN apk add chromium\n")

      out, status = pty_run("n\n")
      assert_equal 2, status.exitstatus, out
      assert_match(/build sandbox image from: sandbox\/Containerfile changed since approval:/, out)
      assert_match(/\+ RUN apk add chromium/, out)
      assert_equal builds_before, podman_builds, "a declined change must not build"

      # the changed prompt shows without a terminal, too — and still no build
      _out, err, status = Open3.capture3(real_env, exe, "run", @repo)
      assert_equal 2, status.exitstatus
      assert_match(/\+ RUN apk add chromium/, err)
      assert_equal builds_before, podman_builds
    end

    # REVIEW.md finding 2: an added LABEL must not be the only line shown
    # when the same edit also swaps two RUN instructions.
    def test_reapproval_prompt_shows_a_moved_run_next_to_an_addition
      approved = @recipe.sub("USER dev\n", "RUN touch /tmp/marker\nRUN rm /tmp/marker\nUSER dev\n")
      approve_in_store(approved)
      File.write(File.join(@repo, "sandbox", "Containerfile"),
                 @recipe.sub("USER dev\n", "RUN rm /tmp/marker\nRUN touch /tmp/marker\nLABEL extra=added\nUSER dev\n"))

      out, status = pty_run("n\n")
      assert_equal 2, status.exitstatus, out
      prompt = out.gsub("\r", "")[/changed since approval:\n(.*?)\n  profile:/m, 1]
      assert prompt, out
      assert_equal ["    FROM docker.io/library/alpine:3.24",
                    "  - RUN touch /tmp/marker",
                    "    RUN rm /tmp/marker",
                    "  + RUN touch /tmp/marker",
                    "  + LABEL extra=added",
                    "    USER dev",
                    "    WORKDIR /workspace",
                    "    ENTRYPOINT [\"#{Shotgun::Images::ENTRYPOINT}\"]"], prompt.lines(chomp: true)
      assert_equal 0, podman_builds, "a declined change must not build"
    end

    def test_changed_bytes_without_a_terminal_never_build
      approve_in_store(@recipe)
      File.write(File.join(@repo, "sandbox", "Containerfile"), @recipe + "RUN apk add chromium\n")

      _out, err, status = Open3.capture3(real_env, exe, "run", @repo)
      assert_equal 2, status.exitstatus
      assert_match(/no terminal/, err)
      assert_equal 0, podman_builds, "no build after changed bytes"
    end

    # The launch runs the image ID the verification checked, never the
    # mutable per-repo tag (the dry run, which builds nothing, still names
    # the tag).
    def test_launch_runs_the_verified_image_id_not_the_tag
      approve_in_store(@recipe)
      _out, err, status = Open3.capture3(real_env, exe, "run", @repo, "--", "echo", "hi")
      assert_equal 0, status.exitstatus, err
      runs = podman_calls.grep(/\Arun /)
      probe, launch = runs.partition { |argv| argv.include?("--network=none") }
      assert_equal 1, probe.size, podman_calls.inspect
      assert_equal 1, launch.size, podman_calls.inspect
      assert_match(/ #{IMAGE_ID} echo hi\z/, launch.first)
      refute_match(/localhost\/shotgun-.+:repo/, launch.first, "the launch must not run the mutable tag")
      assert_operator podman_calls.index(probe.first), :<, podman_calls.index(launch.first), "verified before launch"
    end

    # A recipe that passes the text preflight but builds an image whose user
    # has the wrong uid is refused after the build, before any launch.
    def test_a_built_image_breaking_the_contract_never_launches
      approve_in_store(@recipe)
      _out, err, status = Open3.capture3(real_env.merge("SHIM_UID" => "1000"), exe, "run", @repo, "--", "echo", "hi")
      assert_equal 3, status.exitstatus
      assert_match(%r{^shotgun: sandbox/Containerfile: built image's user must have uid/gid 65535 \(found: uid 1000, gid 1000\)$}, err)
      assert_equal 1, podman_builds
      assert_empty podman_calls.grep(/\Arun /).reject { |argv| argv.include?("--network=none") }, "no launch after a failed verification"
    end

    private

    # Seeds the approval store the way a prior "yes" would have: the exact
    # bytes with their digest, keyed by the repo's real path.
    def approve_in_store(text, repo: @repo)
      record = {File.realpath(repo) => {"profile" => "repo", "paths" => [],
                                        "containerfile" => {"path" => "sandbox/Containerfile",
                                                            "digest" => Shotgun::Images.digest(text),
                                                            "text" => text}}}
      FileUtils.mkdir_p(File.dirname(store))
      File.write(store, JSON.generate(record))
    end

    def store
      File.join(@home, ".config", "shotgun", "approvals.json")
    end

    # @return [Array<String>] one entry per podman invocation, args joined
    def podman_calls
      File.exist?(@log) ? File.readlines(@log).map(&:chomp) : []
    end

    def podman_builds
      podman_calls.count { |argv| argv.start_with?("build ") }
    end

    def dry_env
      {"SHOTGUN_NO_LAUNCH" => "1", "HOME" => @home,
       "PATH" => "#{@shim}:#{ENV.fetch("PATH")}", "PODMAN_LOG" => @log}
    end

    def real_env
      {"HOME" => @home, "PATH" => "#{@shim}:#{ENV.fetch("PATH")}", "PODMAN_LOG" => @log}
    end

    # A real pty, so Approval.check sees input.tty? and asks; the answer is
    # typed ahead. Stdout and stderr are both the pty, and the pty echoes the
    # typed input, so callers match with regexes. The child's exit status
    # comes from reaping it here (PTY.spawn does not wait in block form).
    # (PTY.spawn takes no env hash here, hence the sh -c wrapper.)
    def pty_run(answer)
      command = "cd #{Shellwords.escape(@repo)} && HOME=#{Shellwords.escape(@home)} " \
                "PATH=#{Shellwords.escape("#{@shim}:#{ENV.fetch('PATH')}")} " \
                "PODMAN_LOG=#{Shellwords.escape(@log)} " \
                "exec #{Shellwords.escape(exe)} run #{Shellwords.escape(@repo)}"
      out = +""
      PTY.spawn("/bin/sh", "-c", command) do |r, w, pid|
        w.write(answer)
        w.close
        begin
          loop { out << r.readpartial(4096) }
        rescue Errno::EIO, EOFError
          nil
        end
        @pty_status = Process.waitpid2(pid)[1]
      end
      [out.gsub("\r\n", "\n"), @pty_status]
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
