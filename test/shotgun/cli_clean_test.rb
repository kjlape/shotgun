require_relative "../test_helper"
require "open3"
require "fileutils"
require "json"
require "shellwords"
require "tmpdir"
require "pty"
require "English"

module Shotgun
  # `shotgun clean` end to end through the CLI, with podman replaced by a PATH
  # shim (the same pattern as cli_deliver_test.rb): `volume inspect` answers
  # from <shim>/volumes/<name>, `ps` prints <shim>/running, `network exists`
  # checks <shim>/networks/<name>, `network ls` lists <shim>/orphans (whose
  # `network inspect` says old and unattached), `images` prints
  # <shim>/images, `secret ls` lists <shim>/secrets and `secret rm` deletes
  # from it. `volume rm` fails the run with exit 99 unless a test opts
  # in via an executable <shim>/rm-allowed — listing mode must never delete.
  # With rm allowed, a <shim>/rm-exit file makes rm exit with its code
  # instead (125 also drops the volume, as if a concurrent clean took it).
  # Every call is logged to <shim>/log.
  class CliCleanTest < Minitest::Test
    SHIM = <<~'SH'
      #!/bin/sh
      d=$(dirname "$0")
      echo "$*" >>"$d/log"
      if [ "$1" = volume ] && [ "$2" = rm ]; then
        name=$3
        if [ -x "$d/rm-allowed" ]; then
          if [ -f "$d/rm-exit" ]; then
            code=$(cat "$d/rm-exit")
            if [ "$code" = 125 ]; then rm -f "$d/volumes/$name"; echo "Error: no such volume $name" >&2
            else echo "Error: volume $name is being used" >&2; fi
            exit "$code"
          fi
          rm -f "$d/volumes/$name"; echo "$name"; exit 0
        fi
        echo "shim: volume rm must not run in this test" >&2; exit 99
      fi
      case "$1" in
        ps) cat "$d/running" 2>/dev/null; exit 0 ;;
        volume)
          for name; do :; done
          if [ -f "$d/volumes/$name" ]; then cat "$d/volumes/$name"; exit 0; fi
          echo "Error: no such volume $name" >&2; exit 125 ;;
        network)
          case "$2" in
            exists) [ -f "$d/networks/$3" ]; exit $? ;;
            ls) ls "$d/orphans" 2>/dev/null; exit 0 ;;
            inspect) echo '[{"created":"2020-01-01T00:00:00Z","containers":{}}]'; exit 0 ;;
            rm) rm -f "$d/networks/$4" "$d/orphans/$4"; exit 0 ;;
          esac ;;
        unshare) shift; exec "$@" ;;
        logs|rm) exit 0 ;;
        images) cat "$d/images" 2>/dev/null; exit 0 ;;
        secret)
          case "$2" in
            ls) ls "$d/secrets" 2>/dev/null; exit 0 ;;
            rm) [ -f "$d/secrets/$3" ] || { echo "Error: no secret with name or id \"$3\": no such secret" >&2; exit 125; }
              rm -f "$d/secrets/$3"; exit 0 ;;
          esac ;;
        untag) [ "$#" = 3 ] && [ "$2" = "$3" ] || { echo "shim: untag must name the tag twice" >&2; exit 99; }
          echo "$2" >>"$d/untagged"; exit 0 ;;
      esac
      echo "shim: unexpected podman $*" >&2; exit 99
    SH

    def setup
      @tmp = File.realpath(Dir.mktmpdir)
      @home = File.join(@tmp, "home")
      @repo = File.join(@tmp, "repo")
      @shim = File.join(@tmp, "bin")
      FileUtils.mkdir_p([@home, @repo, File.join(@shim, "volumes"), File.join(@shim, "networks"),
                         File.join(@shim, "orphans"), File.join(@shim, "secrets")])
      File.write(File.join(@shim, "podman"), SHIM)
      File.chmod(0o755, File.join(@shim, "podman"))
      @dir = Shotgun::Session.dir(@repo, home: @home)
    end

    def teardown
      FileUtils.rm_rf(@tmp)
    end

    def test_lists_every_bucket_and_deletes_nothing_without_consent
      session("20260928-090000-rrrr")
      session("20260928-080000-kkkk", delivered: true)
      session("20260928-070000-uuuu")
      session("20260928-060000-gggg", delivered: true, gone: true)
      File.write(File.join(@shim, "running"), "20260928-090000-rrrr\n")

      out, err, status = clean(@repo)
      assert_equal 2, status.exitstatus, err
      assert_equal <<~OUT, out
        1 removable volume (delivered), 1 undelivered volume, 1 session still running

        removable (delivered, not running):
            20260928-080000-kkkk  just now

        undelivered — kept unless you run clean --all (discarding may lose uncommitted work and undelivered commits):
            20260928-070000-uuuu  just now  other branches: could not be read

        running — never removed:
            20260928-090000-rrrr  just now

        session records to prune: 2
      OUT
      assert_match(/\Ashotgun: nothing removed: no terminal to confirm deletion on \(pass --yes\)/, err)
      assert File.exist?(record_path("20260928-060000-gggg")), "nothing pruned"
      assert File.exist?(File.join(@shim, "volumes", volume("20260928-080000-kkkk"))), "nothing deleted"
    end

    # The undelivered row names the clone's other branches, read through
    # ls-remote on the vetted upload-pack path: nothing lands in the host repo.
    def test_undelivered_rows_name_other_branches_without_touching_the_host_repo
      system("git", "-C", @repo, "init", "-q", "-b", "master", exception: true)
      git(@repo, "commit", "-q", "--allow-empty", "-m", "host")
      id = "20260928-070000-bbbb"
      clone = make_clone(id)
      before = host_state

      out, err, status = clean(@repo, "--dry-run")
      assert_equal 0, status.exitstatus, err
      assert_match(/^undelivered — kept unless you run clean --all.*\n    #{id}  just now  other branches: experiment$/, out)
      out, err, status = clean(@repo, "--all", "--dry-run")
      assert_equal 0, status.exitstatus, err
      assert_match(/^undelivered — removed by --all.*\n    #{id}  just now  other branches: experiment$/, out)
      assert_equal before, host_state
      assert File.directory?(clone)
    end

    def test_a_clone_with_a_commondir_redirect_says_the_branches_could_not_be_read
      id = "20260928-070000-cccc"
      clone = make_clone(id)
      File.write(File.join(clone, ".git", "commondir"), File.join(@tmp, "elsewhere"))

      out, err, status = clean(@repo, "--dry-run")
      assert_equal 0, status.exitstatus, err
      assert_match(/^    #{id}  just now  other branches: could not be read$/, out)
    end

    def test_rows_of_delivered_sessions_carry_no_branch_note
      make_clone("20260928-070000-dddd", delivered: true)
      out, err, status = clean(@repo, "--dry-run")
      assert_equal 0, status.exitstatus, err
      refute_match(/other branches/, out)
    end

    def test_no_sessions_prints_nothing_to_clean
      out, err, status = clean(@repo)
      assert_equal 0, status.exitstatus, err
      assert_equal "nothing to clean\n", out
    end

    def test_yes_removes_the_safe_set_and_keeps_running_and_undelivered_sessions
      session("20260928-090000-rrrr")
      session("20260928-080000-kkkk", delivered: true)
      session("20260928-070000-uuuu")
      session("20260928-060000-gggg", gone: true)
      File.write(File.join(@shim, "running"), "20260928-090000-rrrr\n")
      File.write(File.join(@dir, "20260928-080000-kkkk.exit"), "{}\n")
      File.write(File.join(@dir, "20260928-080000-kkkk.stop"), "stop\n")
      allow_shim_rm

      out, err, status = clean(@repo, "--yes")
      assert_equal 0, status.exitstatus, err
      assert_match(/^  removed volume #{Regexp.quote(volume("20260928-080000-kkkk"))}$/, out)
      assert_match(/^  removed session record 20260928-080000-kkkk$/, out)
      assert_match(/^  removed session record 20260928-060000-gggg$/, out)
      assert_match(/^removed 1 volume, 2 session records$/, out)
      refute File.exist?(File.join(@shim, "volumes", volume("20260928-080000-kkkk")))
      %w[json exit stop].each { |ext| refute File.exist?(File.join(@dir, "20260928-080000-kkkk.#{ext}")), ext }
      refute File.symlink?(index_path("20260928-080000-kkkk")), "its index link went with it"
      refute Shotgun::Session.taken?("20260928-080000-kkkk", home: @home)
      assert File.exist?(record_path("20260928-090000-rrrr")), "running: kept"
      assert File.symlink?(index_path("20260928-090000-rrrr"))
      assert File.exist?(record_path("20260928-070000-uuuu")), "undelivered: kept"
      assert File.exist?(File.join(@shim, "volumes", volume("20260928-070000-uuuu")))

      out, _err, status = clean(@repo, "--yes")
      assert_equal 0, status.exitstatus
      refute_match(/^ *removed/, out, "a second run has nothing left to remove")
    end

    def test_a_volume_no_agent_ran_in_is_removable_without_delivery
      session("20260928-070000-nnnn")
      Shotgun::Lifecycle.write_exit(@dir, "20260928-070000-nnnn",
                                    Shotgun::Lifecycle.exit_record(code: 3, reason: "launch_failed", message: "pull"))
      allow_shim_rm

      out, err, status = clean(@repo, "--dry-run")
      assert_equal 0, status.exitstatus, err
      assert_match(/^    20260928-070000-nnnn  just now  never started$/, out)
      out, err, status = clean(@repo, "--yes")
      assert_equal 0, status.exitstatus, err
      assert_match(/removed 1 volume, 1 session record/, out)
    end

    # The launcher was SIGKILLed after the agent committed and the container
    # is gone: `shotgun stop` writes the exit record, which can't say no
    # agent ran, so clean keeps the undelivered volume.
    def test_a_volume_whose_exit_record_stop_wrote_is_kept_without_all
      id = "20260928-070000-ssss"
      rec = session(id)
      dead = Process.spawn("true")
      Process.wait(dead)
      Shotgun::Session.write(@dir, rec.merge("pid" => dead))
      out, err, status = Open3.capture3(env, exe, "stop", id)
      assert_equal 0, status.exitstatus, err
      assert_equal "stopped session #{id}\n", out
      assert_equal "stopped", Shotgun::Lifecycle.read_exit(@dir, id)["reason"]
      allow_shim_rm

      out, err, status = clean(@repo, "--yes")
      assert_equal 0, status.exitstatus, err
      assert_match(/^undelivered/, out)
      assert File.exist?(File.join(@shim, "volumes", volume(id))), "possible work: kept without --all"
      assert File.exist?(record_path(id))
    end

    def test_workspace_and_dry_run_records_are_pruned_but_a_starting_session_is_not
      workspace("20260928-050000-wwww")
      workspace("20260928-040000-dddd", exit: Shotgun::Lifecycle.exit_record(code: 0, reason: "dry_run"))
      starting = workspace("20260928-030000-ssss", exit: nil)
      starting["pid"] = Process.pid # this test is the "launcher": alive, no exit record
      Shotgun::Session.write(@dir, starting)

      out, err, status = clean(@repo, "--yes")
      assert_equal 0, status.exitstatus, err
      assert_match(/^    20260928-030000-ssss  just now  starting$/, out)
      assert_match(/^session records to prune: 2 \(1 from dry runs\)$/, out)
      refute File.exist?(record_path("20260928-050000-wwww"))
      refute File.exist?(record_path("20260928-040000-dddd"))
      assert File.exist?(record_path("20260928-030000-ssss"))
    end

    def test_dry_run_changes_nothing_even_with_yes
      session("20260928-080000-kkkk", delivered: true)
      out, err, status = clean(@repo, "--dry-run", "--yes")
      assert_equal 0, status.exitstatus, err
      assert_match(/^dry run: would remove 1 volume, 1 session record$/, out)
      assert File.exist?(File.join(@shim, "volumes", volume("20260928-080000-kkkk")))
      assert File.exist?(record_path("20260928-080000-kkkk"))
      refute_match(/volume rm/, File.read(File.join(@shim, "log")))
    end

    def test_json_reports_the_plan_and_the_outcome
      session("20260928-080000-kkkk", delivered: true)
      session("20260928-070000-uuuu")
      out, err, status = clean(@repo, "--dry-run", "--json")
      assert_equal 0, status.exitstatus, err
      report = JSON.parse(out)
      assert_equal 1, report["schema"]
      assert_equal @repo, report["repo"]
      assert_equal "dry_run", report["outcome"]
      assert_equal [%w[volume delivered], %w[record ended]], report["actions"].map { |a| [a["kind"], a["reason"]] }
      assert_equal [{"kind" => "volume", "target" => volume("20260928-070000-uuuu"),
                     "session_id" => "20260928-070000-uuuu", "repo" => @repo, "reason" => "undelivered"}], report["kept"]

      allow_shim_rm
      out, err, status = clean(@repo, "--yes", "--json")
      assert_equal 0, status.exitstatus, err
      report = JSON.parse(out)
      assert_equal "removed", report["outcome"]
      assert(report["actions"].all? { |a| a["done"] == true })

      out, = clean(@repo, "--json")
      assert_equal "nothing", JSON.parse(out)["outcome"], "only the undelivered volume is left, and it is kept"
    end

    def test_an_ended_sessions_signing_key_copy_is_listed_and_removed
      session("20260928-080000-kkkk", delivered: true)
      session("20260928-090000-rrrr")
      File.write(File.join(@shim, "running"), "20260928-090000-rrrr\n")
      %w[20260928-080000-kkkk 20260928-090000-rrrr].each { |id| File.write(File.join(@shim, "secrets", "shotgun-signing-#{id}"), "") }

      out, err, status = clean(@repo, "--dry-run", "--json")
      assert_equal 0, status.exitstatus, err
      secrets = JSON.parse(out)["actions"].select { |a| a["kind"] == "signing_secret" }
      assert_equal [{"kind" => "signing_secret", "target" => "shotgun-signing-20260928-080000-kkkk",
                     "session_id" => "20260928-080000-kkkk", "repo" => @repo, "reason" => "ended"}], secrets,
                   "never a running session's"
      out, = clean(@repo, "--dry-run")
      assert_match(/^signing key copies to remove: 20260928-080000-kkkk$/, out)
      assert_match(/^dry run: would remove 1 volume, 1 signing key copy, 1 session record$/, out)

      allow_shim_rm
      _out, err, status = clean(@repo, "--yes")
      assert_equal 0, status.exitstatus, err
      assert_equal ["shotgun-signing-20260928-090000-rrrr"], Dir.children(File.join(@shim, "secrets"))
    end

    def test_json_without_consent_is_refused
      session("20260928-080000-kkkk", delivered: true)
      out, err, status = clean(@repo, "--json")
      assert_equal 2, status.exitstatus
      assert_equal "refused", JSON.parse(out)["outcome"]
      assert_match(/nothing removed/, err)
    end

    def test_all_is_never_yes_able_without_a_terminal
      session("20260928-070000-uuuu")
      allow_shim_rm

      out, err, status = clean(@repo, "--all", "--yes")
      assert_equal 2, status.exitstatus, err
      assert_match(/undelivered — removed by --all \(may lose uncommitted work/, out)
      assert_match(/nothing removed: --all needs a terminal to confirm on/, err)
      assert File.exist?(File.join(@shim, "volumes", volume("20260928-070000-uuuu"))), "nothing was deleted"
    end

    def test_all_removes_undelivered_work_after_a_yes_on_a_terminal
      session("20260928-070000-uuuu")
      allow_shim_rm

      out, _err, status = pty_clean("y\n", "--all", "--yes")
      assert_equal 0, status.exitstatus, out
      assert_match(/Remove 1 volume, 1 session record \(1 undelivered session: may lose uncommitted work and undelivered commits\)\? \[y\/N\]/, out)
      refute File.exist?(File.join(@shim, "volumes", volume("20260928-070000-uuuu")))
      refute File.exist?(record_path("20260928-070000-uuuu"))
    end

    def test_removes_after_a_yes_and_keeps_after_a_no_on_a_terminal
      session("20260928-080000-kkkk", delivered: true)
      allow_shim_rm

      out, _err, status = pty_clean("n\n")
      assert_equal 0, status.exitstatus
      assert_match(/kept 1 volume, 1 session record/, out)
      assert File.exist?(File.join(@shim, "volumes", volume("20260928-080000-kkkk")))

      out, _err, status = pty_clean("y\n")
      assert_equal 0, status.exitstatus
      assert_equal 1, out.scan("removed volume #{volume("20260928-080000-kkkk")}").size, out
      refute File.exist?(File.join(@shim, "volumes", volume("20260928-080000-kkkk")))
    end

    def test_a_volume_already_gone_counts_as_removed
      session("20260928-080000-kkkk", delivered: true)
      allow_shim_rm
      File.write(File.join(@shim, "rm-exit"), "125")

      out, err, status = clean(@repo, "--yes")
      assert_equal 0, status.exitstatus, err
      assert_match(/removed 1 volume, 1 session record\s*\z/, out)
    end

    def test_a_failed_removal_keeps_the_record_and_exits_2
      session("20260928-080000-kkkk", delivered: true)
      allow_shim_rm
      File.write(File.join(@shim, "rm-exit"), "2")

      out, err, status = clean(@repo, "--yes")
      assert_equal 2, status.exitstatus, out
      assert_match(/shotgun: volume \S+: podman volume rm \S+ failed/, err)
      assert_match(/shotgun: session record 20260928-080000-kkkk: kept: the session's volume was not removed/, err)
      refute_match(/usage:/, err)
      assert_match(/^removed nothing$/, out)
      assert File.exist?(record_path("20260928-080000-kkkk"))
    end

    def test_an_ended_sessions_egress_network_and_state_dir_go_with_it
      rec = workspace("20260928-050000-eeee")
      rec["egress"] = {"enabled" => true, "network" => "shotgun-egress-0badf00d"}
      Shotgun::Session.write(@dir, rec)
      File.write(File.join(@shim, "networks", "shotgun-egress-0badf00d"), "")
      state = File.join(@home, Shotgun::Paths::STATE_ROOT, "20260928-050000-eeee")
      FileUtils.mkdir_p(state)

      out, err, status = clean(@repo, "--yes")
      assert_equal 0, status.exitstatus, err
      assert_match(/egress leftovers to remove: shotgun-egress-0badf00d/, out)
      assert_match(/agent-state dirs to remove: 20260928-050000-eeee/, out)
      assert_match(/^removed 1 egress network, 1 agent-state dir, 1 session record$/, out)
      refute File.exist?(File.join(@shim, "networks", "shotgun-egress-0badf00d"))
      refute File.exist?(state)
    end

    def test_session_scope_touches_only_that_session
      session("20260928-080000-kkkk", delivered: true)
      session("20260928-080001-llll", delivered: true)
      allow_shim_rm

      out, err, status = Open3.capture3(env, exe, "clean", "--session", "20260928-080000-kkkk", "--yes")
      assert_equal 0, status.exitstatus, err
      assert_match(/removed 1 volume, 1 session record/, out)
      assert File.exist?(File.join(@shim, "volumes", volume("20260928-080001-llll")))

      _out, err, status = Open3.capture3(env, exe, "clean", "--session", "nope", "--yes")
      assert_equal 2, status.exitstatus
      assert_match(/no session nope/, err)
    end

    def test_everywhere_sweeps_orphans_and_redundant_image_tags
      other = File.join(@tmp, "other")
      FileUtils.mkdir_p(other)
      rec = Shotgun::Session.workspace_record(other, id: "20260928-010000-oooo")
      Shotgun::Session.claim(Shotgun::Session.dir(other, home: @home), rec)
      orphan = File.join(@home, Shotgun::Paths::STATE_ROOT, "20260101-000000-zzzz")
      orphan_files = File.join(@home, Shotgun::Paths::SESSION_FILES_ROOT, "20260101-000000-zzzz")
      FileUtils.mkdir_p([orphan, orphan_files])
      index = File.join(Shotgun::Session.root(@home), Shotgun::Session::INDEX)
      FileUtils.mkdir_p(index)
      File.symlink("../shotgun-gone-000000/ghost.json", File.join(index, "ghost"))
      File.write(File.join(@shim, "orphans", "shotgun-egress-deadbeef"), "")
      File.write(File.join(@shim, "secrets", "shotgun-signing-20260101-000000-yyyy"), "")
      File.write(File.join(@shim, "secrets", "unrelated-secret"), "")
      # the repo still builds from a containerfile: its tag stays; two tags
      # of unknown repos on one image: one stays, one goes
      File.write(File.join(@repo, ".pi-sandbox"), "containerfile = \"Containerfile\"\n")
      approvals = File.join(@home, ".config", "shotgun", "approvals.json")
      FileUtils.mkdir_p(File.dirname(approvals))
      File.write(approvals, JSON.generate(@repo => {}))
      mine = Shotgun::Images.repo_image(@repo)
      File.write(File.join(@shim, "images"), <<~IMAGES)
        #{mine} sha256:aaa
        localhost/shotgun-repo-111111:repo sha256:bbb
        localhost/shotgun-repo-222222:repo sha256:bbb
        localhost/shotgun-agent:latest sha256:ccc
        <none>:<none> sha256:ddd
      IMAGES

      out, err, status = Open3.capture3(env, exe, "clean", "--everywhere", "--dry-run", "--json")
      assert_equal 0, status.exitstatus, err
      report = JSON.parse(out)
      assert_equal true, report["everywhere"]
      planned = report["actions"].map { |a| [a["kind"], a["target"], a["reason"]] }
      assert_includes planned, ["record", File.join(Shotgun::Session.dir(other, home: @home), "20260928-010000-oooo.json"), "ended"]
      assert_includes planned, ["state_dir", orphan, "orphan"]
      assert_includes planned, ["session_files", orphan_files, "orphan"]
      assert_includes planned, ["index", File.join(index, "ghost"), "dangling"]
      assert_includes planned, ["egress", "shotgun-egress-deadbeef", "orphan"]
      assert_includes planned, ["signing_secret", "shotgun-signing-20260101-000000-yyyy", "orphan"]
      refute(planned.any? { |_k, target, _r| target == "unrelated-secret" })
      tags = report["actions"].select { |a| a["kind"] == "image_tag" }.map { |a| [a["target"], a["reason"]] }
      assert_equal [["localhost/shotgun-repo-222222:repo", "duplicate"]], tags
      assert_includes report["kept"].map { |k| [k["target"], k["reason"]] }, [mine, "current"]

      _out, err, status = Open3.capture3(env, exe, "clean", "--everywhere", "--yes")
      assert_equal 0, status.exitstatus, err
      assert_equal ["localhost/shotgun-repo-222222:repo"], File.read(File.join(@shim, "untagged")).split
      refute File.exist?(orphan)
      refute File.symlink?(File.join(index, "ghost"))
      refute File.exist?(File.join(@shim, "orphans", "shotgun-egress-deadbeef"))
      assert_equal ["unrelated-secret"], Dir.children(File.join(@shim, "secrets"))
    end

    def test_defaults_to_the_current_directory
      session("20260928-080000-kkkk", delivered: true)
      out, err, status = Open3.capture3(env, exe, "clean", chdir: @repo)
      assert_equal 2, status.exitstatus, err
      assert_match(/removable \(delivered, not running\):/, out)
      assert_match(/nothing removed/, err)
    end

    def test_rejects_bad_arguments_and_ignores_yolo
      session("20260928-080000-kkkk", delivered: true)

      _out, err, status = Open3.capture3(env, exe, "clean", @repo, "extra")
      assert_equal 2, status.exitstatus
      assert_match(/usage: .*shotgun clean \[<repo>\|--everywhere\|--session <id>\] \[--all\] \[--yes\]/, err)
      _out, err, status = Open3.capture3(env, exe, "clean", @repo, "--everywhere")
      assert_equal 2, status.exitstatus
      assert_match(/one of: a repo directory, --everywhere, --session <id>/, err)
      _out, err, status = Open3.capture3(env, exe, "clean", "--force")
      assert_equal 2, status.exitstatus
      assert_match(/unknown option --force/, err)

      out, err, status = Open3.capture3(env, exe, "--yolo", "clean", "--yolo", @repo)
      # --yolo is no consent: still refused without a terminal
      assert_equal 2, status.exitstatus, err
      assert_match(/removable \(delivered, not running\):/, out)
      assert_match(/nothing removed/, err)
      assert File.exist?(record_path("20260928-080000-kkkk")), "listing never changes a record"
    end

    private

    # a git-mode session record (claimed, so it has its index link); its
    # volume exists in the shim unless gone:
    def session(id, delivered: false, gone: false)
      rec = Shotgun::Session.new_record(@repo, id: id, base: "a" * 40)
      rec["delivered"] = delivered
      File.write(File.join(@shim, "volumes", rec["volume"]), "/vol/#{id}") unless gone
      Shotgun::Session.claim(@dir, rec, redraw: false)
    end

    # a workspace (non-git) session record with its exit record (none when
    # exit is nil)
    def workspace(id, exit: Shotgun::Lifecycle.exit_record(code: 0, reason: "agent_exited", container_id: "c0ffee"))
      rec = Shotgun::Session.workspace_record(@repo, id: id)
      Shotgun::Session.claim(@dir, rec, redraw: false)
      Shotgun::Lifecycle.write_exit(@dir, id, exit) if exit
      rec
    end

    # a real clone (HEAD on shotgun/<id>, `experiment` past the base,
    # `master` at it) as the session's volume mountpoint
    def make_clone(id, delivered: false)
      clone = File.join(@tmp, "clone-#{id}")
      system("git", "init", "-q", "-b", "master", clone, exception: true)
      git(clone, "commit", "-q", "--allow-empty", "-m", "base")
      base = `git -C #{Shellwords.escape(clone)} rev-parse HEAD`.strip
      git(clone, "checkout", "-q", "-b", "shotgun/#{id}")
      git(clone, "checkout", "-q", "-b", "experiment")
      git(clone, "commit", "-q", "--allow-empty", "-m", "work")
      git(clone, "checkout", "-q", "shotgun/#{id}")
      rec = Shotgun::Session.new_record(@repo, id: id, base: base)
      rec["delivered"] = delivered
      File.write(File.join(@shim, "volumes", rec["volume"]), clone)
      Shotgun::Session.claim(@dir, rec, redraw: false)
      clone
    end

    def git(dir, *args)
      system("git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "-C", dir, *args, exception: true)
    end

    def host_state
      [`git -C #{Shellwords.escape(@repo)} count-objects -v`, `git -C #{Shellwords.escape(@repo)} for-each-ref`]
    end

    def record_path(id)
      File.join(@dir, "#{id}.json")
    end

    def index_path(id)
      File.join(Shotgun::Session.root(@home), Shotgun::Session::INDEX, id)
    end

    # this repo's shimmed volume name for a session id
    def volume(id)
      Shotgun::Session.volume(@repo, id)
    end

    # let the shim's volume rm succeed (it deletes the placeholder file, like
    # a real podman volume rm would)
    def allow_shim_rm
      File.write(File.join(@shim, "rm-allowed"), "")
      File.chmod(0o755, File.join(@shim, "rm-allowed"))
    end

    def clean(*args)
      Open3.capture3(env, exe, "clean", *args)
    end

    # clean with a real pty, so confirm sees input.tty? and asks; the answer
    # is written to the pty's stdin. The pty echoes typed input, so callers
    # match with regexes, not exact output. Stdout and stderr are both the
    # pty. Runs from inside the repo, like a user would.
    # (PTY.spawn takes no env hash here, hence the sh -c wrapper.)
    def pty_clean(answer, *args)
      command = "cd #{Shellwords.escape(@repo)} && HOME=#{Shellwords.escape(@home)} PATH=#{Shellwords.escape("#{@shim}:#{ENV.fetch('PATH')}")} " \
                "exec #{Shellwords.escape(exe)} clean #{args.map { |a| Shellwords.escape(a) }.join(' ')}"
      out = +""
      PTY.spawn("/bin/sh", "-c", command) do |r, w, pid|
        w.write(answer)
        w.close
        begin
          loop { out << r.readpartial(4096) }
        rescue Errno::EIO, EOFError
          nil
        end
        Process.wait(pid)
      end
      [out.gsub("\r\n", "\n"), "", $CHILD_STATUS]
    end

    def env
      { "HOME" => @home, "PATH" => "#{@shim}:#{ENV.fetch("PATH")}" }
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
