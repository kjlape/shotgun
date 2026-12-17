require_relative "../test_helper"
require "open3"
require "fileutils"
require "json"
require "tmpdir"

module Shotgun
  # deliver and clean reach each session through the backend it was started
  # on (D11); a session whose backend isn't available here is refused with
  # D9's message, kept whole, and the run exits 2 while the rest go on
  # (open question 8(b)). The backend is looked up by name: no probe joins the
  # podman commands (D14), so the shim rejects --version. Podman is a PATH shim as in cli_deliver_test.rb and
  # cli_clean_test.rb; every call is logged to <shim>/log.
  class CliDeliverCleanBackendTest < Minitest::Test
    GIT = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"].freeze
    PODMAN = "20260927-084215-pppp"
    BWRAP = "20260927-084216-bbbb"

    SHIM = <<~'SH'
      #!/bin/sh
      d=$(dirname "$0")
      echo "$*" >>"$d/log"
      case "$1" in
        ps) exit 0 ;;
        unshare) shift; exec "$@" ;;
        volume)
          if [ "$2" = rm ]; then rm -f "$d/volumes/$3"; echo "$3"; exit 0; fi
          for name; do :; done
          if [ -f "$d/volumes/$name" ]; then cat "$d/volumes/$name"; exit 0; fi
          echo "Error: no such volume $name" >&2; exit 125 ;;
        network)
          case "$2" in
            exists) exit 1 ;;
            ls) ls "$d/orphans" 2>/dev/null; exit 0 ;;
            inspect) echo '[{"created":"2020-01-01T00:00:00Z","containers":{}}]'; exit 0 ;;
          esac ;;
        images) cat "$d/images" 2>/dev/null; exit 0 ;;
        secret) [ "$2" = ls ] && exit 0 ;;
      esac
      echo "shim: unexpected podman $*" >&2; exit 99
    SH

    def setup
      @tmp = File.realpath(Dir.mktmpdir)
      @home = File.join(@tmp, "home")
      @repo = File.join(@tmp, "repo")
      @shim = File.join(@tmp, "bin")
      FileUtils.mkdir_p([@home, File.join(@shim, "volumes"), File.join(@shim, "orphans")])
      File.write(File.join(@shim, "podman"), SHIM)
      File.chmod(0o755, File.join(@shim, "podman"))
      system(*GIT, "init", "-q", "-b", "master", @repo, exception: true)
      system(*GIT, "-C", @repo, "commit", "-q", "--allow-empty", "-m", "base", exception: true)
      @base = `git -C #{@repo} rev-parse HEAD`.strip
      @dir = Shotgun::Session.dir(@repo, home: @home)
    end

    def teardown
      refute_match(/^--version/, log, "deliver and clean add no podman probe") unless failures.any?
    ensure
      FileUtils.rm_rf(@tmp)
    end

    def test_deliver_refuses_the_session_whose_backend_is_unavailable_and_delivers_the_rest
      session(PODMAN)
      session(BWRAP, backend: "bwrap")
      before = File.read(record_path(BWRAP))

      out, err, status = run_cli("deliver", @repo)
      assert_equal 2, status.exitstatus, err
      assert_includes out, "shotgun/#{PODMAN}  1 commit"
      assert_includes err, "shotgun: session #{BWRAP} was started on backend bwrap, which is not available: " \
                           "this shotgun has no backend named bwrap\n"
      assert_equal true, record(PODMAN)["delivered"]
      assert_equal before, File.read(record_path(BWRAP)), "the refused record is untouched"
      refute system("git", "-C", @repo, "rev-parse", "-q", "--verify", "shotgun/#{BWRAP}", out: File::NULL)
      refute_includes log, volume(BWRAP), "no podman command names the refused session's volume"
    end

    def test_deliver_clean_keeps_a_refused_sessions_volume
      session(PODMAN)
      session(BWRAP, backend: "bwrap")

      _out, err, status = run_cli("deliver", "--clean", @repo)
      assert_equal 2, status.exitstatus, err
      refute File.exist?(File.join(@shim, "volumes", volume(PODMAN))), "the delivered session's volume is removed"
      assert File.exist?(File.join(@shim, "volumes", volume(BWRAP)))
      refute_includes log, volume(BWRAP)
    end

    def test_clean_refuses_the_session_whose_backend_is_unavailable_and_cleans_the_rest
      session(PODMAN, delivered: true)
      session(BWRAP, backend: "bwrap", delivered: true)
      state = File.join(@home, Shotgun::Paths::STATE_ROOT, BWRAP)
      FileUtils.mkdir_p(state)

      out, err, status = run_cli("clean", @repo, "--yes")
      assert_equal 2, status.exitstatus, err
      assert_includes err, "shotgun: session #{BWRAP} was started on backend bwrap, which is not available: " \
                           "this shotgun has no backend named bwrap\n"
      assert_includes out, "  removed volume #{volume(PODMAN)}"
      refute File.exist?(record_path(PODMAN))
      assert File.exist?(record_path(BWRAP)), "the refused session's record is kept"
      assert File.exist?(File.join(@shim, "volumes", volume(BWRAP))), "and its volume"
      assert File.directory?(state), "and its agent-state dir"
      refute_includes log, volume(BWRAP)
    end

    def test_clean_session_scope_refuses_an_unavailable_backend
      session(BWRAP, backend: "bwrap", delivered: true)

      _out, err, status = run_cli("clean", "--session", BWRAP, "--yes")
      assert_equal 2, status.exitstatus, err
      assert_match(/was started on backend bwrap, which is not available/, err)
      assert File.exist?(record_path(BWRAP))
      refute_match(/^(volume|ps)/, log, "no podman call for the refused session")
    end

    def test_clean_everywhere_lists_orphans_and_keeps_a_refused_sessions_leftovers
      session(BWRAP, backend: "bwrap", delivered: true)
      state = File.join(@home, Shotgun::Paths::STATE_ROOT, BWRAP)
      FileUtils.mkdir_p(state)
      File.write(File.join(@shim, "orphans", "shotgun-egress-deadbeef"), "")
      File.write(File.join(@shim, "images"), <<~IMAGES)
        localhost/shotgun-repo-111111:repo sha256:bbb
        localhost/shotgun-repo-222222:repo sha256:bbb
      IMAGES

      out, err, status = run_cli("clean", "--everywhere", "--dry-run", "--json")
      assert_equal 2, status.exitstatus, err
      assert_match(/session #{BWRAP} was started on backend bwrap/, err)
      planned = JSON.parse(out)["actions"].map { |a| [a["kind"], a["target"], a["reason"]] }
      assert_includes planned, ["egress", "shotgun-egress-deadbeef", "orphan"]
      assert_includes planned, ["image_tag", "localhost/shotgun-repo-222222:repo", "duplicate"]
      refute(planned.any? { |_k, target, _r| target == state || target.to_s.include?(BWRAP) },
             "nothing of the refused session is planned")
    end

    def test_a_missing_podman_refuses_its_sessions_with_d9s_message
      session(PODMAN)
      before = File.read(record_path(PODMAN))
      env = {"HOME" => @home, "PATH" => without_podman}

      _out, err, status = Open3.capture3(env, exe, "deliver", @repo)
      assert_equal 2, status.exitstatus, err
      assert_includes err, "shotgun: session #{PODMAN} was started on backend podman, which is not available: podman is not installed\n"
      assert_equal before, File.read(record_path(PODMAN))

      _out, err, status = Open3.capture3(env, exe, "clean", @repo, "--yes")
      assert_equal 2, status.exitstatus, err
      assert_includes err, "shotgun: session #{PODMAN} was started on backend podman, which is not available: podman is not installed\n"
      assert File.exist?(record_path(PODMAN))
    end

    private

    # a PATH with every tool but podman, linked in
    def without_podman
      dir = File.join(@tmp, "nopodman")
      FileUtils.mkdir_p(dir)
      ENV.fetch("PATH").split(File::PATH_SEPARATOR).each do |d|
        Dir.glob(File.join(d, "*")).each do |f|
          name = File.basename(f)
          next if name == "podman" || !File.executable?(f) || File.directory?(f) || File.exist?(File.join(dir, name))

          File.symlink(f, File.join(dir, name))
        end
      end
      dir
    end

    def exe = File.expand_path("../../exe/shotgun", __dir__)

    # an ended git-mode session with one commit in its "volume" (a plain
    # clone the shim's mountpoint points at); backend names its recorded
    # backend (none: a record from before backends)
    def session(id, backend: nil, delivered: false)
      dir = File.join(@tmp, "vol-#{id}")
      system("git", "clone", "-q", @repo, dir, exception: true)
      system(*GIT, "-C", dir, "commit", "-q", "--allow-empty", "-m", "work #{id}", exception: true)
      rec = Shotgun::Session.new_record(@repo, id: id, base: @base)
      rec["delivered"] = delivered
      rec["backend"] = {"name" => backend, "sandbox" => "s-#{id}", "workspace" => rec["volume"]} if backend
      File.write(File.join(@shim, "volumes", rec["volume"]), dir)
      Shotgun::Session.claim(@dir, rec, redraw: false)
      Shotgun::Lifecycle.write_exit(@dir, id, Shotgun::Lifecycle.exit_record(code: 0, reason: "agent_exited", container_id: "c0ffee"))
    end

    def volume(id) = Shotgun::Session.volume(@repo, id)
    def record_path(id) = File.join(@dir, "#{id}.json")
    def record(id) = JSON.parse(File.read(record_path(id)))
    def log = File.exist?(File.join(@shim, "log")) ? File.read(File.join(@shim, "log")) : ""

    def run_cli(*args)
      Open3.capture3({"HOME" => @home, "PATH" => "#{@shim}:#{ENV.fetch("PATH")}"}, exe, *args)
    end
  end
end
