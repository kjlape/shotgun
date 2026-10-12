require_relative "../test_helper"
require "open3"
require "fileutils"
require "json"
require "tmpdir"

module Shotgun
  # `shotgun deliver` end to end through the CLI, with podman replaced by a
  # PATH shim: `volume inspect` answers from <shim>/volumes/<name> (a file
  # holding the clone's path), `ps` prints <shim>/running, and `unshare`
  # just runs its command, since the "volumes" here are plain directories.
  class CliDeliverTest < Minitest::Test
    GIT = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"].freeze

    SHIM = <<~'SH'
      #!/bin/sh
      d=$(dirname "$0")
      case "$1" in
        ps) cat "$d/running" 2>/dev/null; exit 0 ;;
        unshare) shift; exec "$@" ;;
        volume)
          for name; do :; done
          if [ -f "$d/volumes/$name" ]; then cat "$d/volumes/$name"; exit 0; fi
          echo "Error: no such volume $name" >&2; exit 125 ;;
      esac
      echo "shim: unexpected podman $*" >&2; exit 99
    SH

    def setup
      @tmp = File.realpath(Dir.mktmpdir)
      @home = File.join(@tmp, "home")
      @repo = File.join(@tmp, "repo")
      @shim = File.join(@tmp, "bin")
      FileUtils.mkdir_p([@home, File.join(@shim, "volumes")])
      File.write(File.join(@shim, "podman"), SHIM)
      File.chmod(0o755, File.join(@shim, "podman"))
      system(*GIT, "init", "-q", "-b", "master", @repo, exception: true)
      system(*GIT, "-C", @repo, "commit", "-q", "--allow-empty", "-m", "base", exception: true)
      @base = rev(@repo, "HEAD")
      @dir = Shotgun::Session.dir(@repo, home: @home)
    end

    def teardown
      FileUtils.rm_rf(@tmp)
    end

    def test_delivers_one_session_then_nothing
      id = "20260927-084215-k3f9"
      session(id, subjects: ["first", "Add slugs to route helpers"])

      out, err, status = deliver(@repo)
      assert_equal 0, status.exitstatus, err
      assert_equal <<~OUT, out
        → delivering agent work from 1 completed session:
            shotgun/#{id}  2 commits  "Add slugs to route helpers"
          delivered 1 branch to #{@repo}
      OUT
      assert_equal rev(clone(id), "HEAD"), rev(@repo, "shotgun/#{id}")
      assert_equal @base, rev(@repo, "master"), "the checked-out branch never moves"
      assert_equal true, record(id)["delivered"]

      out, err, status = deliver(@repo)
      assert_equal 0, status.exitstatus, err
      assert_equal "nothing to deliver\n", out
    end

    def test_defaults_to_the_current_directory
      id = "20260927-084215-k3f9"
      session(id, subjects: ["one"])
      out, err, status = Open3.capture3(env, exe, "deliver", chdir: @repo)
      assert_equal 0, status.exitstatus, err
      assert_match(/delivered 1 branch to #{Regexp.escape(@repo)}$/, out)
    end

    def test_running_session_is_left_pending
      id = "20260927-084215-k3f9"
      session(id, subjects: ["one"])
      File.write(File.join(@shim, "running"), "#{id}\n")

      out, err, status = deliver(@repo)
      assert_equal 0, status.exitstatus, err
      assert_equal "nothing to deliver\n", out
      assert_equal false, record(id)["delivered"]
      assert_nil ref(@repo, "refs/heads/shotgun/#{id}")
    end

    def test_empty_and_vanished_sessions_are_marked_silently
      session("20260927-084215-aaaa", subjects: [])
      session("20260927-084216-bbbb", subjects: ["gone"])
      File.delete(File.join(@shim, "volumes", Shotgun::Session.volume(@repo, "20260927-084216-bbbb")))

      out, err, status = deliver(@repo)
      assert_equal 0, status.exitstatus, err
      assert_equal "nothing to deliver\n", out
      assert_equal [true, true], %w[20260927-084215-aaaa 20260927-084216-bbbb].map { |id| record(id)["delivered"] }
      assert_empty IO.popen(["git", "-C", @repo, "for-each-ref", "refs/heads/shotgun", "refs/shotgun-deliver"], &:read)
    end

    def test_poisoned_clone_delivers_nothing
      session("20260927-084216-aaaa", subjects: ["good"])
      session("20260927-084215-bbbb", subjects: ["bad"])
      File.write(File.join(clone("20260927-084215-bbbb"), ".git", "commondir"), File.join(@repo, ".git"))

      out, err, status = deliver(@repo)
      assert_equal 2, status.exitstatus
      assert_equal "", out
      assert_match(/\Ashotgun: session 20260927-084215-bbbb: .*commondir redirect/, err)
      assert_empty IO.popen(["git", "-C", @repo, "for-each-ref", "refs/heads/shotgun", "refs/shotgun-deliver"], &:read)
      assert_equal [false, false], %w[20260927-084216-aaaa 20260927-084215-bbbb].map { |id| record(id)["delivered"] }
    end

    def test_dirty_session_blocks_delivery
      id = "20260927-084215-k3f9"
      session(id, subjects: ["committed part"])
      File.write(File.join(clone(id), "unfinished.rb"), "x")
      json = File.binread(record_path(id))

      out, err, status = deliver(@repo)
      assert_equal 2, status.exitstatus
      assert_equal "", out
      assert_match(/^shotgun: warning: session #{id} has uncommitted changes; delivery blocked; no sessions were delivered\. /, err)
      assert_match(/Keep session storage to preserve remaining work; resolve the session workspace changes, then rerun shotgun deliver\.$/, err)
      assert_equal json, File.binread(record_path(id)), "the record is untouched"
      assert_equal false, record(id)["delivered"]
      assert_nil ref(@repo, "refs/heads/shotgun/#{id}")
      assert_empty IO.popen(["git", "-C", @repo, "for-each-ref", "refs/shotgun-deliver"], &:read)
      assert File.exist?(File.join(clone(id), "unfinished.rb")), "the session's work is left in place"
    end

    def test_dirty_session_without_commits_is_not_marked_delivered
      id = "20260927-084215-k3f9"
      session(id, subjects: [])
      File.write(File.join(clone(id), "notes.txt"), "x")
      system("git", "-C", clone(id), "add", "notes.txt", exception: true)
      json = File.binread(record_path(id))

      out, err, status = deliver(@repo)
      assert_equal 2, status.exitstatus
      assert_equal "", out
      assert_match(/^shotgun: warning: session #{id} has uncommitted changes/, err)
      assert_equal json, File.binread(record_path(id))
    end

    def test_clean_session_before_a_dirty_one_is_not_delivered
      clean = "20260927-084216-aaaa" # newest, prepared first
      dirty = "20260927-084215-bbbb"
      session(clean, subjects: ["clean work"])
      session(dirty, subjects: [])
      File.write(File.join(clone(dirty), "a.txt"), "x")
      before = [clean, dirty].map { |id| File.binread(record_path(id)) }

      out, err, status = deliver(@repo)
      assert_equal 2, status.exitstatus
      assert_equal "", out
      assert_match(/session #{dirty} has uncommitted changes/, err)
      assert_equal before, [clean, dirty].map { |id| File.binread(record_path(id)) }
      assert_empty IO.popen(["git", "-C", @repo, "for-each-ref", "refs/heads/shotgun", "refs/shotgun-deliver"], &:read)
    end

    def test_ignored_session_output_and_a_dirty_host_checkout_do_not_block
      id = "20260927-084215-k3f9"
      session(id, subjects: ["work"])
      File.write(File.join(clone(id), ".git", "info", "exclude"), "tmp/\n")
      FileUtils.mkdir_p(File.join(clone(id), "tmp"))
      File.write(File.join(clone(id), "tmp", "cache"), "x")
      File.write(File.join(@repo, "host-edit.txt"), "the user's own work")

      out, err, status = deliver(@repo)
      assert_equal 0, status.exitstatus, err
      assert_match(/shotgun\/#{id}  1 commit  "work"/, out)
      assert_equal true, record(id)["delivered"]
      assert File.exist?(File.join(@repo, "host-edit.txt"))
    end

    # A host reference-transaction hook plants the second branch the moment
    # the first one is created: phase 2 must list what it delivered, then fail.
    def test_partial_delivery_lists_what_landed
      first = "20260927-084216-aaaa" # newest, delivered first
      second = "20260927-084215-bbbb"
      session(first, subjects: ["first work"])
      session(second, subjects: ["second work"])
      hook = File.join(@repo, ".git", "hooks", "reference-transaction")
      File.write(hook, <<~SH)
        #!/bin/sh
        [ "$1" = committed ] || exit 0
        grep -q ' refs/heads/shotgun/#{first}$' || exit 0
        git update-ref refs/heads/shotgun/#{second} #{@base}
      SH
      File.chmod(0o755, hook)

      out, err, status = deliver(@repo)
      assert_equal 2, status.exitstatus
      assert_equal <<~OUT, out
        → delivering agent work from 2 completed sessions:
            shotgun/#{first}  1 commit  "first work"
          delivered 1 branch to #{@repo}
      OUT
      assert_match(/\Ashotgun: shotgun\/#{second} already exists/, err)
      assert_equal @base, rev(@repo, "shotgun/#{second}"), "a planted branch is never moved"
      assert_equal true, record(first)["delivered"]
      assert_equal false, record(second)["delivered"]
      assert_empty IO.popen(["git", "-C", @repo, "for-each-ref", "refs/shotgun-deliver"], &:read)
    end

    def test_deliver_ignores_yolo_and_rejects_extra_args
      out, err, status = Open3.capture3(env, exe, "--yolo", "deliver", "--yolo", @repo)
      assert_equal 0, status.exitstatus, err
      assert_equal "nothing to deliver\n", out

      _out, err, status = Open3.capture3(env, exe, "deliver", @repo, "extra")
      assert_equal 2, status.exitstatus
      assert_match(/usage: .*shotgun deliver \[<repo>\]/, err)
    end

    private

    # a clone on shotgun/<id> with one commit per subject, a shim volume
    # pointing at it, and the host record
    def session(id, subjects:)
      dir = clone(id)
      system("git", "clone", "-q", "--no-hardlinks", @repo, dir, exception: true)
      system("git", "-C", dir, "switch", "-q", "-c", "shotgun/#{id}", exception: true)
      subjects.each { |s| system(*GIT, "-C", dir, "commit", "-q", "--allow-empty", "-m", s, exception: true) }
      time = Time.strptime(id[0, 15], "%Y%m%d-%H%M%S")
      rec = Shotgun::Session.new_record(@repo, id: id, base: @base, started: time)
      File.write(File.join(@shim, "volumes", rec["volume"]), dir)
      Shotgun::Session.write(@dir, rec)
    end

    def clone(id)
      File.join(@tmp, "vol-#{id}")
    end

    def record(id)
      JSON.parse(File.read(record_path(id)))
    end

    def record_path(id)
      File.join(@dir, "#{id}.json")
    end

    def deliver(*args)
      Open3.capture3(env, exe, "deliver", *args)
    end

    def env
      { "HOME" => @home, "PATH" => "#{@shim}:#{ENV.fetch("PATH")}" }
    end

    def rev(dir, name)
      IO.popen(["git", "-C", dir, "rev-parse", name], &:read).strip
    end

    def ref(dir, name)
      out, _err, status = Open3.capture3("git", "-C", dir, "rev-parse", "--verify", "--quiet", name)
      status.success? ? out.strip : nil
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
