require "shellwords"
require_relative "../integration_helper"
require "open3"
require "fileutils"
require "tmpdir"
require "json"

# A real git-mode session commits in its volume; `shotgun deliver` then lands
# the commit on the host through podman unshare, from a volume the host user
# can't read directly.
class Shotgun::DeliverIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  def test_deliver_lands_a_sandbox_commit_as_a_host_branch
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home = File.join(tmp, "home")
      repo = sandbox_repo(File.join(tmp, "client"))
      canary = File.join(tmp, "canary")
      FileUtils.mkdir_p(home)
      git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
      system(*git, "init", "-q", "-b", "main", repo, exception: true)
      File.write(File.join(repo, ".pi-sandbox"), "git = true\n")
      system(*git, "-C", repo, "add", ".pi-sandbox", exception: true)
      system(*git, "-C", repo, "commit", "-q", "-m", "init", exception: true)
      # the user's init template may pick the branch name; compare, don't assume
      head = File.read(File.join(repo, ".git", "HEAD"))
      tip = IO.popen(["git", "-C", repo, "rev-parse", "HEAD"], &:read).strip

      # the agent also poisons its clone: none of this may run on the host
      script = <<~SH
        git commit -q --allow-empty -m 'agent work' || exit 10
        git config core.fsmonitor 'touch #{canary}'
        git config uploadpack.packObjectsHook 'touch #{canary}'
        printf '#!/bin/sh\\ntouch #{canary}\\n' > .git/hooks/reference-transaction
        chmod +x .git/hooks/reference-transaction
      SH
      out, err, status = Open3.capture3({"HOME" => home, **podman_engine_env}, exe, "--yolo", repo, "sh", "-c", script)
      assert_equal 0, status.exitstatus, out + err
      record = JSON.parse(File.read(Dir.glob(File.join(Shotgun::Session.dir(repo, home: home), "*.json")).first))
      branch = "shotgun/#{record["id"]}"

      out, err, status = Open3.capture3({"HOME" => home, **podman_engine_env}, exe, "deliver", repo)
      assert_equal 0, status.exitstatus, out + err
      assert_equal <<~OUT, out
        → delivering agent work from 1 completed session:
            #{branch}  1 commit  "agent work"
          delivered 1 branch to #{repo}
      OUT
      log, = Open3.capture2("git", "-C", repo, "log", "-1", "--format=%s", branch)
      assert_equal "agent work", log.strip
      assert_equal head, File.read(File.join(repo, ".git", "HEAD")), "nothing is checked out"
      assert_equal tip, IO.popen(["git", "-C", repo, "rev-parse", "HEAD"], &:read).strip, "the user's branch is unmoved"
      refute File.exist?(canary), "deliver ran the clone's config or hooks"
      foreign = Dir.glob(File.join(repo, ".git", "**", "*"), File::FNM_DOTMATCH)
                   .reject { |p| File.lstat(p).uid == Process.uid }
      assert_empty foreign, "everything deliver wrote in the host repo belongs to the user"

      out, err, status = Open3.capture3({"HOME" => home, **podman_engine_env}, exe, "deliver", repo)
      assert_equal 0, status.exitstatus, err
      assert_equal "nothing to deliver\n", out
    end
  end

  # podman ps only renders its --format template per row, so a template podman
  # can't execute fails only while a session container is actually up
  def test_deliver_waits_for_a_running_session_to_end
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home = File.join(tmp, "home")
      repo = sandbox_repo(File.join(tmp, "client"))
      FileUtils.mkdir_p(home)
      git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
      system(*git, "init", "-q", "-b", "main", repo, exception: true)
      File.write(File.join(repo, ".pi-sandbox"), "git = true\n")
      system(*git, "-C", repo, "add", ".pi-sandbox", exception: true)
      system(*git, "-C", repo, "commit", "-q", "-m", "init", exception: true)
      sessions = Shotgun::Session.dir(repo, home: home)
      log = File.join(tmp, "launch.log")

      pid = Process.spawn({"HOME" => home, **podman_engine_env}, exe, "--yolo", repo, "sh", "-c",
                          "git commit -q --allow-empty -m 'agent work' && touch .committed && exec sleep 300",
                          in: File::NULL, out: log, err: log)
      record = nil
      begin
        # the record is written before the container starts
        path = wait_for("session record") { Dir.glob(File.join(sessions, "*.json")).first }
        record = JSON.parse(File.read(path))
        wait_for("session container") { Shotgun::Session.running_ids.include?(record["id"]) }
        wait_for("agent commit") do
          system("podman", "exec", running_container(record["id"]), "test", "-f", "/workspace/.committed",
                 out: File::NULL, err: File::NULL)
        end

        out, err, status = Open3.capture3({"HOME" => home, **podman_engine_env}, exe, "deliver", repo)
        assert_equal 0, status.exitstatus, out + err
        assert_equal "nothing to deliver\n", out, "a running session is not delivered"
        refute system("git", "-C", repo, "rev-parse", "--verify", "-q", record["branch"], out: File::NULL)

        # .committed is only a sync sentinel; left untracked it would make
        # the session dirty and block the delivery below
        assert system("podman", "exec", running_container(record["id"]), "rm", "-f", "/workspace/.committed",
                      out: File::NULL, err: File::NULL), "remove the sentinel"
        stop_session(record["id"])
        Process.wait(pid)
        pid = nil
        out, err, status = Open3.capture3({"HOME" => home, **podman_engine_env}, exe, "deliver", repo)
        assert_equal 0, status.exitstatus, out + err
        assert_match(/#{Regexp.escape(record["branch"])}  1 commit  "agent work"/, out)
      ensure
        stop_session(record["id"]) if record
        if pid
          Process.kill("TERM", pid) rescue Errno::ESRCH
          Process.wait(pid)
        end
      end
    end
  end

  # Three real sessions: clean (with ignored build output only), committed
  # plus an untracked file, and no commits with an unstaged edit. The batch is
  # held back (clean one delivers, exit 2) until the two workspaces are resolved
  # inside their own volumes; then the dirty commit lands and the empty session
  # finishes silently.
  def test_dirty_volumes_are_held_back_until_resolved
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home, repo = git_repo(tmp)
      clean = launch(repo, home, "git commit -q --allow-empty -m 'clean work' && mkdir build && " \
                                 "echo x > build/out && echo build/ >> .git/info/exclude")
      dirty = launch(repo, home, "git commit -q --allow-empty -m 'dirty work' && echo wip > unfinished.txt")
      dirty_none = launch(repo, home, "echo more >> .pi-sandbox")
      dir = Shotgun::Session.dir(repo, home: home)
      order = Shotgun::Session.all(dir).map { |r| r["id"] } & [dirty["id"], dirty_none["id"]]
      records = snapshot(dir)
      host = host_state(repo)

      out, err, status = Open3.capture3({"HOME" => home, **podman_engine_env}, exe, "deliver", repo)
      assert_equal 2, status.exitstatus, out + err
      assert_match(/^    #{Regexp.escape(clean["branch"])}  1 commit  "clean work"$/, out)
      assert_equal [
        *order.map { |id| "shotgun: warning: session #{id} has uncommitted changes; held back, not delivered." },
        "shotgun: held-back sessions keep their storage; rerun shotgun deliver after you resolve them."
      ], err.lines(chomp: true).grep_v(/\Ashotgun:   /)
      # the printed peek command works against a real subuid-owned volume
      peek = err.lines(chomp: true).grep(/\Ashotgun:   to look at it: /).first.sub(/\A.*look at it: /, "")
      peek_out, peek_err, peek_status = Open3.capture3(*Shellwords.split(peek))
      assert peek_status.success?, peek_err
      assert_match(/unfinished\.txt|\.pi-sandbox/, peek_out)
      after = snapshot(dir)
      held = [dirty, dirty_none].map { |r| File.join(dir, "#{r["id"]}.json") }
      assert(held.all? { |h| after[h].include?('"held_back": true') }, "held-back records carry the hint")
      assert_equal records.slice(*held), unmarked(after.slice(*held)), "held-back records are untouched"
      refute system("git", "-C", repo, "rev-parse", "--verify", "-q", dirty["branch"], out: File::NULL)
      [clean, dirty, dirty_none].each { |r| assert volume?(r), "#{r["id"]}'s volume is kept" }

      # trusted test code resolves the fixtures inside their volumes
      unshare("rm", "-f", File.join(mount(dirty), "unfinished.txt"))
      unshare("sh", "-c", 'printf "git = true\n" > "$1"', "-", File.join(mount(dirty_none), ".pi-sandbox"))

      out, err, status = Open3.capture3({"HOME" => home, **podman_engine_env}, exe, "deliver", repo)
      assert_equal 0, status.exitstatus, out + err
      assert_equal "", err
      refute_match(/clean work/, out)
      assert_match(/^    #{Regexp.escape(dirty["branch"])}  1 commit  "dirty work"$/, out)
      assert_match(/delivered 1 branch to #{Regexp.escape(repo)}$/, out)
      refute system("git", "-C", repo, "rev-parse", "--verify", "-q", dirty_none["branch"], out: File::NULL)
      assert_equal [true] * 3, Shotgun::Session.all(dir).map { |r| r["delivered"] }
      assert_equal host[0], host_state(repo)[0], "nothing is checked out"
      assert_owned(repo)
      [clean, dirty, dirty_none].each { |r| assert volume?(r), "#{r["id"]}'s volume is kept after delivery" }
    end
  end

  # Hostile clones: fsmonitor, hooks and a core.worktree redirect in one,
  # which inspection must ignore; a filter driver and an include in the
  # other, which make it uninspectable. Nothing the agent planted ever runs,
  # and the clones' config and index bytes are left as they were.
  def test_inspection_runs_nothing_from_hostile_clones
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home, repo = git_repo(tmp)
      canary = File.join(tmp, "canary")
      hooked = launch(repo, home, <<~SH)
        git commit -q --allow-empty -m 'hooked work' || exit 10
        for h in post-index-change reference-transaction fsmonitor-watchman post-checkout; do
          printf '#!/bin/sh\ntouch #{canary}\n' > .git/hooks/$h && chmod +x .git/hooks/$h
        done
        git config core.fsmonitor 'touch #{canary}'
        git config core.hooksPath .git/hooks
        git config core.worktree /tmp
      SH
      filtered = launch(repo, home, <<~SH)
        echo '* filter=evil' > .gitattributes && git add .gitattributes || exit 10
        git commit -q -m 'filtered work' || exit 11
        git config filter.evil.clean 'touch #{canary}'
        git config filter.evil.smudge 'touch #{canary}'
        printf '[core]\n\tfsmonitor = touch #{canary}\n' > .git/evil.config
        git config include.path evil.config
      SH
      dir = Shotgun::Session.dir(repo, home: home)
      records = snapshot(dir)
      bytes = metadata(hooked) + metadata(filtered)
      # the poison really is in place
      assert_match(/fsmonitor = touch.*worktree = \/tmp/m, bytes[0])
      assert_match(/\[filter "evil"\].*\[include\]/m, bytes[2])

      out, err, status = Open3.capture3({"HOME" => home, **podman_engine_env}, exe, "deliver", repo)
      assert_equal 2, status.exitstatus, out + err
      assert_match(/#{Regexp.escape(hooked["branch"])}  1 commit  "hooked work"/, out)
      lines = err.lines(chomp: true)
      assert_match(/\Ashotgun: session #{filtered["id"]}: cannot inspect workspace: .*unsupported \.git\/config setting.*; held back, not delivered\.\z/, lines[0])
      assert_equal "shotgun: held-back sessions keep their storage; rerun shotgun deliver after you resolve them.", lines.last
      refute_match(/warning|#{hooked["id"]}/, err, "an ignored redirect is neither dirty nor an error")
      refute File.exist?(canary), "inspection ran the clone's config or hooks"
      filtered_path = File.join(dir, "#{filtered["id"]}.json")
      assert_includes snapshot(dir)[filtered_path], '"held_back": true'
      assert_equal records.slice(filtered_path), unmarked(snapshot(dir).slice(filtered_path)), "the held-back record is untouched"
      assert_equal bytes, metadata(hooked) + metadata(filtered), "inspection changed the clone's metadata"

      # the user drops the unsupported settings inside the session volume
      config = File.join(mount(filtered), ".git", "config")
      unshare("git", "config", "--file", config, "--remove-section", "include")
      unshare("git", "config", "--file", config, "--remove-section", "filter.evil")

      out, err, status = Open3.capture3({"HOME" => home, **podman_engine_env}, exe, "deliver", repo)
      assert_equal 0, status.exitstatus, out + err
      assert_match(/#{Regexp.escape(filtered["branch"])}  1 commit  "filtered work"/, out)
      refute_match(/hooked work/, out)
      refute File.exist?(canary), "deliver ran the clone's config or hooks"
      assert_owned(repo)
      assert volume?(hooked) && volume?(filtered), "volumes outlive delivery"
    end
  end

  # Four real sessions launched at the same moment against one repo (one agent
  # exits non-zero after committing): each gets its own record, volume and
  # branch. Delivery then has a branch planted under one session mid-batch; it
  # alone fails, the other three land, and it stays pending.
  def test_concurrent_sessions_are_independent_and_one_failed_delivery_blocks_no_one
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home, repo = git_repo(tmp)
      dir = Shotgun::Session.dir(repo, home: home)
      env = {"HOME" => home, **podman_engine_env}
      # Starts are staggered past one second: ids are second-resolution plus 16
      # random bits, so same-second launches could (rarely) collide, and equal
      # "started" stamps would leave the newest-first order to a sort tie. The
      # sessions still overlap, as each runs for several seconds.
      results = (1..4).map do |n|
        sleep 1.1 if n > 1
        Thread.new do
          script = "git commit -q --allow-empty -m 'work #{n}'#{" && exit 3" if n == 4}"
          Open3.capture3(env, exe, "--yolo", repo, "sh", "-c", script)
        end
      end.map(&:value)
      results.each_with_index do |(out, err, status), i|
        assert_equal(i == 3 ? 3 : 0, status.exitstatus, out + err)
      end

      records = Shotgun::Session.all(dir)
      assert_equal 4, records.size, "every launch wrote its own record"
      %w[id volume branch].each { |k| assert_equal 4, records.map { |r| r[k] }.uniq.size, "#{k} collided" }
      records.each { |r| assert volume?(r), "#{r["id"]} has its own volume" }
      assert_equal 1, records.map { |r| r["base"] }.uniq.size

      # delivery order is the records' own order (newest first), read back
      # rather than assumed from launch order
      ordered = records.map { |r| r["id"] }
      assert_equal ordered, ordered.sort.reverse, "staggered starts order newest first"
      victim = records.find { |r| r["id"] == ordered[1] }
      hook = File.join(repo, ".git", "hooks", "reference-transaction")
      File.write(hook, <<~SH)
        #!/bin/sh
        [ "$1" = committed ] || exit 0
        grep -q ' refs/heads/shotgun/#{ordered[0]}$' || exit 0
        git update-ref refs/heads/shotgun/#{ordered[1]} #{victim["base"]}
      SH
      File.chmod(0o755, hook)

      out, err, status = Open3.capture3(env, exe, "deliver", repo)
      assert_equal 2, status.exitstatus, out + err
      assert_match(/\Ashotgun: session #{ordered[1]}: shotgun\/#{ordered[1]} already exists/, err)
      landed = records.reject { |r| r["id"] == ordered[1] }
      landed.each do |r|
        subject, = Open3.capture2("git", "-C", repo, "log", "-1", "--format=%s", r["branch"])
        assert_match(/\Awork \d\n\z/, subject, "#{r["branch"]} holds the session's commit")
      end
      assert_equal victim["base"], IO.popen(["git", "-C", repo, "rev-parse", victim["branch"]], &:read).strip
      assert_equal 3, Shotgun::Session.all(dir).count { |r| r["delivered"] }
      assert_equal false, Shotgun::Session.all(dir).find { |r| r["id"] == ordered[1] }["delivered"]
      assert_empty IO.popen(["git", "-C", repo, "for-each-ref", "refs/shotgun-deliver"], &:read)
      assert_owned(repo)
      records.each { |r| assert volume?(r), "#{r["id"]}'s volume is kept" }
    end
  end

  # The agent commits on a side branch and switches back: deliver reads that
  # branch through the same fetch and keeps it beside the review branch.
  def test_deliver_keeps_a_branch_the_agent_switched_away_from
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home, repo = git_repo(tmp)
      tip = IO.popen(["git", "-C", repo, "rev-parse", "HEAD"], &:read).strip
      script = "git commit -q --allow-empty -m 'review work' && git switch -q -c experiment && " \
               "git commit -q --allow-empty -m 'side one' && git commit -q --allow-empty -m 'side two' && git switch -q -"
      record = launch(repo, home, script)
      branch = "shotgun/#{record["id"]}"

      out, err, status = Open3.capture3({"HOME" => home, **podman_engine_env}, exe, "deliver", repo)
      assert_equal 0, status.exitstatus, out + err
      assert_equal <<~OUT, out
        → delivering agent work from 1 completed session:
            #{branch}  1 commit  "review work"
              also kept: #{branch}-experiment  (2 commits)
          delivered 2 branches (1 extra recoverable) to #{repo}
      OUT
      log, = Open3.capture2("git", "-C", repo, "log", "--format=%s", "#{branch}..#{branch}-experiment")
      assert_equal "side two\nside one\n", log
      assert_equal tip, IO.popen(["git", "-C", repo, "rev-parse", "HEAD"], &:read).strip, "the user's branch is unmoved"
      assert_empty IO.popen(["git", "-C", repo, "for-each-ref", "refs/shotgun-deliver"], &:read)
      assert_owned(repo)
    end
  end

  # The agent leaves one unreadable branch ref: the all-branches fetch fails,
  # HEAD alone still lands through the same unshare'd upload-pack, and the
  # session stays pending.
  def test_a_broken_branch_ref_lands_the_review_branch_and_leaves_the_session_pending
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home, repo = git_repo(tmp)
      script = "git commit -q --allow-empty -m 'review work' && git switch -q -c experiment && " \
               "git commit -q --allow-empty -m 'side one' && git switch -q - && echo zzzz > .git/refs/heads/bad"
      record = launch(repo, home, script)
      branch = "shotgun/#{record["id"]}"

      out, err, status = Open3.capture3({"HOME" => home, **podman_engine_env}, exe, "deliver", repo)
      assert_equal 2, status.exitstatus, out + err
      assert_equal "shotgun: session #{record["id"]}: other branches could not be read; left undelivered\n", err
      assert_equal <<~OUT, out
        → delivering agent work from 1 completed session:
            #{branch}  1 commit  "review work"
              other branches could not be read; session left undelivered
          delivered 1 branch to #{repo}
      OUT
      again = Shotgun::Session.all(Shotgun::Session.dir(repo, home: home)).find { |r| r["id"] == record["id"] }
      refute again["delivered"], "the session stays pending"
      assert_equal "review work\n", IO.popen(["git", "-C", repo, "log", "-1", "--format=%s", branch], &:read)
      assert volume?(record), "a pending session keeps its volume"
      assert_empty IO.popen(["git", "-C", repo, "for-each-ref", "refs/shotgun-deliver"], &:read)
      assert_owned(repo)
    end
  end

  # A supervisor hands shotgun a linked worktree (its .git is a file pointing
  # into the main checkout's common dir). The session clones the worktree's
  # checked-out branch, not the main checkout's, and deliver lands the agent's
  # commit as shotgun/<id> in the shared common dir without moving either
  # checkout's HEAD or branch.
  def test_git_mode_on_a_linked_worktree_clones_its_branch_and_delivers_back
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home, main = git_repo(tmp)
      wt = sandbox_repo(File.join(tmp, "run-wt"))
      git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
      system(*git, "-C", main, "worktree", "add", "-q", "-b", "run", wt, exception: true)
      system(*git, "-C", wt, "commit", "-q", "--allow-empty", "-m", "run base", exception: true)
      assert File.file?(File.join(wt, ".git")), "the worktree's .git is a file"
      rev = ->(dir, ref = "HEAD") { IO.popen(["git", "-C", dir, "rev-parse", ref], &:read).strip }
      main_tip = rev.call(main)
      wt_tip = rev.call(wt)
      refute_equal main_tip, wt_tip

      record = launch(wt, home, <<~SH)
        set -e
        test "$(git log -1 --format=%s)" = "run base"
        test -d .git
        echo agent > work.txt
        git add work.txt
        git commit -q -m 'agent work'
      SH
      assert_equal wt, record["repo"]
      assert_equal wt_tip, record["base"], "the session starts at the worktree's HEAD"

      out, err, status = Open3.capture3({"HOME" => home, **podman_engine_env}, exe, "deliver", wt)
      assert_equal 0, status.exitstatus, out + err
      assert_match(/#{Regexp.escape(record["branch"])}  1 commit  "agent work"/, out)
      [wt, main].each do |dir|
        subject, = Open3.capture2("git", "-C", dir, "log", "-1", "--format=%s", record["branch"])
        assert_equal "agent work\n", subject, "the branch is visible from #{dir}"
      end
      assert_equal wt_tip, rev.call(wt, "#{record["branch"]}~1"), "the agent's commit sits on the worktree's tip"
      assert_equal wt_tip, rev.call(wt), "the worktree's branch is unmoved"
      assert_equal main_tip, rev.call(main), "the main checkout's branch is unmoved"
      refute File.exist?(File.join(wt, "work.txt")), "nothing is checked out"
      assert_empty IO.popen(["git", "-C", main, "for-each-ref", "refs/shotgun-deliver"], &:read)
      assert_owned(main)
    end
  end

  private

  # @return [Array(String, String)] [home, repo]: a git-mode repo, registered
  #   with sandbox_repo so teardown removes its volumes
  def git_repo(tmp)
    home = File.join(tmp, "home")
    repo = sandbox_repo(File.join(tmp, "client"))
    FileUtils.mkdir_p(home)
    git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
    system(*git, "init", "-q", "-b", "main", repo, exception: true)
    File.write(File.join(repo, ".pi-sandbox"), "git = true\n")
    system(*git, "-C", repo, "add", ".pi-sandbox", exception: true)
    system(*git, "-C", repo, "commit", "-q", "-m", "init", exception: true)
    [home, repo]
  end

  # runs script as a session to completion
  # @return [Hash] the new session's record
  def launch(repo, home, script)
    dir = Shotgun::Session.dir(repo, home: home)
    before = Shotgun::Session.all(dir).map { |r| r["id"] }
    out, err, status = Open3.capture3({"HOME" => home, **podman_engine_env}, exe, "--yolo", repo, "sh", "-c", script)
    assert_equal 0, status.exitstatus, out + err
    added = Shotgun::Session.all(dir).reject { |r| before.include?(r["id"]) }
    assert_equal 1, added.size
    added.first
  end

  # snapshot bytes without the "held_back" hint deliver adds to held-back records
  def unmarked(snap)
    snap.transform_values { |b| b.sub(",\n  \"held_back\": true", "") }
  end

  def snapshot(dir)
    Dir.glob(File.join(dir, "*.json")).sort.to_h { |p| [p, File.binread(p)] }
  end

  # refs, HEAD and the checked-out tip of the host repo
  def host_state(repo)
    [File.read(File.join(repo, ".git", "HEAD")),
     IO.popen(["git", "-C", repo, "for-each-ref", "--format=%(refname) %(objectname)"], &:read)]
  end

  def mount(record)
    out, err, status = Open3.capture3("podman", "volume", "inspect", "--format", "{{.Mountpoint}}", record["volume"])
    assert status.success?, err
    out.strip
  end

  def volume?(record)
    system("podman", "volume", "exists", record["volume"])
  end

  # the volume belongs to a subordinate uid; only podman's namespace reads it
  def unshare(*cmd)
    out, err, status = Open3.capture3("podman", "unshare", *cmd, chdir: Dir.tmpdir)
    assert status.success?, "podman unshare #{cmd.first}: #{err}"
    out
  end

  def metadata(record)
    git = File.join(mount(record), ".git")
    [unshare("cat", File.join(git, "config")), unshare("sha256sum", File.join(git, "index"))]
  end

  def assert_owned(repo)
    foreign = Dir.glob(File.join(repo, ".git", "**", "*"), File::FNM_DOTMATCH)
                 .reject { |p| File.lstat(p).uid == Process.uid }
    assert_empty foreign, "everything deliver wrote in the host repo belongs to the user"
  end


  def wait_for(what, timeout: 60)
    deadline = Time.now + timeout
    until (result = yield)
      flunk "timed out waiting for #{what}" if Time.now > deadline
      sleep 0.2
    end
    result
  end

  def running_container(id)
    IO.popen(["podman", "ps", "-q", "--filter", "label=#{Shotgun::Session::LABEL}=#{id}"], &:read).split.first
  end

  # removes the session's container whatever state the test left it in
  def stop_session(id)
    ids = IO.popen(["podman", "ps", "-aq", "--filter", "label=#{Shotgun::Session::LABEL}=#{id}"], &:read).split
    system("podman", "rm", "-f", "-t", "0", *ids, out: File::NULL, err: File::NULL) unless ids.empty?
  end
end
