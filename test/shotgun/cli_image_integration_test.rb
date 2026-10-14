require_relative "../integration_helper"
require "open3"
require "fileutils"
require "json"
require "shellwords"
require "tmpdir"
require "pty"
require "English"

# The full sandbox-image-config matrix against real podman, through the real
# CLI: a named local image launches without a pull, and a scaffolded
# Containerfile goes approve → build → launch on the first run, silently
# rebuilds on the second, re-prompts with a + diff after an edit, and builds
# nothing when the change is declined. Podman is behind a logging wrapper
# that execs the real podman, so every call is real AND visible in the log
# (a "no pull" claim has to be provable, not assumed).
class Shotgun::CliImageIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  # The CLI runs under a temporary HOME (to isolate approvals), but the podman
  # it drives must still use the parent's image/volume store: otherwise the
  # prebuilt default image is invisible, builds land in a store under the
  # tmpdir, and teardown cleans the wrong store.
  def test_cli_podman_shares_the_parent_engine_store
    Dir.mktmpdir do |tmp|
      wrapper_env(tmp)
      parent, = Open3.capture2("podman", "info", "--format", "{{.Store.GraphRoot}}")
      child, = Open3.capture2(env, File.join(@shim, "podman"), "info", "--format", "{{.Store.GraphRoot}}")
      refute_empty parent.strip
      assert_equal parent.strip, child.strip
    end
  end

  def test_named_local_image_launches_without_pulling
    Dir.mktmpdir do |tmp|
      repo = sandbox_repo(File.join(File.realpath(tmp), "repo"))
      FileUtils.mkdir_p(repo)
      FileUtils.touch(File.join(repo, "Gemfile"))
      File.write(File.join(repo, ".pi-sandbox"), "image = \"#{Shotgun::Launch::DEFAULT_IMAGE}\"\n")
      wrapper_env(tmp)

      out, err, status = Open3.capture3(env, exe, "--yolo", repo, "--", "echo", "ok")
      assert_equal 0, status.exitstatus, err
      assert_match(/ok/, out)
      assert_match(/image: #{Regexp.escape(Shotgun::Launch::DEFAULT_IMAGE)}/, out)
      assert_empty podman_calls.grep(/\Apull/), "an already-present image must not be pulled"
    end
  end

  def test_scaffolded_containerfile_first_run_prompts_builds_and_runs_as_dev
    Dir.mktmpdir do |tmp|
      repo = sandbox_repo(File.join(File.realpath(tmp), "repo"))
      FileUtils.mkdir_p(repo)
      FileUtils.touch(File.join(repo, "Gemfile"))
      wrapper_env(tmp)

      out, err, status = Open3.capture3(env, exe, "scaffold", chdir: repo)
      assert_equal 0, status.exitstatus, err
      assert_match(/created sandbox\/Containerfile/, out)
      assert_match(/containerfile = "sandbox\/Containerfile"/, File.read(File.join(repo, ".pi-sandbox")))

      register_built_image(repo)
      out, status = pty_run(repo, "y\n", "--", "sh", "-c", "whoami && id -u")
      assert_equal 0, status.exitstatus, out
      assert_match(/build sandbox image from: sandbox\/Containerfile \(\d+ instructions\)/, out)
      assert_match(/approve and remember for this repo\? \[y\/N\]/, out)
      # whoami && id -u are the sandbox's last words: the real, built-image
      # proof the text-only contract check cannot give
      assert_includes out, "dev\n65535", out
      record = JSON.parse(File.read(store))
      assert_equal "sandbox/Containerfile", record[File.realpath(repo)]["containerfile"]["path"]
      assert_equal Shotgun::Images.digest(File.read(File.join(repo, "sandbox", "Containerfile"))),
                   record[File.realpath(repo)]["containerfile"]["digest"]
      assert_equal 1, podman_builds, out
      # the scaffold's built image passes the built-image verification (a
      # sealed probe run), and the launch runs the verified ID, not the tag
      probe, launch = podman_calls.grep(/\Arun /).partition { |argv| argv.include?("--network=none") }
      assert_equal 1, probe.size, podman_calls.inspect
      assert_equal 1, launch.size, podman_calls.inspect
      assert_match(/ sha256:\h{64} (-- )?sh -c /, launch.first)
      assert_empty podman_calls.grep(/\Apull/), "a built tag is never pulled"
    end
  end

  def test_second_unchanged_run_is_silent_and_still_builds
    Dir.mktmpdir do |tmp|
      repo = scaffolded(tmp)
      wrapper_env(tmp)

      pty_run(repo, "y\n", "--", "echo", "first")
      builds_before = podman_builds

      out, err, status = Open3.capture3(env, exe, "run", repo, "--", "echo", "second")
      assert_equal 0, status.exitstatus, out + err
      refute_match(/approve and remember/, out + err)
      refute_match(/changed since approval/, out + err)
      assert_match(/second/, out)
      assert_equal builds_before + 1, podman_builds, "the unchanged run still rebuilds (no caching policy)"
    end
  end

  def test_appended_instruction_reprompts_with_the_plus_line_and_rebuilds_on_approval
    Dir.mktmpdir do |tmp|
      repo = scaffolded(tmp)
      wrapper_env(tmp)

      pty_run(repo, "y\n", "--", "echo", "first")
      builds_before = podman_builds

      # a valid, harmless instruction: appends after the contract directives,
      # so the recipe still passes the text-only contract check
      File.open(File.join(repo, "sandbox", "Containerfile"), "a") { |f| f.write("RUN echo sandboxed-wiring-check\n") }

      out, status = pty_run(repo, "y\n", "--", "echo", "third")
      assert_equal 0, status.exitstatus, out
      assert_match(/build sandbox image from: sandbox\/Containerfile changed since approval:/, out)
      assert_match(/\+ RUN echo sandboxed-wiring-check/, out)
      assert_match(/third/, out)
      assert_equal builds_before + 1, podman_builds, out
    end
  end

  def test_declined_change_builds_nothing
    Dir.mktmpdir do |tmp|
      repo = scaffolded(tmp)
      wrapper_env(tmp)

      pty_run(repo, "y\n", "--", "echo", "first")
      builds_before = podman_builds

      File.open(File.join(repo, "sandbox", "Containerfile"), "a") { |f| f.write("RUN echo declined-change\n") }

      out, status = pty_run(repo, "n\n", "--", "echo", "never")
      assert_equal 2, status.exitstatus, out
      assert_match(/changed since approval:/, out)
      assert_match(/\+ RUN echo declined-change/, out)
      refute_match(/never/, out, "a declined change must not launch")
      assert_equal builds_before, podman_builds, "a declined change must not build"
    end
  end

  private

  # Wraps real podman in a logging shim so tests can count builds and pulls
  # while podman itself stays real (it is exec'd, never faked). The shim pins
  # podman's store to the parent's (podman_engine_env), so the temporary HOME
  # the CLI gets for approvals never moves podman onto a store in the tmpdir.
  def wrapper_env(tmp)
    podman = IO.popen(["sh", "-c", "command -v podman"], &:read).strip
    flunk "podman not found on PATH" if podman.empty?
    @shim = File.join(tmp, "bin")
    @log = File.join(tmp, "podman.log")
    FileUtils.mkdir_p(@shim)
    engine = podman_engine_env.map { |k, v| "#{k}=#{Shellwords.escape(v)}" }.join(" ")
    File.write(File.join(@shim, "podman"), <<~SH)
      #!/bin/sh
      echo "$*" >> "$PODMAN_LOG"
      export #{engine}
      exec #{podman} "$@"
    SH
    File.chmod(0o755, File.join(@shim, "podman"))
    @tmp = File.realpath(tmp)
    @home = File.join(@tmp, "home")
    FileUtils.mkdir_p(@home)
  end

  def env
    {"HOME" => @home, "PATH" => "#{@shim}:#{ENV.fetch('PATH')}", "PODMAN_LOG" => @log}
  end

  def store
    File.join(@home, ".config", "shotgun", "approvals.json")
  end

  # Scaffolds and pre-approves a repo with one first PTY run, so the test's
  # assertions start from the approved-unchanged state.
  def scaffolded(tmp)
    repo = sandbox_repo(File.join(File.realpath(tmp), "repo"))
    FileUtils.mkdir_p(repo)
    FileUtils.touch(File.join(repo, "Gemfile"))
    wrapper_env(tmp)
    register_built_image(repo)
    Open3.capture3(env, exe, "scaffold", chdir: repo)
    repo
  end

  # A real pty, so Approval.check sees input.tty? and asks; the answer is
  # typed ahead. Stdout and stderr are both the pty, and the pty echoes the
  # typed input, so callers match with regexes. The child's exit status comes
  # from reaping it here (PTY.spawn does not wait in block form).
  def pty_run(repo, answer, *command)
    rel_repo = File.realpath(repo)
    command = command.empty? ? [] : ["--"] + command
    cmdline = "cd #{Shellwords.escape(rel_repo)} && HOME=#{Shellwords.escape(@home)} " \
              "PATH=#{Shellwords.escape("#{@shim}:#{ENV.fetch('PATH')}")} " \
              "PODMAN_LOG=#{Shellwords.escape(@log)} " \
              "exec #{Shellwords.escape(exe)} run #{Shellwords.escape(rel_repo)} #{command.map { |a| Shellwords.escape(a) }.join(' ')}"
    out = +""
    PTY.spawn("/bin/sh", "-c", cmdline) do |r, w, pid|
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

  def podman_calls
    File.exist?(@log) ? File.readlines(@log).map(&:chomp) : []
  end

  def podman_builds
    podman_calls.count { |argv| argv.start_with?("build ") }
  end

  # Only the per-repo tags the tests build are removed — never the default
  # image, which the named-image test runs by name. Callers register a repo
  # before its first build, so a build or assertion that fails midway still
  # leaves nothing behind (rmi -f of a tag that was never built is a no-op).
  def register_built_image(repo)
    @sandbox_images ||= []
    @sandbox_images << Shotgun::Images.repo_image(File.realpath(repo))
  end

  def teardown
    (@sandbox_images || []).each do |tag|
      system("podman", "rmi", "-f", tag, out: File::NULL, err: File::NULL)
    end
    super
  end
end
