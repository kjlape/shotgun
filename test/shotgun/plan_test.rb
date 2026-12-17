require_relative "../test_helper"
require "fileutils"
require "json"
require "tmpdir"
require_relative "../signing_helper"

class Shotgun::PlanTest < Minitest::Test
  FIXTURES = File.expand_path("../fixtures", __dir__)

  def test_profile_table
    {
      "plain-repo" => "repo",
      "compose-repo" => "compose",
      "gui-repo" => "gui",
      "gui-compose-repo" => "gui-compose",
      "pinned-repo" => "compose",
      "cargo-gui-repo" => "gui",
      "cargo-gui-table-repo" => "gui",
      "cargo-cli-repo" => "repo",
      "dockerfile-repo" => "repo",
      "dockerfile-compose-repo" => "compose"
    }.each do |fixture, expected|
      # the gui profiles need a Wayland socket name; a fake one keeps this
      # passing in a headless shell
      with_env("WAYLAND_DISPLAY" => "wayland-0", "XDG_RUNTIME_DIR" => "/run/user/1000") do
        plan = Shotgun::Plan.for(File.join(FIXTURES, fixture), [])
        assert_equal expected, plan.profile, fixture
      end
    end
  end

  # repo and gui run nothing setuid, so the sandbox gets no capability and no
  # way to gain one, whatever the agent; compose and gui-compose need setuid
  # newuidmap for the nested engine and must never get either flag.
  def test_privilege_hardening_per_profile_and_agent
    hardened = ->(plan) do
      flags = plan.argv[0...plan.argv.index(Shotgun::Launch::DEFAULT_IMAGE)]
      [flags.include?("--cap-drop=all"), flags.each_cons(2).include?(["--security-opt", "no-new-privileges"])]
    end
    with_env("WAYLAND_DISPLAY" => "wayland-0", "XDG_RUNTIME_DIR" => "/run/user/1000") do
      Shotgun::Agent::BUILTIN.each_key do |agent|
        {"plain-repo" => true, "gui-repo" => true, "compose-repo" => false, "gui-compose-repo" => false}.each do |fixture, on|
          plan = Shotgun::Plan.for(File.join(FIXTURES, fixture), [], agent: agent)
          assert_equal [on, on], hardened.(plan), "#{fixture} --agent #{agent}"
          refute_match(/cap-drop|no-new-priv/, plan.argv.join(" "), fixture) unless on
        end
      end
      # a compose repo narrowed to repo is the repo profile, and so is git mode
      assert_equal [true, true], hardened.(Shotgun::Plan.for(File.join(FIXTURES, "compose-repo"), [], profile_flag: "repo"))
    end
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      with_env("HOME" => File.join(tmp, "home")) do
        assert_equal [true, true], hardened.(Shotgun::Plan.for(git_fixture(tmp), [], git_flag: true))
      end
    end
  end

  def test_repo_argv_shape
    plan = Shotgun::Plan.for(File.join(FIXTURES, "plain-repo"), ["echo", "hi"])
    assert_equal "podman", plan.argv.first
    assert_includes plan.argv, "/workspace"
    assert plan.argv.include?("echo")
  end

  def test_compose_argv_includes_nested_engine
    plan = Shotgun::Plan.for(File.join(FIXTURES, "compose-repo"), [])
    assert_includes plan.argv, "DOCKER_HOST=unix:/run/user/dev/podman/podman.sock"
    assert_includes plan.argv, "/dev/fuse"
  end

  def test_summary_order_and_consistency
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      with_env("HOME" => File.join(tmp, "home")) do
        plan = Shotgun::Plan.for(File.join(FIXTURES, "plain-repo"), [], session_id: "s1")
        assert_equal [
          "detected profile: repo",
          "backend: podman (rootless)",
          "session: s1",
          "mounting: #{File.expand_path(File.join(FIXTURES, "plain-repo"))} → /workspace",
          Shotgun::Egress.summary_lines(nil).first,
          Shotgun::Limits.summary_line(Shotgun::Limits.resolve),
          "agent state: #{Shotgun::Slug.state_volume(File.expand_path(File.join(FIXTURES, "plain-repo")))}",
          "approvals: off",
          "launching agent…"
        ], plan.summary
        # consistency: values used in summary appear in argv
        assert_includes plan.argv.join(" "), Shotgun::Slug.state_volume(File.expand_path(File.join(FIXTURES, "plain-repo")))
        assert_includes plan.argv.join(" "), "/workspace"
      end
    end
  end

  def test_forwards_vetted_agent_config_read_only_in_every_profile
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home = File.join(tmp, "home")
      agent = File.join(home, ".pi", "agent")
      FileUtils.mkdir_p(agent)
      File.write(File.join(agent, "models.json"), "{}")
      skills = File.join(home, ".agents", "skills")
      FileUtils.mkdir_p(skills)
      target = File.join(home, "dev", "dotfiles", "skills", "omarchy")
      FileUtils.mkdir_p(target)
      File.symlink(target, File.join(skills, "omarchy"))
      repo = File.join(tmp, "repo")
      FileUtils.mkdir_p(repo)
      bind = "#{target}:/home/dev/.agents/skills/omarchy:ro"

      with_env("HOME" => home, "WAYLAND_DISPLAY" => "wayland-0", "XDG_RUNTIME_DIR" => "/run/user/1000") do
        Shotgun::PROFILES.each do |profile|
          File.write(File.join(repo, ".pi-sandbox"), %(profile = "#{profile}"\n))
          plan = Shotgun::Plan.for(repo, [])
          assert_equal profile, plan.profile, profile
          assert plan.argv.include?(bind), profile
          # never the host's sessions, npm, or trust — those live on the state volume
          refute(plan.argv.join(" ").include?("/sessions") ||
            plan.argv.join(" ").include?("/npm") ||
            plan.argv.join(" ").include?("trust.json"), profile)
          assert_includes plan.summary, "forwarding (read-only): ~/.pi/agent/models.json, ~/.agents/skills (1)", profile
          assert_includes plan.summary, "skipping ~/.pi/agent/auth.json: does not exist on the host", profile
        end
      end
    end
  end

  def test_named_image_flows_to_argv_summary_and_plan
    Dir.mktmpdir do |tmp|
      repo = File.join(tmp, "repo")
      Dir.mkdir(repo)
      FileUtils.touch File.join(repo, "Gemfile")
      File.write File.join(repo, ".pi-sandbox"), "image = \"quay.io/me/rust-dev:latest\"\n"
      plan = Shotgun::Plan.for(repo, ["echo", "hi"], running: -> { [] })
      assert_equal "quay.io/me/rust-dev:latest", plan.image
      assert_includes plan.argv, "quay.io/me/rust-dev:latest"
      assert_equal ["echo", "hi"], plan.argv.last(2)
      assert_equal "detected profile: repo", plan.summary.first
      assert_equal "image: quay.io/me/rust-dev:latest", plan.summary[2]
      # no command args: the named image is the argv tail
      bare = Shotgun::Plan.for(repo, [], running: -> { [] })
      assert_equal "quay.io/me/rust-dev:latest", bare.argv.last
    end
  end

  def test_named_image_reaches_compose_argv
    Dir.mktmpdir do |tmp|
      repo = File.join(tmp, "repo")
      Dir.mkdir(repo)
      FileUtils.touch File.join(repo, "Gemfile")
      File.write File.join(repo, ".pi-sandbox"), "profile = \"compose\"\nimage = \"localhost/foo:1\"\n"
      plan = Shotgun::Plan.for(repo, [], running: -> { [] })
      assert_includes plan.argv, "localhost/foo:1"
      assert_includes plan.summary, "image: localhost/foo:1"
    end
  end

  def test_no_image_keys_leave_argv_and_summary_unchanged
    Dir.mktmpdir do |tmp|
      repo = File.join(tmp, "repo")
      Dir.mkdir(repo)
      FileUtils.touch File.join(repo, "Gemfile")
      before = Shotgun::Plan.for(repo, ["echo", "hi"], session_id: "same", running: -> { [] })
      File.write File.join(repo, ".pi-sandbox"), "image = \"\"\ncontainerfile = \"\"\n"
      after = Shotgun::Plan.for(repo, ["echo", "hi"], session_id: "same", running: -> { [] })
      assert_equal before.argv, after.argv
      assert_equal before.summary, after.summary
      assert_nil after.image
    end
  end

  def test_refuses_home_as_repo
    error = assert_raises(Shotgun::Error) { Shotgun::Plan.for(ENV["HOME"], []) }
    assert_match(/home directory/, error.message)
  end

  def test_refuses_root_and_home_ancestors_as_repo
    ["/", File.dirname(File.expand_path(ENV["HOME"]))].each do |dir|
      error = assert_raises(Shotgun::Error, dir) { Shotgun::Plan.for(dir, []) }
      assert_match(/ancestor of the home directory/, error.message)
    end
  end

  def test_refuses_symlink_to_home_as_repo
    Dir.mktmpdir do |tmp|
      link = File.join(tmp, "repo")
      File.symlink(ENV["HOME"], link)
      error = assert_raises(Shotgun::Error) { Shotgun::Plan.for(link, []) }
      assert_match(/home directory/, error.message)
    end
  end

  def test_whitelisted_paths_are_mounted_in_every_profile
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home = File.join(tmp, "home")
      FileUtils.mkdir_p(File.join(home, ".bundle"))
      repo = File.join(tmp, "repo")
      FileUtils.mkdir_p(repo)
      bind = "#{home}/.bundle:/home/dev/.bundle:z"
      with_env("HOME" => home, "WAYLAND_DISPLAY" => "wayland-0", "XDG_RUNTIME_DIR" => "/run/user/1000") do
        Shotgun::PROFILES.each do |profile|
          File.write(File.join(repo, ".pi-sandbox"),
                     %(profile = "#{profile}"\npaths = ["~/.bundle", "~/.cache/gems", "tmp/"]))
          plan = Shotgun::Plan.for(repo, [])
          assert_equal 1, plan.argv.count(bind), profile
          refute(plan.argv.any? { |a| a.include?(".cache/gems") || a.include?("/tmp:") }, profile)
          assert_includes plan.summary, "mounting: #{home}/.bundle → /home/dev/.bundle"
          assert_includes plan.summary, "skipping ~/.cache/gems: does not exist on the host"
        end
      end
    end
  end

  # Secret files in the repo get an empty read-only overlay in every profile,
  # after the /workspace bind, and the summary names each one.
  def test_secret_files_are_masked_in_every_profile
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home = File.join(tmp, "home")
      repo = File.join(tmp, "repo")
      FileUtils.mkdir_p(File.join(repo, "config"))
      File.write(File.join(repo, ".env"), "KEY=1\n")
      File.write(File.join(repo, ".env.example"), "KEY=\n")
      File.write(File.join(repo, "config", "master.key"), "abc\n")
      with_env("HOME" => home, "WAYLAND_DISPLAY" => "wayland-0", "XDG_RUNTIME_DIR" => "/run/user/1000") do
        empty = File.join(home, Shotgun::Paths::MASK_SOURCE)
        Shotgun::PROFILES.each do |profile|
          File.write(File.join(repo, ".pi-sandbox"), %(profile = "#{profile}"\n))
          plan = Shotgun::Plan.for(repo, [])
          %w[.env config/master.key].each do |rel|
            bind = "#{empty}:/workspace/#{rel}:ro,z"
            assert_equal 1, plan.argv.count(bind), "#{profile} #{rel}"
            assert_operator plan.argv.index(bind), :>, plan.argv.index("#{repo}:/workspace:z"), profile
            assert_operator plan.argv.index(bind), :<, plan.argv.index(Shotgun::Launch::DEFAULT_IMAGE), profile
            assert_includes plan.summary, "masked (empty, read-only): #{rel}"
          end
          refute_includes plan.argv.join(" "), ".env.example", profile
        end
        assert_equal 0, File.size(empty)
      end
    end
  end

  # git mode's clone only holds tracked files; the host checkout at /host is
  # what holds the secrets
  def test_git_mode_masks_secrets_under_host
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      repo = git_fixture(tmp)
      File.write(File.join(repo, ".env"), "KEY=1\n")
      with_env("HOME" => File.join(tmp, "home")) do
        plan = Shotgun::Plan.for(repo, [])
        empty = File.join(tmp, "home", Shotgun::Paths::MASK_SOURCE)
        assert_includes plan.argv, "#{empty}:/host/.env:ro,z"
        refute_includes plan.argv.join(" "), "/workspace/.env"
        assert_includes plan.summary, "masked (empty, read-only): .env"
      end
    end
  end

  def test_no_secrets_no_overlay_and_no_empty_file
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      with_env("HOME" => File.join(tmp, "home")) do
        plan = Shotgun::Plan.for(File.join(FIXTURES, "plain-repo"), [])
        refute(plan.summary.any? { |l| l.start_with?("masked") })
        refute File.exist?(File.join(tmp, "home", Shotgun::Paths::MASK_SOURCE))
      end
    end
  end

  def test_request_is_what_pi_sandbox_asks_beyond_detection
    assert_nil Shotgun::Plan.for(File.join(FIXTURES, "plain-repo"), []).request
    assert_nil Shotgun::Plan.for(File.join(FIXTURES, "compose-repo"), []).request
    request = Shotgun::Plan.for(File.join(FIXTURES, "pinned-repo"), []).request
    assert_equal ["profile: compose (pinned; detected: repo)"], request.lines
    Dir.mktmpdir do |tmp|
      repo = git_fixture(tmp)
      request = Shotgun::Plan.for(repo, []).request
      assert_equal ["profile: repo (detected)", Shotgun::Approval::GIT_LINE], request.lines
    end
  end

  def test_git_mode_mounts_and_summary
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      repo = git_fixture(tmp)
      with_env("HOME" => File.join(tmp, "home")) do
        plan = Shotgun::Plan.for(repo, ["echo", "hi"])
        session = plan.session
        id = session["id"]
        head = IO.popen(["git", "-C", repo, "rev-parse", "HEAD"], &:read).strip
        assert_equal head, session["base"]
        assert_equal false, session["delivered"]
        assert_equal "#{Shotgun::Slug.state_volume(repo)}-#{id}", session["volume"]

        joined = plan.argv.join(" ")
        assert_includes plan.argv, "#{repo}:/host:ro,z"
        assert_includes plan.argv, "#{session["volume"]}:/workspace"
        assert_includes plan.argv, "shotgun.session=#{id}"
        refute_includes joined, "#{repo}:/workspace"
        refute_includes joined, "/.git/hooks", "no GitDir.guards binds in git mode"
        refute_includes joined, "/.git:/workspace/.git"
        # the agent command runs after the clone setup
        assert_equal ["shotgun-setup", "echo", "hi"], plan.argv.last(3)

        assert_includes plan.summary, "read-only: #{repo} → /host"
        assert_includes plan.summary, "private clone: session #{id} → /workspace (branch shotgun/#{id})"
        refute(plan.summary.any? { |l| l.start_with?("mounting: #{repo}") })
        refute_includes plan.summary, "read-only: git hooks, config and core.hooksPath dir"
        refute File.exist?(Shotgun::Session.dir(repo)), "the record is written by the CLI, after approval"

        # without git the plan is today's
        File.write(File.join(repo, ".pi-sandbox"), "git = false\n")
        plain = Shotgun::Plan.for(repo, ["echo", "hi"])
        assert_nil plain.session
        assert_includes plain.argv, "#{repo}:/workspace:z"
        assert_includes plain.summary, "mounting: #{repo} → /workspace"
        assert_includes plain.summary, "read-only: git hooks, config and core.hooksPath dir"
        assert_equal ["echo", "hi"], plain.argv.last(2)
      end
    end
  end

  def test_a_caller_session_id_names_the_volume_branch_and_label
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      repo = git_fixture(tmp)
      with_env("HOME" => File.join(tmp, "home")) do
        plan = Shotgun::Plan.for(repo, ["echo", "hi"], session_id: "job-7")
        assert_equal "job-7", plan.record["id"]
        assert_equal "#{Shotgun::Slug.state_volume(repo)}-job-7", plan.session["volume"]
        assert_equal "shotgun/job-7", plan.session["branch"]
        assert_includes plan.argv, "shotgun.session=job-7"
        assert_includes plan.argv, "#{plan.session["volume"]}:/workspace"
        assert plan.session_id_given

        File.write(File.join(repo, ".pi-sandbox"), "git = false\n")
        plain = Shotgun::Plan.for(repo, ["echo", "hi"], session_id: "job-8")
        assert_nil plain.session
        assert_equal({"id" => "job-8", "repo" => repo, "git" => false}, plain.record.except("started"))
        assert_includes plain.argv, "shotgun.session=job-8"
        assert_includes plain.summary, "session: job-8"
        refute Shotgun::Plan.for(repo, []).session_id_given
      end
    end
  end

  def test_a_malformed_or_taken_session_id_is_refused
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      repo = git_fixture(tmp)
      home = File.join(tmp, "home")
      with_env("HOME" => home) do
        err = assert_raises(Shotgun::Error) { Shotgun::Plan.for(repo, [], session_id: "../x") }
        assert_match(/invalid session id/, err.message)
        other = File.join(tmp, "other")
        Shotgun::Session.claim(Shotgun::Session.dir(other), Shotgun::Session.workspace_record(other, id: "dup"))
        err = assert_raises(Shotgun::Error) { Shotgun::Plan.for(repo, [], session_id: "dup") }
        assert_match(/session id dup is already in use/, err.message)
      end
    end
  end

  # `shotgun clean` pruned the earlier session's record and id link, but its
  # delivered shotgun/<id> branch is still in the repo: a git-mode session
  # reusing the id could never deliver, so it is refused up front.
  def test_a_session_id_whose_branch_is_still_in_the_repo_is_refused_in_git_mode
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      repo = git_fixture(tmp)
      system("git", "-C", repo, "branch", "shotgun/job-9", exception: true)
      with_env("HOME" => File.join(tmp, "home")) do
        refute Shotgun::Session.taken?("job-9")
        err = assert_raises(Shotgun::Session::Taken) { Shotgun::Plan.for(repo, [], session_id: "job-9") }
        assert_match(/session id job-9 is already in use: branch shotgun\/job-9 exists in #{Regexp.escape(repo)}/,
                     err.message)
        assert_equal "job-10", Shotgun::Plan.for(repo, [], session_id: "job-10").record["id"]

        File.write(File.join(repo, ".pi-sandbox"), "git = false\n")
        assert_equal "job-9", Shotgun::Plan.for(repo, [], session_id: "job-9").record["id"],
                     "outside git mode the session makes no branch"
      end
    end
  end

  # A supervisor's per-run linked worktree: the session starts from the
  # worktree's own HEAD, and the main checkout's common dir is bound read-only
  # where the worktree's .git file points, so the clone of /host can read it.
  def test_git_mode_on_a_linked_worktree
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      main = git_fixture(tmp)
      wt = File.join(tmp, "run-wt")
      git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
      system(*git, "-C", main, "worktree", "add", "-q", "-b", "run", wt, exception: true)
      system(*git, "-C", wt, "commit", "-q", "--allow-empty", "-m", "run base", exception: true)
      File.write(File.join(wt, ".pi-sandbox"), "git = true\n")
      common = File.join(main, ".git")
      with_env("HOME" => File.join(tmp, "home")) do
        plan = Shotgun::Plan.for(wt, ["echo", "hi"])
        session = plan.session
        assert_equal IO.popen(["git", "-C", wt, "rev-parse", "HEAD"], &:read).strip, session["base"]
        refute_equal IO.popen(["git", "-C", main, "rev-parse", "HEAD"], &:read).strip, session["base"]
        assert_equal wt, session["repo"]
        assert_includes plan.argv, "#{wt}:/host:ro,z"
        assert_includes plan.argv, "#{common}:#{common}:ro,z"
        refute_includes plan.argv.join(" "), "#{common}:#{common}:z", "the common dir is never writable"
        assert_includes plan.summary, "read-only: #{common} → #{common} (git worktree)"
      end
    end
  end

  # --git: git mode from the host, no approval, the same layout as git = true
  def test_git_flag_turns_on_git_mode_without_a_request
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      repo = git_fixture(tmp)
      File.delete(File.join(repo, ".pi-sandbox"))
      with_env("HOME" => File.join(tmp, "home")) do
        plain = Shotgun::Plan.for(repo, [])
        assert_nil plain.session
        assert_nil plain.git_source
        plan = Shotgun::Plan.for(repo, ["echo", "hi"], git_flag: true)
        assert_nil plan.request
        assert plan.session
        assert_equal "--git", plan.git_source
        assert_includes plan.argv, "#{repo}:/host:ro,z"
        assert_includes plan.summary, "git mode: on (--git)"
        assert_equal "detected", plan.profile_source
        assert_equal true, plan.record["git"]
      end
    end
  end

  # A .pi-sandbox git = true is covered by --git: no request is left
  def test_git_flag_covers_a_pi_sandbox_git_grant
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      repo = git_fixture(tmp)
      with_env("HOME" => File.join(tmp, "home")) do
        assert Shotgun::Plan.for(repo, []).request.git
        assert_equal ".pi-sandbox", Shotgun::Plan.for(repo, []).git_source
        plan = Shotgun::Plan.for(repo, [], git_flag: true)
        assert_nil plan.request
        assert_equal "--git", plan.git_source
      end
    end
  end

  def test_git_flag_is_refused_off_the_repo_profile
    error = assert_raises(Shotgun::Refused) do
      Shotgun::Plan.for(File.join(FIXTURES, "compose-repo"), [], git_flag: true)
    end
    assert_equal "--git needs the repo profile (resolved: compose)", error.message
    assert_equal "git_needs_repo_profile", error.refusal
  end

  def test_profile_flag_narrows_the_detected_profile_without_a_request
    with_env("WAYLAND_DISPLAY" => "wayland-0", "XDG_RUNTIME_DIR" => "/run/user/1000") do
      plan = Shotgun::Plan.for(File.join(FIXTURES, "compose-repo"), [], profile_flag: "repo")
      assert_equal "repo", plan.profile
      assert_equal "compose", plan.detected_profile
      assert_equal "--profile", plan.profile_source
      assert_nil plan.request
      refute_includes plan.argv, "/dev/fuse"
      assert_equal "profile: repo (--profile; detected: compose)", plan.summary.first
      assert_equal "gui", Shotgun::Plan.for(File.join(FIXTURES, "gui-compose-repo"), [], profile_flag: "gui").profile
    end
  end

  def test_profile_flag_never_widens
    error = assert_raises(Shotgun::Refused) do
      Shotgun::Plan.for(File.join(FIXTURES, "plain-repo"), [], profile_flag: "compose")
    end
    assert_equal "profile_widening", error.refusal
    # a .pi-sandbox pin wider than detection is a grant: the flag can't reach it
    assert_raises(Shotgun::Refused) do
      Shotgun::Plan.for(File.join(FIXTURES, "pinned-repo"), [], profile_flag: "compose")
    end
    assert_match(/unknown profile "docker"/,
                 assert_raises(Shotgun::Error) { Shotgun::Plan.for(File.join(FIXTURES, "plain-repo"), [], profile_flag: "docker") }.message)
  end

  # the flag wins over a .pi-sandbox pin, and the pin is then not asked for
  def test_profile_flag_replaces_a_pin
    plan = Shotgun::Plan.for(File.join(FIXTURES, "pinned-repo"), [], profile_flag: "repo")
    assert_equal "repo", plan.profile
    assert_nil plan.request
    assert_equal ".pi-sandbox", Shotgun::Plan.for(File.join(FIXTURES, "pinned-repo"), []).profile_source
  end

  # --allow-profiles is checked against the final profile, the flag's
  def test_allow_profiles_checks_the_flag_narrowed_profile
    plan = Shotgun::Plan.for(File.join(FIXTURES, "compose-repo"), [], profile_flag: "repo", allow_profiles: %w[repo])
    assert_equal "repo", plan.profile
    error = assert_raises(Shotgun::Profile::NotAllowed) do
      Shotgun::Plan.for(File.join(FIXTURES, "compose-repo"), [], profile_flag: "compose", allow_profiles: %w[repo])
    end
    assert_match(/profile compose \(--profile pins it\) is not allowed/, error.message)
  end

  # A narrowing the flag causes is not the repo's new launched profile, so a
  # person's next plain launch isn't asked about widening back; a widening
  # against the recorded profile still asks.
  def test_profile_flag_narrowing_is_not_recorded_but_widening_still_asks
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      repo = File.join(tmp, "app")
      FileUtils.cp_r(File.join(FIXTURES, "compose-repo"), repo)
      with_env("HOME" => File.join(tmp, "home")) do
        store = Shotgun::Approval.store_path
        FileUtils.mkdir_p(File.dirname(store))
        File.write(store, JSON.generate(repo => {"launched_profile" => "compose"}))
        assert_nil Shotgun::Plan.for(repo, [], profile_flag: "repo").profile_change

        File.write(store, JSON.generate(repo => {"launched_profile" => "repo"}))
        change = Shotgun::Plan.for(repo, [], profile_flag: "compose").profile_change
        assert change.wider?, "an agent-added compose.yml still asks under --profile compose"
      end
    end
  end

  # The supervisor's case: a fresh linked worktree whose .pi-sandbox asks for
  # git mode and a narrowing pin; --git --profile repo cover both.
  def test_flags_cover_git_and_pin_on_a_fresh_linked_worktree
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      main = git_fixture(tmp)
      File.write(File.join(main, "docker-compose.yml"), "services: {}\n")
      wt = File.join(tmp, "run-wt")
      git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
      system(*git, "-C", main, "worktree", "add", "-q", "-b", "run", wt, exception: true)
      File.write(File.join(wt, "docker-compose.yml"), "services: {}\n")
      File.write(File.join(wt, ".pi-sandbox"), %(git = true\nprofile = "repo"\n))
      with_env("HOME" => File.join(tmp, "home")) do
        refute_nil Shotgun::Plan.for(wt, []).request, "without the flags it needs approval"
        plan = Shotgun::Plan.for(wt, ["echo", "hi"], git_flag: true, profile_flag: "repo")
        assert_nil plan.request
        assert_nil plan.profile_change, "a first launch is recorded silently"
        assert_equal "repo", plan.profile
        assert_includes plan.argv, "#{wt}:/host:ro,z"
        common = File.join(main, ".git")
        assert_includes plan.argv, "#{common}:#{common}:ro,z"
      end
    end
  end

  def test_pending_notice_line
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      repo = File.join(FIXTURES, "plain-repo")
      with_env("HOME" => File.join(tmp, "home")) do
        dir = Shotgun::Session.dir(repo)
        write = ->(id) { Shotgun::Session.write(dir, Shotgun::Session.new_record(repo, id: id, base: "a" * 40)) }
        notice = /awaiting delivery/

        refute(Shotgun::Plan.for(repo, [], running: -> { [] }).summary.any? { |l| l.match?(notice) })

        write.call("one")
        assert_equal "1 completed session awaiting delivery — run `shotgun deliver`",
                     Shotgun::Plan.for(repo, [], running: -> { [] }).summary[2]

        write.call("two")
        summary = Shotgun::Plan.for(repo, [], running: -> { [] }).summary
        assert_equal "detected profile: repo", summary[0]
        assert_equal "2 completed sessions awaiting delivery — run `shotgun deliver`", summary[2]

        # a session deliver held back is worded apart and promises no delivery
        Shotgun::Session.write(dir, Shotgun::Session.mark_held(Shotgun::Session.new_record(repo, id: "three", base: "a" * 40)))
        summary = Shotgun::Plan.for(repo, [], running: -> { [] }).summary
        assert_equal "2 completed sessions awaiting delivery — run `shotgun deliver`", summary[2]
        assert_match(/\A1 session held back by `shotgun deliver` .*resolve/, summary[3])

        # still running → not awaiting delivery
        refute(Shotgun::Plan.for(repo, [], running: -> { %w[one two] }).summary.any? { |l| l.match?(notice) })
      end
    end
  end

  def test_bad_override_propagates_with_key_named
    error = assert_raises(Shotgun::Error) do
      Shotgun::Plan.for(File.join(FIXTURES, "bad-override"), [])
    end
    assert_match(/memory/, error.message)
  end

  def test_containerfile_plans_the_tag_and_snapshot_without_podman
    Dir.mktmpdir do |tmp|
      repo = File.join(File.realpath(tmp), "repo")
      FileUtils.mkdir_p(File.join(repo, "sandbox"))
      text = "USER dev\nWORKDIR /workspace\nENTRYPOINT [\"#{Shotgun::Images::ENTRYPOINT}\"]\n"
      File.write(File.join(repo, "sandbox", "Containerfile"), text)
      File.write(File.join(repo, ".pi-sandbox"), "containerfile = \"sandbox/Containerfile\"\n")

      plan = Shotgun::Plan.for(repo, ["echo", "hi"], running: -> { [] })

      tag = Shotgun::Images.repo_image(repo)
      assert_equal tag, plan.image
      assert_equal({path: "sandbox/Containerfile", digest: Shotgun::Images.digest(text), text: text},
                   plan.containerfile)
      assert_equal File.expand_path(repo), plan.repo_dir
      assert_includes plan.argv, tag
      assert_equal ["echo", "hi"], plan.argv.last(2)
      assert_equal "detected profile: repo", plan.summary.first
      assert_equal "image: #{tag} (built from sandbox/Containerfile)", plan.summary[2]
      # no build seam and no podman: planning only resolves, hashes and
      # contract-checks, and the request carries the exact approved bytes
      assert_equal plan.containerfile, plan.request.containerfile
      # the tag is the argv tail when there is no agent command
      assert_equal tag, Shotgun::Plan.for(repo, [], running: -> { [] }).argv.last
    end
  end

  def test_containerfile_contract_break_aborts_the_plan
    Dir.mktmpdir do |tmp|
      repo = File.join(tmp, "repo")
      FileUtils.mkdir_p(File.join(repo, "sandbox"))
      File.write(File.join(repo, ".pi-sandbox"), "containerfile = \"sandbox/Containerfile\"\n")
      File.write(File.join(repo, "sandbox", "Containerfile"), "USER app\nWORKDIR /workspace\nENTRYPOINT [\"e\"]\n")

      error = assert_raises(Shotgun::Error) do
        Shotgun::Plan.for(repo, [], running: -> { [] })
      end
      assert_match(/sandbox\/Containerfile: must run as user 'dev' with uid\/gid 65535 \(found: USER app\)/,
                   error.message)
    end
  end

  def test_containerfile_missing_file_aborts_the_plan
    Dir.mktmpdir do |tmp|
      repo = File.join(tmp, "repo")
      FileUtils.mkdir_p(repo)
      File.write(File.join(repo, ".pi-sandbox"), "containerfile = \"Containerfile\"\n")

      error = assert_raises(Shotgun::Error) { Shotgun::Plan.for(repo, [], running: -> { [] }) }
      assert_match(/Containerfile: containerfile not found/, error.message)
    end
  end

  # --agent claude: the summary names it, pi's config stays home, and the
  # argv runs claude behind the agent wrapper in every profile
  def test_agent_flag_runs_that_agent_and_forwards_none_of_pis_config
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home = File.join(tmp, "home")
      FileUtils.mkdir_p(File.join(home, ".pi", "agent"))
      File.write(File.join(home, ".pi", "agent", "auth.json"), "{}")
      with_env("HOME" => home, "WAYLAND_DISPLAY" => "wayland-0", "XDG_RUNTIME_DIR" => "/run/user/1000") do
        %w[plain-repo compose-repo gui-repo gui-compose-repo].each do |fixture|
          plan = Shotgun::Plan.for(File.join(FIXTURES, fixture), [], agent: "claude")
          assert_includes plan.summary, "agent: claude (--agent)", fixture
          assert_equal %w[shotgun-agent claude], plan.argv.last(2), fixture
          refute_includes plan.argv.join(" "), ".pi/agent/auth.json", fixture
        end
        pi = Shotgun::Plan.for(File.join(FIXTURES, "plain-repo"), [])
        assert_includes pi.argv.join(" "), ".pi/agent/auth.json"
        refute(pi.summary.any? { |line| line.start_with?("agent: ") })
      end
    end
  end

  def test_agent_runs_inside_git_modes_setup
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      repo = git_fixture(tmp)
      File.write(File.join(repo, ".pi-sandbox"), "git = true\n")
      with_env("HOME" => File.join(tmp, "home")) do
        plan = Shotgun::Plan.for(repo, [], agent: "codex")
        at = plan.argv.index("shotgun-setup")
        assert_equal ["sh", "-c"], plan.argv[at + 1, 2], "the agent wrapper runs after the clone"
        assert_equal %w[shotgun-agent codex], plan.argv.last(2)
        assert_equal ["shotgun-setup", "pi"], Shotgun::Plan.for(repo, []).argv.last(2), "pi as before"
      end
    end
  end

  def test_unknown_agent_aborts_the_plan
    error = assert_raises(Shotgun::Error) { Shotgun::Plan.for(File.join(FIXTURES, "plain-repo"), [], agent: "aider") }
    assert_match(/unknown agent "aider"/, error.message)
  end

  def test_reports_the_profile_change_since_the_last_launch
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      old_home = ENV["HOME"]
      ENV["HOME"] = File.join(tmp, "home")
      repo = File.join(tmp, "repo")
      FileUtils.mkdir_p([ENV["HOME"], repo])
      change = Shotgun::Plan.for(repo, []).profile_change
      assert_equal [nil, "repo"], [change.from, change.to], "an unseen repo"
      Shotgun::Approval.record_profile(repo, "repo", Shotgun::Approval.store_path)
      assert_nil Shotgun::Plan.for(repo, []).profile_change
      FileUtils.touch(File.join(repo, "compose.yml"))
      change = Shotgun::Plan.for(repo, []).profile_change
      assert_equal ["repo", "compose", ["compose.yml"]], [change.from, change.to, change.triggers]
      assert change.wider?
    ensure
      ENV["HOME"] = old_home
    end
  end

  def test_egress_flags_reach_every_profile_before_the_image
    Dir.mktmpdir do |tmp|
      runtime = File.realpath(tmp)
      with_env("HOME" => File.join(runtime, "home"), "WAYLAND_DISPLAY" => "wayland-1", "XDG_RUNTIME_DIR" => runtime) do
        %w[plain-repo compose-repo gui-repo gui-compose-repo].each do |fixture|
          plan = Shotgun::Plan.for(File.join(FIXTURES, fixture), ["true"], egress: true)
          assert plan.egress.enabled, fixture
          at = plan.argv.index("--network")
          image = plan.argv.index(Shotgun::Launch::DEFAULT_IMAGE)
          assert at && at < image, "#{fixture}: --network before the image"
          assert_equal plan.egress.network, plan.argv[at + 1]
          assert_equal 1, plan.argv.count("--network"), fixture
          assert_includes plan.argv[0...image], "HTTPS_PROXY=http://EGRESS_PROXY:3128", fixture
          assert_includes plan.summary, Shotgun::Egress.summary_lines(plan.egress).first, fixture
          assert_nil plan.request, "#{fixture}: --egress alone asks nothing"
        end
      end
    end
  end

  def test_egress_off_adds_no_flags
    Dir.mktmpdir do |tmp|
      with_env("HOME" => File.join(File.realpath(tmp), "home")) do
        plan = Shotgun::Plan.for(File.join(FIXTURES, "plain-repo"), [])
        refute plan.egress.enabled
        refute_includes plan.argv, "--network"
      end
    end
  end

  def test_allow_profiles_refuses_a_detected_profile_outside_the_set
    error = assert_raises(Shotgun::Profile::NotAllowed) do
      Shotgun::Plan.for(File.join(FIXTURES, "compose-repo"), [], allow_profiles: %w[repo])
    end
    assert_equal "compose", error.profile
    assert_match(/profile compose \(detected from docker-compose.yml\) is not allowed/, error.message)
  end

  def test_allow_profiles_refuses_a_pinned_profile_outside_the_set
    error = assert_raises(Shotgun::Profile::NotAllowed) do
      Shotgun::Plan.for(File.join(FIXTURES, "pinned-repo"), [], allow_profiles: %w[repo gui])
    end
    assert_match(/profile compose \(\.pi-sandbox pins it\)/, error.message)
  end

  def test_allow_profiles_refuses_gui_and_passes_an_allowed_profile
    with_env("WAYLAND_DISPLAY" => "wayland-0", "XDG_RUNTIME_DIR" => "/run/user/1000") do
      assert_raises(Shotgun::Profile::NotAllowed) do
        Shotgun::Plan.for(File.join(FIXTURES, "gui-repo"), [], allow_profiles: %w[repo compose])
      end
    end
    plan = Shotgun::Plan.for(File.join(FIXTURES, "compose-repo"), [], allow_profiles: %w[repo compose])
    assert_equal "compose", plan.profile
    assert_equal %w[repo compose], plan.allowed_profiles
    assert_includes plan.summary, "allowed profiles: repo, compose (--allow-profiles)"
  end

  LIMITS_HOST = Shotgun::Limits::Host.new(memory: 32 * Shotgun::Limits::GIB, cpus: 8)

  def test_limits_are_on_by_default_in_every_profile_before_the_workdir
    %w[plain-repo compose-repo].each do |fixture|
      plan = Shotgun::Plan.for(File.join(FIXTURES, fixture), [], host: LIMITS_HOST)
      at = plan.argv.index("--memory")
      refute_nil at, fixture
      assert_equal ["--memory", "16g", "--memory-swap", "16g", "--cpus", "6", "--pids-limit", "4096",
                    "-e", "BASH_ENV=#{Shotgun::Limits::TOOL_OOM_BASH_ENV}", "-w", "/workspace"],
                   plan.argv[at, 12], fixture
      assert_includes plan.summary, "limits: memory 16g (no swap), cpus 6, pids 4096 (defaults)"
      assert_equal 16 * Shotgun::Limits::GIB, plan.limits.memory
    end
  end

  def test_limits_from_flags_and_a_capped_pi_sandbox
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, ".pi-sandbox"), "[limits]\nmemory = \"64g\"\npids = 256\n")
      plan = Shotgun::Plan.for(dir, [], host: LIMITS_HOST, limits: {"cpus" => "2"})
      at = plan.argv.index("--memory")
      assert_equal ["--memory", "16g", "--memory-swap", "16g", "--cpus", "2", "--pids-limit", "256"], plan.argv[at, 8]
      assert_includes plan.summary.join("\n"), ".pi-sandbox memory 64g capped to the default (raise it with --memory)"
    end
  end

  def signing_repo(tmp, extra = "")
    repo = git_fixture(tmp)
    File.write(File.join(repo, ".pi-sandbox"), "git = true\nsigning = true\n#{extra}")
    repo
  end

  def test_signing_summary_follows_the_clone_line_and_notes_open_egress
    skip "no ssh-keygen" unless SigningHelper.ssh_keygen?
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home = File.join(tmp, "home")
      FileUtils.mkdir_p(home)
      key = SigningHelper.with_signing_key(home)
      repo = signing_repo(tmp)
      with_env("HOME" => home) do
        plan = Shotgun::Plan.for(repo, [])
        at = plan.summary.index { |l| l.start_with?("private clone:") }
        assert_equal "signing: #{key.summary(Date.today)}", plan.summary[at + 1]
        assert_equal "signing: egress is open, so the key can be copied out of this session; " \
                     "--egress or .pi-sandbox [egress] narrows that", plan.summary[at + 2]
        assert_equal key.fingerprint, plan.signing.fingerprint
        assert plan.request.signing

        narrowed = Shotgun::Plan.for(repo, [], egress: true)
        refute(narrowed.summary.any? { |l| l.include?("egress is open") })
        assert(narrowed.summary.any? { |l| l.start_with?("signing: agent key") })
      end
    end
  end

  def test_near_expiry_adds_the_days_suffix
    skip "no ssh-keygen" unless SigningHelper.ssh_keygen?
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home = File.join(tmp, "home")
      FileUtils.mkdir_p(home)
      SigningHelper.with_signing_key(home, expires: (Date.today + 3).iso8601)
      with_env("HOME" => home) do
        plan = Shotgun::Plan.for(signing_repo(tmp), [])
        assert(plan.summary.any? { |l| l.start_with?("signing: agent key") && l.end_with?(", in 3 days") })
      end
    end
  end

  def test_no_signing_without_the_key_setting
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      with_env("HOME" => File.join(tmp, "home")) do
        plan = Shotgun::Plan.for(git_fixture(tmp), [])
        assert_nil plan.signing
        refute(plan.summary.any? { |l| l.start_with?("signing:") })
      end
    end
  end

  def test_missing_and_expired_keys_refuse_before_any_approval
    skip "no ssh-keygen" unless SigningHelper.ssh_keygen?
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home = File.join(tmp, "home")
      FileUtils.mkdir_p(home)
      repo = signing_repo(tmp)
      with_env("HOME" => home) do
        missing = assert_raises(Shotgun::SigningRefused) { Shotgun::Plan.for(repo, []) }
        assert_equal "signing_key_missing", missing.reason
        assert_match(/shotgun signing create/, missing.message)
        SigningHelper.with_signing_key(home)
        SigningHelper.write_expired_key(home)
        expired = assert_raises(Shotgun::SigningRefused) { Shotgun::Plan.for(repo, []) }
        assert_equal "signing_key_expired", expired.reason
        assert_equal (Date.today - 1).iso8601, expired.expires
        assert_match(/shotgun signing remove/, expired.message)
        refute File.exist?(Shotgun::Approval.store_path), "refused before any approval store write"
      end
    end
  end

  def test_signing_plan_mounts_the_key_and_clones_as_the_agent_identity
    skip "no ssh-keygen" unless SigningHelper.ssh_keygen?
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home = File.join(tmp, "home")
      FileUtils.mkdir_p(home)
      key = SigningHelper.with_signing_key(home, name: "Agent K", email: "agent-k@example.test")
      with_env("HOME" => home) do
        plan = Shotgun::Plan.for(signing_repo(tmp), [])
        id = plan.record["id"]
        transport = Shotgun::Backend::Podman.key_transport
        assert_equal 1, plan.argv.count("--secret")
        at = plan.argv.index("--secret")
        assert_equal transport.args(id), plan.argv[at, 2]
        assert_equal "--secret shotgun-signing-#{id},type=mount,target=/run/secrets/shotgun-signing-#{id}," \
                     "uid=65535,gid=65535,mode=0400", plan.argv[at, 2].join(" ")
        script = plan.argv[plan.argv.index("shotgun-setup") - 1]
        assert_includes script, "git config user.name Agent\\ K"
        assert_includes script, "git config user.email agent-k@example.test"
        assert_includes script, "git config gpg.format ssh"
        assert_includes script, "git config user.signingkey #{transport.key_path(id)}"
        assert_includes script, "git config commit.gpgsign true"
        assert_includes script, "git config tag.gpgsign true"
        # the key itself travels only through the transport, never argv
        private_key = File.read(Shotgun::Signing.private_key_path(home))
        body = private_key.lines.reject { |l| l.start_with?("-----") }.join.delete("\n")
        refute_includes plan.argv.join("\n"), body
        refute(plan.argv.any? { |a| a.include?(Shotgun::Signing.dir(home)) })
        refute_match(%r{\A/(workspace|home/dev)}, transport.key_path(id))
        assert_equal key.fingerprint, plan.signing.fingerprint
      end
    end
  end

  def test_a_non_signing_git_plan_has_no_key_flags
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      with_env("HOME" => File.join(tmp, "home")) do
        plan = Shotgun::Plan.for(git_fixture(tmp), [])
        refute_includes plan.argv, "--secret"
        script = plan.argv[plan.argv.index("shotgun-setup") - 1]
        refute_includes script, "gpgsign"
        refute_includes script, "ssh-keygen"
      end
    end
  end

  def test_a_redrawn_id_renames_the_secret_mount_and_signing_key_together
    skip "no ssh-keygen" unless SigningHelper.ssh_keygen?
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home = File.join(tmp, "home")
      FileUtils.mkdir_p(home)
      SigningHelper.with_signing_key(home)
      with_env("HOME" => home) do
        plan = Shotgun::Plan.for(signing_repo(tmp), [])
        old = plan.record["id"]
        new = "20991231-235959-abcd"
        argv = Shotgun::Session.swap_id(plan.argv, old, new)
        transport = Shotgun::Backend::Podman.key_transport
        at = argv.index("--secret")
        assert_equal transport.args(new), argv[at, 2]
        assert_includes argv[argv.index("shotgun-setup") - 1], "git config user.signingkey #{transport.key_path(new)}"
        refute(argv.any? { |a| a.include?(old) })
      end
    end
  end

  private

  # A copy of the override_git fixture as a git repo with one commit.
  def git_fixture(tmp)
    repo = File.join(File.realpath(tmp), "gitrepo")
    FileUtils.cp_r(File.join(FIXTURES, "override_git"), repo)
    git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
    system(*git, "init", "-q", "-b", "main", repo, exception: true)
    system(*git, "-C", repo, "commit", "-q", "--allow-empty", "-m", "init", exception: true)
    repo
  end

  def with_env(vars)
    old = vars.to_h { |k, _| [k, ENV[k]] }
    vars.each { |k, v| ENV[k] = v }
    yield
  ensure
    old.each { |k, v| ENV[k] = v }
  end
end
