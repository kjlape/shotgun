require_relative "../test_helper"
require "open3"
require "fileutils"
require "json"
require "tmpdir"
require "rbconfig"
require_relative "../signing_helper"

module Shotgun
  # `shotgun deliver` end to end through the CLI, with podman replaced by a
  # PATH shim: `volume inspect` answers from <shim>/volumes/<name> (a file
  # holding the clone's path), logs each lookup to <shim>/lookups and fails
  # outright for a name listed in <shim>/broken; `ps` prints <shim>/running,
  # and `unshare` just runs its command, since the "volumes" here are plain
  # directories.
  class CliDeliverTest < Minitest::Test
    GIT = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"].freeze

    SHIM = <<~'SH'
      #!/bin/sh
      d=$(dirname "$0")
      case "$1" in
        ps) cat "$d/running" 2>/dev/null; exit 0 ;;
        unshare) shift; exec "$@" ;;
        volume)
          if [ "$2" = rm ]; then
            echo "$3" >>"$d/removed"
            rm -f "$d/volumes/$3"; echo "$3"; exit 0
          fi
          for name; do :; done
          echo "$name" >>"$d/lookups"
          if grep -qx "$name" "$d/broken" 2>/dev/null; then echo "Error: storage is on fire" >&2; exit 125; fi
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

    def test_keeps_a_branch_the_agent_switched_away_from
      id = "20260927-084215-k3f9"
      session(id, subjects: ["Add slugs to route helpers"])
      dir = clone(id)
      system("git", "-C", dir, "switch", "-q", "-c", "experiment", exception: true)
      ["try one", "try two"].each { |s| system(*GIT, "-C", dir, "commit", "-q", "--allow-empty", "-m", s, exception: true) }
      system("git", "-C", dir, "switch", "-q", "shotgun/#{id}", exception: true)
      head_before = File.read(File.join(@repo, ".git", "HEAD"))

      out, err, status = deliver(@repo)
      assert_equal 0, status.exitstatus, err
      assert_equal <<~OUT, out
        → delivering agent work from 1 completed session:
            shotgun/#{id}  1 commit  "Add slugs to route helpers"
              also kept: shotgun/#{id}-experiment  (2 commits)
          delivered 2 branches (1 extra recoverable) to #{@repo}
      OUT
      assert_equal rev(dir, "HEAD"), rev(@repo, "shotgun/#{id}")
      assert_equal rev(dir, "experiment"), rev(@repo, "shotgun/#{id}-experiment")
      assert_equal head_before, File.read(File.join(@repo, ".git", "HEAD"))
      assert_equal @base, rev(@repo, "master"), "the checked-out branch never moves"
      assert_equal true, record(id)["delivered"]
      assert_empty IO.popen(["git", "-C", @repo, "for-each-ref", "refs/shotgun-deliver"], &:read)
      branches = IO.popen(["git", "-C", @repo, "for-each-ref", "--format=%(refname)", "refs/heads"], &:read).split

      out, err, status = deliver(@repo)
      assert_equal 0, status.exitstatus, err
      assert_equal "nothing to deliver\n", out
      assert_equal branches, IO.popen(["git", "-C", @repo, "for-each-ref", "--format=%(refname)", "refs/heads"], &:read).split
    end

    def test_prints_how_many_covered_branches_were_skipped
      id = "20260927-084215-k3f9"
      session(id, subjects: ["Add slugs to route helpers", "second"])
      dir = clone(id)
      system("git", "-C", dir, "switch", "-q", "-c", "experiment", exception: true)
      ["try one", "try two"].each { |s| system(*GIT, "-C", dir, "commit", "-q", "--allow-empty", "-m", s, exception: true) }
      system("git", "-C", dir, "switch", "-q", "shotgun/#{id}", exception: true)
      system("git", "-C", dir, "branch", "merged-already", "HEAD~1", exception: true)

      out, err, status = deliver(@repo)
      assert_equal 0, status.exitstatus, err
      assert_equal <<~OUT, out
        → delivering agent work from 1 completed session:
            shotgun/#{id}  2 commits  "second"
              also kept: shotgun/#{id}-experiment  (2 commits)
              skipped 1 branch already on shotgun/#{id} or the base
          delivered 2 branches (1 extra recoverable) to #{@repo}
      OUT
      branches = IO.popen(["git", "-C", @repo, "for-each-ref", "--format=%(refname:short)", "refs/heads"], &:read).split
      assert_equal ["master", "shotgun/#{id}", "shotgun/#{id}-experiment"].sort, branches.sort
    end

    # An extra that can't land (planted after prepare by a racing writer)
    # leaves the session pending, its volume kept even with --clean, and the
    # review branch that did land in place for the retry.
    def test_a_session_whose_extra_cannot_land_stays_pending
      id = "20260927-084215-k3f9"
      session(id, subjects: ["work"])
      dir = clone(id)
      system("git", "-C", dir, "switch", "-q", "-c", "experiment", exception: true)
      system(*GIT, "-C", dir, "commit", "-q", "--allow-empty", "-m", "try", exception: true)
      system("git", "-C", dir, "switch", "-q", "shotgun/#{id}", exception: true)
      hook = File.join(@repo, ".git", "hooks", "reference-transaction")
      File.write(hook, <<~SH)
        #!/bin/sh
        [ "$1" = committed ] || exit 0
        grep -q ' refs/heads/shotgun/#{id}$' || exit 0
        git update-ref refs/heads/shotgun/#{id}-experiment #{@base}
      SH
      File.chmod(0o755, hook)

      out, err, status = deliver(@repo, "--clean")
      assert_equal 2, status.exitstatus, err
      refute_match(/delivered/, out)
      assert_equal "shotgun: session #{id}: shotgun/#{id}-experiment already exists at #{@base[0, 12]}; not moving it\n", err
      assert_equal false, record(id)["delivered"]
      assert_equal rev(dir, "HEAD"), rev(@repo, "shotgun/#{id}")
      assert_equal @base, rev(@repo, "shotgun/#{id}-experiment"), "a planted branch is never moved"
      assert File.exist?(File.join(@shim, "volumes", record(id)["volume"])), "not delivered: volume kept"
      refute File.exist?(File.join(@shim, "removed"))
      assert_empty IO.popen(["git", "-C", @repo, "for-each-ref", "refs/shotgun-deliver"], &:read)
    end

    # A branch already planted before deliver runs fails the session in prepare.
    def test_an_extra_target_that_exists_elsewhere_fails_the_session
      id = "20260927-084215-k3f9"
      session(id, subjects: ["work"])
      dir = clone(id)
      system("git", "-C", dir, "switch", "-q", "-c", "experiment", exception: true)
      system(*GIT, "-C", dir, "commit", "-q", "--allow-empty", "-m", "try", exception: true)
      system("git", "-C", dir, "switch", "-q", "shotgun/#{id}", exception: true)
      system("git", "-C", @repo, "branch", "shotgun/#{id}-experiment", @base, exception: true)

      out, err, status = deliver(@repo)
      assert_equal 2, status.exitstatus, err
      assert_equal "", out
      assert_equal "shotgun: session #{id}: shotgun/#{id}-experiment already exists at #{@base[0, 12]}; not moving it\n", err
      assert_equal false, record(id)["delivered"]
      assert_nil ref(@repo, "refs/heads/shotgun/#{id}")
    end

    def test_a_session_with_commits_only_on_other_branches_keeps_them_and_is_delivered
      id = "20260927-084215-k3f9"
      session(id, subjects: [])
      dir = clone(id)
      system("git", "-C", dir, "switch", "-q", "-c", "experiment", exception: true)
      ["try one", "try two"].each { |s| system(*GIT, "-C", dir, "commit", "-q", "--allow-empty", "-m", s, exception: true) }
      system("git", "-C", dir, "switch", "-q", "shotgun/#{id}", exception: true)

      out, err, status = deliver(@repo)
      assert_equal 0, status.exitstatus, err
      assert_equal "", err
      assert_equal <<~OUT, out
        → delivering agent work from 1 completed session:
            shotgun/#{id}  no commits on the checked-out branch
              also kept: shotgun/#{id}-experiment  (2 commits)
          delivered 1 branch (1 extra recoverable) to #{@repo}
      OUT
      assert_equal rev(dir, "experiment"), rev(@repo, "shotgun/#{id}-experiment")
      assert_nil IO.popen(["git", "-C", @repo, "rev-parse", "--verify", "--quiet", "shotgun/#{id}"], err: File::NULL, &:read).strip.then { |x| x.empty? ? nil : x }
      assert_equal true, record(id)["delivered"]
      assert_equal @base, rev(@repo, "master")
      assert_empty IO.popen(["git", "-C", @repo, "for-each-ref", "refs/shotgun-deliver"], &:read)
    end

    def test_deliver_clean_removes_the_volume_only_after_the_extra_landed
      id = "20260927-084215-k3f9"
      session(id, subjects: [])
      dir = clone(id)
      system("git", "-C", dir, "switch", "-q", "-c", "experiment", exception: true)
      system(*GIT, "-C", dir, "commit", "-q", "--allow-empty", "-m", "try", exception: true)
      system("git", "-C", dir, "switch", "-q", "shotgun/#{id}", exception: true)
      volume = File.join(@shim, "volumes", record(id)["volume"])

      # blocked: the extra's name is taken elsewhere, so the volume stays
      system("git", "-C", @repo, "branch", "shotgun/#{id}-experiment", @base, exception: true)
      _out, _err, status = deliver(@repo, "--clean")
      assert_equal 2, status.exitstatus
      assert_equal false, record(id)["delivered"]
      assert File.exist?(volume)

      system("git", "-C", @repo, "branch", "-q", "-D", "shotgun/#{id}-experiment", exception: true)
      out, err, status = deliver(@repo, "--clean")
      assert_equal 0, status.exitstatus, err
      assert_includes out, "also kept: shotgun/#{id}-experiment  (1 commit)"
      assert_equal true, record(id)["delivered"]
      refute File.exist?(volume)
    end

    def test_a_retry_after_the_extra_already_landed_marks_the_session_delivered
      id = "20260927-084215-k3f9"
      session(id, subjects: [])
      dir = clone(id)
      system("git", "-C", dir, "switch", "-q", "-c", "experiment", exception: true)
      system(*GIT, "-C", dir, "commit", "-q", "--allow-empty", "-m", "try", exception: true)
      system("git", "-C", dir, "switch", "-q", "shotgun/#{id}", exception: true)
      system("git", "-C", @repo, "fetch", "-q", dir, "experiment:shotgun/#{id}-experiment", exception: true)

      out, err, status = deliver(@repo)
      assert_equal 0, status.exitstatus, err
      assert_includes out, "no commits on the checked-out branch"
      assert_equal true, record(id)["delivered"]
    end

    # One broken branch ref in the clone: the review branch still lands, but
    # the session stays pending (clean keeps warning, --clean keeps the
    # volume) and a retry is idempotent.
    def test_a_broken_branch_ref_lands_the_review_branch_and_leaves_the_session_pending
      id = "20260927-084215-k3f9"
      session(id, subjects: ["work"])
      dir = clone(id)
      system("git", "-C", dir, "switch", "-q", "-c", "experiment", exception: true)
      system(*GIT, "-C", dir, "commit", "-q", "--allow-empty", "-m", "try", exception: true)
      system("git", "-C", dir, "switch", "-q", "shotgun/#{id}", exception: true)
      File.write(File.join(dir, ".git", "refs", "heads", "bad"), "zzzz\n")
      volume = File.join(@shim, "volumes", record(id)["volume"])
      expected = <<~OUT
        → delivering agent work from 1 completed session:
            shotgun/#{id}  1 commit  "work"
              other branches could not be read; session left undelivered
          delivered 1 branch to #{@repo}
      OUT

      2.times do
        out, err, status = deliver(@repo, "--clean")
        assert_equal 2, status.exitstatus, err
        assert_equal "shotgun: session #{id}: other branches could not be read; left undelivered\n", err
        assert_equal expected, out
        assert_equal rev(dir, "HEAD"), rev(@repo, "shotgun/#{id}")
        assert_nil ref(@repo, "refs/heads/shotgun/#{id}-experiment")
        assert_equal false, record(id)["delivered"]
        assert File.exist?(volume), "not delivered: volume kept"
        assert_empty IO.popen(["git", "-C", @repo, "for-each-ref", "refs/shotgun-deliver"], &:read)
      end
    end

    def test_a_broken_branch_ref_with_nothing_on_head_lands_nothing_and_stays_pending
      id = "20260927-084215-k3f9"
      session(id, subjects: [])
      dir = clone(id)
      system("git", "-C", dir, "switch", "-q", "-c", "experiment", exception: true)
      system(*GIT, "-C", dir, "commit", "-q", "--allow-empty", "-m", "try", exception: true)
      system("git", "-C", dir, "switch", "-q", "shotgun/#{id}", exception: true)
      File.write(File.join(dir, ".git", "refs", "heads", "bad"), "zzzz\n")

      out, err, status = deliver(@repo)
      assert_equal 2, status.exitstatus, err
      assert_equal "shotgun: session #{id}: other branches could not be read; left undelivered\n", err
      assert_equal <<~OUT, out
        → delivering agent work from 1 completed session:
            shotgun/#{id}  no commits on the checked-out branch
              other branches could not be read; session left undelivered
      OUT
      assert_equal false, record(id)["delivered"]
      assert_empty IO.popen(["git", "-C", @repo, "for-each-ref", "refs/heads/shotgun"], &:read)
    end

    def test_a_session_that_ran_with_signing_reports_what_arrived
      skip "ssh-keygen not on PATH" unless SigningHelper.ssh_keygen?
      key = SigningHelper.with_signing_key(File.join(@tmp, "keyhome"))
      id = "20260927-084215-k3f9"
      session(id, subjects: [])
      system(*GIT, "-C", clone(id), "-c", "gpg.format=ssh", "-c", "user.signingkey=#{Shotgun::Signing.private_key_path(File.join(@tmp, "keyhome"))}",
             "commit", "-q", "--allow-empty", "-S", "-m", "signed work", exception: true)
      Shotgun::Session.write(@dir, record(id).merge("signing" => key.to_record))
      plain = "20260927-084216-aaaa"
      session(plain, subjects: ["plain work"])

      out, err, status = deliver(@repo)
      assert_equal 0, status.exitstatus, err
      assert_includes out, "shotgun/#{id}  1 commit, signed by agent key  \"signed work\""
      assert_includes out, "shotgun/#{plain}  1 commit   "
      assert_equal({"agent" => 1, "unsigned" => 0, "other" => 0}, record(id)["signatures"])
      refute record(plain).key?("signatures")
    end

    def test_a_signing_sessions_extra_branches_show_their_own_verdict
      skip "ssh-keygen not on PATH" unless SigningHelper.ssh_keygen?
      keyhome = File.join(@tmp, "keyhome")
      key = SigningHelper.with_signing_key(keyhome)
      sign = ["-c", "gpg.format=ssh", "-c", "user.signingkey=#{Shotgun::Signing.private_key_path(keyhome)}"]
      id = "20260927-084215-k3f9"
      session(id, subjects: [])
      dir = clone(id)
      system(*GIT, "-C", dir, *sign, "commit", "-q", "--allow-empty", "-S", "-m", "signed work", exception: true)
      system("git", "-C", dir, "switch", "-q", "-c", "experiment", exception: true)
      system(*GIT, "-C", dir, *sign, "commit", "-q", "--allow-empty", "-S", "-m", "try one", exception: true)
      system(*GIT, "-C", dir, "commit", "-q", "--allow-empty", "-m", "try two", exception: true)
      system("git", "-C", dir, "switch", "-q", "shotgun/#{id}", exception: true)
      Shotgun::Session.write(@dir, record(id).merge("signing" => key.to_record))
      bare = "20260927-084216-aaaa" # no review branch, one signed extra
      session(bare, subjects: [])
      system("git", "-C", clone(bare), "switch", "-q", "-c", "side", exception: true)
      system(*GIT, "-C", clone(bare), *sign, "commit", "-q", "--allow-empty", "-S", "-m", "side work", exception: true)
      system("git", "-C", clone(bare), "switch", "-q", "shotgun/#{bare}", exception: true)
      Shotgun::Session.write(@dir, record(bare).merge("signing" => key.to_record))

      out, err, status = deliver(@repo)
      assert_equal 0, status.exitstatus, err
      assert_equal <<~OUT, out
        → delivering agent work from 2 completed sessions:
            shotgun/#{bare}  no commits on the checked-out branch
              also kept: shotgun/#{bare}-side  (1 commit, signed by agent key)
            shotgun/#{id}  1 commit, signed by agent key  "signed work"
              also kept: shotgun/#{id}-experiment  (2 commits, 1 unsigned)
          delivered 3 branches (2 extra recoverable) to #{@repo}
      OUT
    end

    def test_delivery_still_lands_when_the_host_cannot_verify
      key = SigningHelper.with_signing_key(File.join(@tmp, "keyhome")) if SigningHelper.ssh_keygen?
      id = "20260927-084215-k3f9"
      session(id, subjects: ["work"])
      Shotgun::Session.write(@dir, record(id).merge("signing" => (key ? key.to_record : {"fingerprint" => "SHA256:x", "public_key" => "ssh-ed25519 AAAA"})))
      empty_path = File.join(@tmp, "nogit")
      FileUtils.mkdir_p(empty_path)
      # a PATH without ssh-keygen: every other tool, linked in
      ENV.fetch("PATH").split(File::PATH_SEPARATOR).each do |d|
        Dir.glob(File.join(d, "*")).each do |f|
          name = File.basename(f)
          next if name == "ssh-keygen" || name == "podman" || !File.executable?(f) || File.directory?(f)

          File.symlink(f, File.join(empty_path, name)) unless File.exist?(File.join(empty_path, name))
        end
      end
      File.symlink(File.join(@shim, "volumes"), File.join(empty_path, "volumes"))
      FileUtils.cp(File.join(@shim, "podman"), File.join(empty_path, "podman"))
      out, err, status = Open3.capture3({"HOME" => @home, "PATH" => empty_path}, exe, "deliver", @repo)
      assert_equal 0, status.exitstatus, err
      assert_includes out, "1 commit, signatures not checked (ssh-keygen not found)"
      assert_equal({"unchecked" => "ssh-keygen not found"}, record(id)["signatures"])
      assert_equal rev(clone(id), "HEAD"), rev(@repo, "shotgun/#{id}")
    end

    def test_defaults_to_the_current_directory
      id = "20260927-084215-k3f9"
      session(id, subjects: ["one"])
      out, err, status = Open3.capture3(env, exe, "deliver", chdir: @repo)
      assert_equal 0, status.exitstatus, err
      assert_match(/delivered 1 branch to #{Regexp.escape(@repo)}$/, out)
    end

    def test_a_held_back_session_is_marked_and_the_launch_notice_words_it_apart
      dirty = "20260927-084215-aaaa"
      session(dirty, subjects: ["work"])
      File.write(File.join(clone(dirty), "wip.txt"), "x")

      _out, _err, status = deliver(@repo)
      assert_equal 2, status.exitstatus
      assert_equal true, record(dirty)["held_back"]
      assert_equal false, record(dirty)["delivered"]

      out, err, status = Open3.capture3(env.merge("SHOTGUN_NO_LAUNCH" => "1"), exe, @repo, "sh", stdin_data: "y\n")
      text = out + err
      assert_includes text, "1 session held back by `shotgun deliver`"
      refute_match(/awaiting delivery/, text)

      # resolved: the next deliver lands it and drops the marker
      File.delete(File.join(clone(dirty), "wip.txt"))
      system(*GIT, "-C", clone(dirty), "commit", "-q", "--allow-empty", "-m", "done", exception: true)
      _out, err, status = deliver(@repo)
      assert_equal 0, status.exitstatus, err
      assert_equal true, record(dirty)["delivered"]
      refute record(dirty).key?("held_back")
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

    # The launcher is alive and has written no exit record, but its volume
    # doesn't exist yet (it is still bringing up egress, say): that is not an
    # empty session, and marking it delivered would lose what the agent does.
    def test_a_starting_session_is_left_pending
      id = "20260927-084215-k3f9"
      session(id, subjects: [])
      File.delete(File.join(@shim, "volumes", record(id)["volume"]))
      Shotgun::Session.write(@dir, record(id).merge("pid" => Process.pid)) # this test is the live launcher

      out, err, status = deliver(@repo)
      assert_equal 0, status.exitstatus, err
      assert_equal "nothing to deliver\n", out
      assert_match(/^shotgun: session #{id} is still starting; not delivered\.$/, err)
      assert_equal false, record(id)["delivered"]

      Shotgun::Lifecycle.write_exit(@dir, id, Shotgun::Lifecycle.exit_record(code: 3, reason: "launch_failed"))
      out, err, status = deliver(@repo)
      assert_equal 0, status.exitstatus, err
      assert_equal true, record(id)["delivered"], "once it has ended, an empty session is marked"
      refute_match(/still starting/, err)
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

    def test_held_back_lines_print_once_when_a_later_step_raises_a_shotgun_error
      dirty, gone = held_and_empty_sessions
      File.chmod(0o555, @dir)
      out, err, status = deliver(@repo)
      assert_equal 2, status.exitstatus, [out, err].join
      assert_equal 1, err.scan("has uncommitted changes; held back").size, err
      assert_equal 1, err.scan("held-back sessions keep their storage").size, err
      assert_match(/\Ashotgun: cannot write session record/, err.lines.first)
      assert_includes err, dirty
      refute record(gone)["delivered"]
    ensure
      File.chmod(0o755, @dir)
    end

    def test_held_back_lines_still_print_when_a_later_step_raises_an_unexpected_error
      held_and_empty_sessions
      boom = "class << Shotgun::Session; def write(*) = raise(Errno::ENOSPC); end; load ARGV.shift"
      _out, err, status = Open3.capture3(env, RbConfig.ruby, "-r#{File.expand_path("../../lib/shotgun", __dir__)}",
                                         "-e", boom, exe, "deliver", @repo)
      refute_equal 0, status.exitstatus
      assert_equal 1, err.scan("has uncommitted changes; held back").size, err
      assert_equal 1, err.scan("held-back sessions keep their storage").size, err
      assert_match(/shotgun:   to look at it:/, err)
    end

    def test_poisoned_clone_is_held_back_while_the_clean_session_delivers
      session("20260927-084216-aaaa", subjects: ["good"])
      session("20260927-084215-bbbb", subjects: ["bad"])
      File.write(File.join(clone("20260927-084215-bbbb"), ".git", "commondir"), File.join(@repo, ".git"))
      bad = unmarked(record_path("20260927-084215-bbbb"))

      out, err, status = deliver(@repo)
      assert_equal 2, status.exitstatus
      assert_match(%r{shotgun/20260927-084216-aaaa  1 commit  "good"}, out)
      assert_match(/\Ashotgun: session 20260927-084215-bbbb: cannot inspect workspace: .*commondir redirect.*; held back, not delivered\.\n(shotgun:   .*\n)*shotgun: held-back sessions keep/, err)
      assert_nil ref(@repo, "refs/heads/shotgun/20260927-084215-bbbb")
      assert_equal [true, false], %w[20260927-084216-aaaa 20260927-084215-bbbb].map { |id| record(id)["delivered"] }
      assert_equal bad, unmarked(record_path("20260927-084215-bbbb"))
      assert_empty IO.popen(["git", "-C", @repo, "for-each-ref", "refs/shotgun-deliver"], &:read)
    end

    def test_a_held_back_session_gets_a_safe_peek_hint
      id = "20260927-084215-k3f9"
      session(id, subjects: ["committed part"])
      File.write(File.join(clone(id), "unfinished.rb"), "x")

      _out, err, status = deliver(@repo)
      assert_equal 2, status.exitstatus
      path = clone(id)
      assert_includes err, "shotgun:   to look at it: podman unshare ls -lAb -- #{Shellwords.escape(path)}\n"
      refute_match(/\bgit\b/, err.lines.grep(/\Ashotgun:   /).join)
      refute_match(/\bcat\b/, err)
    end

    def test_one_podman_failure_for_every_session_is_reported_once
      ids = %w[20260927-084216-aaaa 20260927-084215-bbbb]
      ids.each do |id|
        session(id, subjects: ["work"])
        File.write(File.join(@shim, "broken"), "#{Shotgun::Session.volume(@repo, id)}\n", mode: "a")
      end
      records = snapshot(ids)

      out, err, status = deliver(@repo)
      assert_equal 2, status.exitstatus
      assert_empty out
      lines = err.lines(chomp: true)
      assert_equal 2, lines.size, err
      assert_match(/\Ashotgun: cannot inspect 2 sessions \(#{ids.join(", ")}\): podman volume inspect <volume> failed: .*storage is on fire.*; held back, not delivered\.\z/, lines[0])
      assert_equal records, snapshot(ids)
      assert_empty IO.popen(["git", "-C", @repo, "for-each-ref", "refs/heads/shotgun"], &:read)
    end

    def test_an_all_dirty_batch_prints_no_header_exits_2_and_creates_nothing
      id = "20260927-084215-k3f9"
      session(id, subjects: ["committed part"])
      File.write(File.join(clone(id), "unfinished.rb"), "x")
      json = unmarked(record_path(id))

      out, err, status = deliver(@repo)
      assert_equal 2, status.exitstatus
      assert_equal "", out
      assert_equal <<~ERR, without_peek(err)
        shotgun: warning: session #{id} has uncommitted changes; held back, not delivered.
        shotgun: held-back sessions keep their storage; rerun shotgun deliver after you resolve them.
      ERR
      assert_equal json, unmarked(record_path(id)), "the record is untouched"
      assert_nil ref(@repo, "refs/heads/shotgun/#{id}")
      assert_empty IO.popen(["git", "-C", @repo, "for-each-ref", "refs/shotgun-deliver"], &:read)
      assert File.exist?(File.join(clone(id), "unfinished.rb")), "the session's work is left in place"

      # committing the work in the session lets the next run deliver it
      system(*GIT, "-C", clone(id), "add", "unfinished.rb", exception: true)
      system(*GIT, "-C", clone(id), "commit", "-q", "-m", "finished", exception: true)
      out, err, status = deliver(@repo)
      assert_equal 0, status.exitstatus, err
      assert_match(/shotgun\/#{id}  2 commits  "finished"/, out)
      assert_equal true, record(id)["delivered"]
    end

    def test_one_clean_and_one_dirty_session_deliver_the_clean_one_and_exit_2
      clean = "20260927-084216-aaaa"
      dirty = "20260927-084215-bbbb"
      session(clean, subjects: ["clean work"])
      session(dirty, subjects: ["dirty work"])
      File.write(File.join(clone(dirty), "unfinished.rb"), "x")
      dirty_json = unmarked(record_path(dirty))

      out, err, status = deliver(@repo)
      assert_equal 2, status.exitstatus
      assert_equal <<~OUT, out
        → delivering agent work from 1 completed session:
            shotgun/#{clean}  1 commit  "clean work"
          delivered 1 branch to #{@repo}
      OUT
      assert_equal <<~ERR, without_peek(err)
        shotgun: warning: session #{dirty} has uncommitted changes; held back, not delivered.
        shotgun: held-back sessions keep their storage; rerun shotgun deliver after you resolve them.
      ERR
      assert_equal rev(clone(clean), "HEAD"), rev(@repo, "shotgun/#{clean}")
      assert_equal true, record(clean)["delivered"]
      assert_equal false, record(dirty)["delivered"]
      assert_equal dirty_json, unmarked(record_path(dirty)), "the held-back record is byte-identical"
      assert_nil ref(@repo, "refs/heads/shotgun/#{dirty}")
      assert File.exist?(File.join(clone(dirty), "unfinished.rb"))

      File.delete(File.join(clone(dirty), "unfinished.rb"))
      out, err, status = deliver(@repo)
      assert_equal 0, status.exitstatus, err
      assert_match(/shotgun\/#{dirty}  1 commit  "dirty work"/, out)
      assert_equal true, record(dirty)["delivered"]
    end

    def test_held_back_failed_and_clean_sessions_share_one_exit_path
      clean, planted, dirty = %w[20260927-084219-aaaa 20260927-084218-bbbb 20260927-084217-cccc]
      [clean, planted, dirty].each { |id| session(id, subjects: ["work #{id}"]) }
      File.write(File.join(clone(dirty), "wip.txt"), "x")
      system("git", "-C", @repo, "branch", "shotgun/#{planted}", @base, exception: true)

      out, err, status = deliver(@repo)
      assert_equal 2, status.exitstatus
      assert_match(/delivered 1 branch to/, out)
      lines = without_peek(err).lines(chomp: true)
      assert_match(/\Ashotgun: session #{planted}: .* already exists/, lines[0])
      assert_equal "shotgun: warning: session #{dirty} has uncommitted changes; held back, not delivered.", lines[1]
      assert_equal 3, lines.size
      assert_equal [true, false, false], [clean, planted, dirty].map { |id| record(id)["delivered"] }
    end

    # newest first: clean, dirty with commits, dirty without, clean empty, gone
    def test_dirty_sessions_are_held_back_while_the_rest_deliver_then_delivered_once_resolved
      clean, dirty, dirty_none, empty, gone = ids = %w[
        20260927-084219-aaaa 20260927-084218-bbbb 20260927-084217-cccc 20260927-084216-dddd 20260927-084215-eeee
      ]
      session(clean, subjects: ["clean work"])
      session(dirty, subjects: ["dirty work"])
      File.write(File.join(clone(dirty), "unfinished.rb"), "x")
      session(dirty_none, subjects: [])
      File.write(File.join(clone(dirty_none), "notes.txt"), "x")
      system("git", "-C", clone(dirty_none), "add", "notes.txt", exception: true)
      session(empty, subjects: [])
      File.write(File.join(clone(clean), ".git", "info", "exclude"), "build/\n")
      FileUtils.mkdir_p(File.join(clone(clean), "build"))
      File.write(File.join(clone(clean), "build", "out"), "artifact")
      session(gone, subjects: ["vanished"])
      File.delete(File.join(@shim, "volumes", Shotgun::Session.volume(@repo, gone)))
      File.write(File.join(@repo, "host-edit.txt"), "the user's own work")
      records = snapshot(ids)
      host = [File.read(File.join(@repo, ".git", "HEAD")), rev(@repo, "master")]

      2.times do |run|
        out, err, status = deliver(@repo)
        assert_equal 2, status.exitstatus
        assert_equal <<~ERR, without_peek(err)
          shotgun: warning: session #{dirty} has uncommitted changes; held back, not delivered.
          shotgun: warning: session #{dirty_none} has uncommitted changes; held back, not delivered.
          shotgun: held-back sessions keep their storage; rerun shotgun deliver after you resolve them.
        ERR
        if run.zero?
          assert_equal <<~OUT, out
            → delivering agent work from 1 completed session:
                shotgun/#{clean}  1 commit  "clean work"
              delivered 1 branch to #{@repo}
          OUT
        else
          assert_equal "", out, "nothing new to deliver, only the held-back warning"
        end
        assert_equal [true, false, false, true, true], ids.map { |id| record(id)["delivered"] }
        held = [dirty, dirty_none]
        assert_equal records.slice(*held), snapshot(ids).slice(*held), "held-back records are byte-identical"
        assert_nil ref(@repo, "refs/heads/shotgun/#{dirty}")
        assert_empty IO.popen(["git", "-C", @repo, "for-each-ref", "refs/shotgun-deliver"], &:read)
        assert File.exist?(File.join(clone(dirty), "unfinished.rb"))
        assert File.exist?(File.join(clone(dirty_none), "notes.txt"))
      end

      # resolve only the session workspaces, as a user would inside them
      File.delete(File.join(clone(dirty), "unfinished.rb"))
      system("git", "-C", clone(dirty_none), "rm", "-q", "-f", "notes.txt", exception: true)

      out, err, status = deliver(@repo)
      assert_equal 0, status.exitstatus, err
      assert_equal "", err
      assert_equal <<~OUT, out
        → delivering agent work from 1 completed session:
            shotgun/#{dirty}  1 commit  "dirty work"
          delivered 1 branch to #{@repo}
      OUT
      assert_equal rev(clone(clean), "HEAD"), rev(@repo, "shotgun/#{clean}")
      assert_equal rev(clone(dirty), "HEAD"), rev(@repo, "shotgun/#{dirty}")
      assert_equal [true] * 5, ids.map { |id| record(id)["delivered"] }
      assert_nil ref(@repo, "refs/heads/shotgun/#{dirty_none}")
      assert_empty IO.popen(["git", "-C", @repo, "for-each-ref", "refs/shotgun-deliver"], &:read)
      assert File.exist?(File.join(clone(clean), "build", "out")), "ignored artifacts stay"
      assert_equal host, [File.read(File.join(@repo, ".git", "HEAD")), rev(@repo, "master")]
      assert_equal "the user's own work", File.read(File.join(@repo, "host-edit.txt"))
    end

    def test_running_and_delivered_dirty_sessions_are_not_inspected
      running, delivered, ready = %w[20260927-084217-aaaa 20260927-084216-bbbb 20260927-084215-cccc]
      [running, delivered].each do |id|
        session(id, subjects: ["work"])
        File.write(File.join(clone(id), "wip.txt"), "x")
      end
      Shotgun::Session.write(@dir, record(delivered).merge("delivered" => true))
      File.write(File.join(@shim, "running"), "#{running}\n")
      session(ready, subjects: ["ready"])

      out, err, status = Open3.capture3(env, exe, "--yolo", "deliver", chdir: @repo)
      assert_equal 0, status.exitstatus, err
      assert_match(/shotgun\/#{ready}  1 commit  "ready"/, out)
      assert_equal [Shotgun::Session.volume(@repo, ready)], File.read(File.join(@shim, "lookups")).split
      assert_equal false, record(running)["delivered"]
    end

    def test_yolo_never_bypasses_a_hold_back
      id = "20260927-084215-k3f9"
      session(id, subjects: [])
      File.write(File.join(clone(id), "wip.txt"), "x")
      out, err, status = Open3.capture3(env, exe, "--yolo", "deliver", "--yolo", chdir: @repo)
      assert_equal 2, status.exitstatus
      assert_equal "", out
      assert_match(/^shotgun: warning: session #{id} has uncommitted changes; held back/, err)
      assert_equal false, record(id)["delivered"]
    end

    def test_uninspectable_sessions_are_reported_and_held_back_while_clean_delivers
      missing, corrupt, broken, clean = ids = %w[
        20260927-084218-aaaa 20260927-084217-bbbb 20260927-084216-cccc 20260927-084215-dddd
      ]
      session(missing, subjects: ["work"])
      FileUtils.rm_rf(File.join(clone(missing), ".git"))
      session(corrupt, subjects: [])
      File.write(File.join(clone(corrupt), ".git", "index"), "garbage")
      session(broken, subjects: ["work"])
      File.write(File.join(@shim, "broken"), "#{Shotgun::Session.volume(@repo, broken)}\n")
      session(clean, subjects: ["work"])
      records = snapshot(ids)

      out, err, status = deliver(@repo)
      assert_equal 2, status.exitstatus
      assert_match(/delivered 1 branch to/, out)
      assert_match(%r{shotgun/#{clean}  1 commit}, out)
      lines = without_peek(err).lines(chomp: true)
      assert_match(/\Ashotgun: session #{missing}: cannot inspect workspace: .*\.git is missing/, lines[0])
      assert_match(/\Ashotgun: session #{corrupt}: cannot inspect workspace: cannot check the workspace/, lines[1])
      assert_match(/\Ashotgun: session #{broken}: cannot inspect workspace: podman volume inspect .* storage is on fire/, lines[2])
      lines[0..2].each { |l| assert_match(/; held back, not delivered\.\z/, l) }
      assert_equal ["shotgun: held-back sessions keep their storage; rerun shotgun deliver after you resolve them."], lines[3..]
      refute_match(/warning|nothing to deliver/, err)
      after = snapshot(ids)
      assert_equal records.slice(missing, corrupt, broken), after.slice(missing, corrupt, broken)
      assert_equal true, record(clean)["delivered"]
      assert_equal ["shotgun/#{clean}"], IO.popen(["git", "-C", @repo, "for-each-ref", "--format=%(refname:short)", "refs/heads/shotgun"], &:read).split
      assert_empty IO.popen(["git", "-C", @repo, "for-each-ref", "refs/shotgun-deliver"], &:read)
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
      assert_match(/\Ashotgun: session #{second}: shotgun\/#{second} already exists/, err)
      assert_equal @base, rev(@repo, "shotgun/#{second}"), "a planted branch is never moved"
      assert_equal true, record(first)["delivered"]
      assert_equal false, record(second)["delivered"]
      assert_empty IO.popen(["git", "-C", @repo, "for-each-ref", "refs/shotgun-deliver"], &:read)
    end

    # A record write that fails after the branch landed must not abort the run
    # or pose as a failed delivery: every branch lands and is listed, the footer
    # counts them, and each unmarked record is reported as landed-but-pending.
    def test_failed_delivered_mark_after_a_landed_branch_is_reported_distinctly
      ids = %w[20260927-084216-aaaa 20260927-084215-bbbb]
      ids.each { |id| session(id, subjects: ["work #{id}"]) }
      File.chmod(0o500, @dir) # record writes (tmp file + rename) now fail
      begin
        skip "root ignores directory modes" if File.writable?(@dir)

        out, err, status = deliver(@repo)
        assert_equal 2, status.exitstatus, err
        assert_equal ids.map { |id| "shotgun/#{id}" }, out.scan(%r{^    (shotgun/\S+)}).flatten
        assert_match(/delivered 2 branches to #{Regexp.escape(@repo)}$/, out)
        ids.each do |id|
          assert_equal rev(clone(id), "HEAD"), rev(@repo, "shotgun/#{id}")
          assert_match(/^shotgun: session #{id}: shotgun\/#{id} landed, but its session record could not be marked delivered: /, err)
          assert_equal false, record(id)["delivered"]
        end
        refute_match(/delivery blocked/, err)
        assert_empty IO.popen(["git", "-C", @repo, "for-each-ref", "refs/shotgun-deliver"], &:read)
      ensure
        File.chmod(0o700, @dir)
      end
    end

    # Any exception out of the landing loop (here a RuntimeError from the
    # printed line, standing in for EPIPE) still reports the branches that
    # landed with their record unmarked, then propagates.
    def test_unexpected_error_still_reports_landed_but_unmarked_branches
      id = "20260927-084216-aaaa"
      session(id, subjects: ["work"])
      patch = File.join(@home, "boom.rb")
      File.write(patch, <<~RUBY)
        $LOAD_PATH.unshift(#{File.expand_path("../../lib", __dir__).inspect})
        require "shotgun"
        Shotgun::Deliver.singleton_class.prepend(Module.new { def line(*) = raise("boom") })
      RUBY
      File.chmod(0o500, @dir)
      begin
        skip "root ignores directory modes" if File.writable?(@dir)

        _out, err, status = Open3.capture3(env.merge("RUBYOPT" => "-r#{patch}"), exe, "deliver", @repo)
        refute_equal 0, status.exitstatus
        assert_match(/^shotgun: session #{id}: shotgun\/#{id} landed, but its session record could not be marked delivered: /, err)
        assert_match(/boom/, err)
        assert_equal rev(clone(id), "HEAD"), rev(@repo, "shotgun/#{id}")
      ensure
        File.chmod(0o700, @dir)
      end
    end

    # Only the first session's record write fails (a hook flips the records
    # dir read-only as that branch lands and writable again as the next one
    # does): the sessions behind it still deliver and are marked, and the one
    # failure is reported with exit 2.
    def test_one_failed_record_write_does_not_skip_the_other_clean_sessions
      skip "root ignores directory modes" if Process.uid.zero?

      first, second, = ids = %w[20260927-084216-aaaa 20260927-084215-bbbb 20260927-084214-cccc]
      ids.each { |id| session(id, subjects: ["work #{id}"]) }
      hook = File.join(@repo, ".git", "hooks", "reference-transaction")
      File.write(hook, <<~SH)
        #!/bin/sh
        [ "$1" = committed ] || exit 0
        refs=$(cat)
        case "$refs" in *refs/heads/shotgun/#{first}*) chmod 500 '#{@dir}' ;; esac
        case "$refs" in *refs/heads/shotgun/#{second}*) chmod 700 '#{@dir}' ;; esac
        exit 0
      SH
      File.chmod(0o755, hook)
      begin
        out, err, status = deliver(@repo)
        assert_equal 2, status.exitstatus, err
        assert_equal ids.map { |id| "shotgun/#{id}" }, out.scan(%r{^    (shotgun/\S+)}).flatten
        assert_match(/delivered 3 branches to #{Regexp.escape(@repo)}$/, out)
        assert_equal [false, true, true], ids.map { |id| record(id)["delivered"] }
        assert_equal 1, err.scan("could not be marked delivered").size
        assert_match(/^shotgun: session #{first}: shotgun\/#{first} landed, but its session record could not be marked delivered: /, err)
        ids.each { |id| assert_equal rev(clone(id), "HEAD"), rev(@repo, "shotgun/#{id}") }
      ensure
        File.chmod(0o700, @dir)
      end
    end

    # A branch planted as the first one lands (a racing deliver, say) fails the
    # second session only; the two behind it must still land.
    def test_one_failed_branch_does_not_block_the_other_sessions
      ids = %w[20260927-084219-aaaa 20260927-084218-bbbb 20260927-084217-cccc 20260927-084216-dddd]
      ids.each { |id| session(id, subjects: ["work #{id}"]) }
      hook = File.join(@repo, ".git", "hooks", "reference-transaction")
      File.write(hook, <<~SH)
        #!/bin/sh
        [ "$1" = committed ] || exit 0
        grep -q ' refs/heads/shotgun/#{ids[0]}$' || exit 0
        git update-ref refs/heads/shotgun/#{ids[1]} #{@base}
      SH
      File.chmod(0o755, hook)

      out, err, status = deliver(@repo)
      assert_equal 2, status.exitstatus, err
      assert_match(/\Ashotgun: session #{ids[1]}: shotgun\/#{ids[1]} already exists/, err)
      assert_equal [ids[0], ids[2], ids[3]].map { |id| "shotgun/#{id}" }, out.scan(%r{^    (shotgun/\S+)}).flatten
      assert_match(/delivered 3 branches to #{Regexp.escape(@repo)}$/, out)
      [ids[0], ids[2], ids[3]].each do |id|
        assert_equal rev(clone(id), "HEAD"), rev(@repo, "shotgun/#{id}")
        assert_equal true, record(id)["delivered"]
      end
      assert_equal @base, rev(@repo, "shotgun/#{ids[1]}"), "a planted branch is never moved"
      assert_equal false, record(ids[1])["delivered"]
      assert_empty IO.popen(["git", "-C", @repo, "for-each-ref", "refs/shotgun-deliver"], &:read)
    end

    # A branch planted at a different sha before deliver ever runs fails that
    # session in prepare; the others must still land, on this run and the next.
    def test_a_session_whose_branch_was_planted_does_not_strand_the_others
      ids = %w[20260927-084219-aaaa 20260927-084218-bbbb 20260927-084217-cccc]
      ids.each { |id| session(id, subjects: ["work #{id}"]) }
      system("git", "-C", @repo, "branch", "shotgun/#{ids[0]}", @base, exception: true)

      out, err, status = deliver(@repo)
      assert_equal 2, status.exitstatus, err
      assert_match(/\Ashotgun: session #{ids[0]}: shotgun\/#{ids[0]} already exists/, err)
            assert_equal [ids[1], ids[2]].map { |id| "shotgun/#{id}" }, out.scan(%r{^    (shotgun/\S+)}).flatten
      assert_match(/delivered 2 branches to #{Regexp.escape(@repo)}$/, out)
      assert_equal @base, rev(@repo, "shotgun/#{ids[0]}"), "a planted branch is never moved"
      assert_equal false, record(ids[0])["delivered"]
      [ids[1], ids[2]].each { |id| assert_equal true, record(id)["delivered"] }
      assert_empty IO.popen(["git", "-C", @repo, "for-each-ref", "refs/shotgun-deliver"], &:read)

      # a new session after the bad one still lands; the bad one is reported again
      session("20260927-084216-dddd", subjects: ["work d"])
      out, err, status = deliver(@repo)
      assert_equal 2, status.exitstatus, err
      assert_match(/session #{ids[0]}: .* already exists/, err)
      assert_equal ["shotgun/20260927-084216-dddd"], out.scan(%r{^    (shotgun/\S+)}).flatten
      assert_equal true, record("20260927-084216-dddd")["delivered"]
    end

    # A ref-write failure carries git/hook stderr (here multi-line, with a
    # terminal escape): every failure is one sanitized "shotgun: " line that
    # names its session's branch, after the footer.
    def test_partial_failure_lines_are_single_line_and_sanitized
      first = "20260927-084216-aaaa"
      second = "20260927-084215-bbbb"
      session(first, subjects: ["first work"])
      session(second, subjects: ["second work"])
      hook = File.join(@repo, ".git", "hooks", "reference-transaction")
      File.write(hook, <<~'SH')
        #!/bin/sh
        [ "$1" = prepared ] || exit 0
        if grep -q ' refs/heads/shotgun/20260927-084215-bbbb$'; then
          printf 'evil \033]0;pwned\007 line one\nline two\n' >&2
          exit 1
        fi
      SH
      File.chmod(0o755, hook)

      out, err, status = deliver(@repo)
      assert_equal 2, status.exitstatus, err
      assert_match(/delivered 1 branch to/, out)
      refute_match(/[\e\a]/, err)
      lines = err.lines.map(&:chomp)
      assert_equal 1, lines.size, err
      assert_match(/\Ashotgun: session #{second}: cannot create shotgun\/#{second}: .*evil \?\]0;pwned\? line one\?/, lines[0])
      assert_match(/line two/, lines[0])
    end

    def test_deliver_ignores_yolo_and_rejects_extra_args
      out, err, status = Open3.capture3(env, exe, "--yolo", "deliver", "--yolo", @repo)
      assert_equal 0, status.exitstatus, err
      assert_equal "nothing to deliver\n", out

      _out, err, status = Open3.capture3(env, exe, "deliver", @repo, "extra")
      assert_equal 2, status.exitstatus
      assert_match(/usage: .*shotgun deliver \[<repo>\] \[--clean\]/, err)
    end

    def test_clean_removes_the_volumes_of_sessions_it_delivered_and_nothing_else
      landed = "20260927-084215-aaaa"
      empty = "20260927-084216-bbbb"
      dirty = "20260927-084217-cccc"
      running = "20260927-084218-dddd"
      session(landed, subjects: ["work"])
      session(empty, subjects: [])
      session(dirty, subjects: ["wip"])
      File.write(File.join(clone(dirty), "wip.txt"), "x")
      session(running, subjects: ["busy"])
      File.write(File.join(@shim, "running"), "#{running}\n")
      state = Shotgun::Paths.state_dir_path(landed).sub(Shotgun::Paths.home, @home)
      FileUtils.mkdir_p(state)

      out, err, status = deliver(@repo, "--clean")
      assert_equal 2, status.exitstatus, err # the dirty one is held back
      assert_match(/delivered 1 branch/, out)
      removed = File.read(File.join(@shim, "removed")).split
      assert_equal [landed, empty].map { |id| record(id)["volume"] }.sort, removed.sort
      assert_match(/^  removed #{Regexp.escape(record(landed)["volume"])}$/, out)
      assert_equal true, record(landed)["delivered"], "the record stays, delivered"
      refute File.exist?(state), "its agent-state dir went too"
      assert File.exist?(File.join(@shim, "volumes", record(dirty)["volume"])), "held back: kept"
      assert File.exist?(File.join(@shim, "volumes", record(running)["volume"])), "running: kept"
    end

    def test_without_clean_no_volume_is_removed
      session("20260927-084215-aaaa", subjects: ["work"])
      _out, err, status = deliver(@repo)
      assert_equal 0, status.exitstatus, err
      refute File.exist?(File.join(@shim, "removed"))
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

    # The indented peek lines under each held-back session are covered by
    # test_a_held_back_session_gets_a_safe_peek_hint; other tests ignore them.
    # one dirty session (held back) and one whose volume is gone (empty: its
    # record gets rewritten); returns their ids
    def held_and_empty_sessions
      dirty = "20260927-084215-aaaa"
      gone = "20260927-084216-bbbb"
      session(dirty, subjects: ["work"])
      File.write(File.join(clone(dirty), "wip.txt"), "x")
      session(gone, subjects: [])
      File.delete(File.join(@shim, "volumes", record(gone)["volume"]))
      [dirty, gone]
    end

    def without_peek(err) = err.lines.grep_v(/\Ashotgun:   /).join

    def clone(id)
      File.join(@tmp, "vol-#{id}")
    end

    def record(id)
      JSON.parse(File.read(record_path(id)))
    end

    # every record file's bytes, so a refusal provably wrote nothing but the
    # "held_back" hint (stripped here; the tests for the hint assert it)
    def snapshot(ids)
      assert_equal ids.map { |id| "#{id}.json" }.sort, Dir.children(@dir).sort
      ids.to_h { |id| [id, unmarked(record_path(id))] }
    end

    def unmarked(path)
      File.binread(path).sub(",\n  \"held_back\": true", "")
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
