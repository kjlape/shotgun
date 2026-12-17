require_relative "../test_helper"
require_relative "../signing_helper"
require "open3"
require "json"
require "tmpdir"
require "shellwords"

module Shotgun
  # A signing launch through exe/shotgun: the dry-run summary and the refusals.
  class CliSigningLaunchTest < Minitest::Test
    def setup
      @tmp = File.realpath(Dir.mktmpdir)
      @home = File.join(@tmp, "home")
      @repo = File.join(@tmp, "repo")
      FileUtils.mkdir_p([@home, @repo])
      git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
      system(*git, "init", "-q", "-b", "main", @repo, exception: true)
      system(*git, "-C", @repo, "commit", "-q", "--allow-empty", "-m", "init", exception: true)
      pi_sandbox("git = true\nsigning = true\n")
    end

    def teardown
      FileUtils.rm_rf(@tmp)
    end

    def pi_sandbox(text) = File.write(File.join(@repo, ".pi-sandbox"), text)

    def exe = File.expand_path("../../exe/shotgun", __dir__)

    def run_cli(*args)
      Open3.capture3({"HOME" => @home, "SHOTGUN_NO_LAUNCH" => "1"}, exe, *args, stdin_data: "")
    end

    def need_keygen
      skip "no ssh-keygen" unless SigningHelper.ssh_keygen?
    end

    def test_dry_run_prints_the_signing_line
      need_keygen
      key = SigningHelper.with_signing_key(@home)
      out, err, st = run_cli("--yolo", @repo, "sh")
      assert_equal 0, st.exitstatus, err
      lines = out.lines.map(&:chomp)
      at = lines.index { |l| l.start_with?("private clone:") }
      assert_equal "signing: #{key.summary(Date.today)}", lines[at + 1]
      assert_match(/egress is open/, lines[at + 2])
    end

    def test_no_key_refuses_with_exit_2_and_no_usage_line
      _, err, st = run_cli("--yolo", @repo, "sh")
      assert_equal 2, st.exitstatus
      assert_match(/^shotgun: .*shotgun signing create/, err)
      refute_match(/usage:/, err)
    end

    def test_headless_expired_key_exits_2_with_a_json_reason_and_exit_event
      need_keygen
      SigningHelper.with_signing_key(@home)
      SigningHelper.write_expired_key(@home)
      events = File.join(@tmp, "events.jsonl")
      _, err, st = run_cli("--headless", "--events", events, @repo, "sh")
      assert_equal 2, st.exitstatus, err
      json = JSON.parse(err.lines.reverse.find { |l| l.start_with?("{") })
      assert_equal "refused", json["headless"]
      assert_equal "signing_key_expired", json["reason"]
      assert_equal (Date.today - 1).iso8601, json["expires"]
      assert_equal 2, json["exit_code"]
      refute_match(/usage:/, err)
      exit_event = File.readlines(events).map { |l| JSON.parse(l) }.find { |e| e["event"] == "exit" }
      assert_equal "refused", exit_event["reason"]
      assert_equal "signing_key_expired", exit_event["refusal"]
      assert_equal json["expires"], exit_event["expires"]
    end

    def test_headless_missing_key_is_2_not_75
      _, err, st = run_cli("--headless", @repo, "sh")
      assert_equal 2, st.exitstatus
      assert_equal "signing_key_missing", JSON.parse(err.lines.reverse.find { |l| l.start_with?("{") })["reason"]
    end

    # A fake podman on PATH: logs every call, reads (and drops) stdin.
    FAKE = <<~'SH'
      #!/bin/sh
      echo "$*" >> "$FAKE_DIR/log"
      [ "$1" = "secret" ] && [ "$2" = "create" ] && cat > /dev/null
      exit 0
    SH

    def fake_podman
      @fake = File.join(@tmp, "fake")
      FileUtils.mkdir_p(@fake)
      File.write(File.join(@fake, "podman"), FAKE)
      File.chmod(0o755, File.join(@fake, "podman"))
      {"FAKE_DIR" => @fake, "PATH" => "#{@fake}:#{ENV.fetch("PATH")}"}
    end

    def fake_log = File.exist?(File.join(@fake, "log")) ? File.readlines(File.join(@fake, "log"), chomp: true) : []

    def claimed_ids
      Dir.glob(File.join(Shotgun::Session.dir(@repo, home: @home), "*.json")).map { |f| File.basename(f, ".json") }
    end

    # The dry run's argv; its git-mode setup script spans lines.
    def would_run(err)
      text = err[/^shotgun: would run: (.*)/m, 1]
      lines = text.lines
      (1..lines.size).each do |n|
        return Shellwords.split(lines.first(n).join)
      rescue ArgumentError
        next
      end
      flunk "no complete would-run line in #{err}"
    end

    def test_dry_run_shows_the_secret_flag_and_creates_no_secret
      need_keygen
      SigningHelper.with_signing_key(@home)
      _, err, st = Open3.capture3({"HOME" => @home, "SHOTGUN_NO_LAUNCH" => "1"}.merge(fake_podman), exe,
                                  "--yolo", @repo, "sh", stdin_data: "")
      assert_equal 0, st.exitstatus, err
      id = claimed_ids.fetch(0)
      argv = would_run(err)
      assert_equal 1, argv.count("--secret")
      assert_equal "shotgun-signing-#{id},type=mount,target=/run/secrets/shotgun-signing-#{id}," \
                   "uid=65535,gid=65535,mode=0400", argv[argv.index("--secret") + 1]
      refute(fake_log.any? { |l| l.start_with?("secret") }, "a dry run creates no secret: #{fake_log}")
    end

    # A clashing generated id is redrawn at claim; the secret, its mount
    # target and the clone's signing key path all follow the claimed id.
    def test_a_redrawn_id_keeps_the_secret_name_and_key_path_on_the_claimed_id
      need_keygen
      SigningHelper.with_signing_key(@home)
      clash = "20261205-000000-aaaa"
      index = File.join(Shotgun::Session.root(@home), Shotgun::Session::INDEX)
      FileUtils.mkdir_p(index)
      File.symlink("../elsewhere/#{clash}.json", File.join(index, clash))
      stub = File.join(@tmp, "fixed_id.rb")
      File.write(stub, <<~RUBY)
        require "shotgun"
        class Shotgun::Session
          def self.id(*) = #{clash.inspect}
        end
      RUBY
      lib = File.expand_path("../../lib", __dir__)
      _, err, st = Open3.capture3({"HOME" => @home, "SHOTGUN_NO_LAUNCH" => "1", "RUBYOPT" => "-I#{lib} -r#{stub}"},
                                  exe, "--yolo", @repo, "sh", stdin_data: "")
      assert_equal 0, st.exitstatus, err
      id = claimed_ids.fetch(0)
      refute_equal clash, id
      argv = would_run(err)
      secret = argv[argv.index("--secret") + 1]
      assert secret.start_with?("shotgun-signing-#{id},"), secret
      assert_includes secret, "target=/run/secrets/shotgun-signing-#{id},"
      assert_includes argv[argv.index("shotgun-setup") - 1], "user.signingkey /run/secrets/shotgun-signing-#{id}"
      refute(argv.any? { |a| a.include?(clash) }, "nothing names the clashing id")
    end

    # Against a fake podman: the secret is created (key on stdin, never in
    # argv) before podman run and removed after it, all under one id.
    def test_a_launch_creates_the_secret_before_run_and_removes_it_after
      need_keygen
      SigningHelper.with_signing_key(@home)
      _, err, st = Open3.capture3({"HOME" => @home}.merge(fake_podman), exe, "--yolo", @repo, "sh", stdin_data: "")
      assert_equal 0, st.exitstatus, err
      id = claimed_ids.fetch(0)
      name = "shotgun-signing-#{id}"
      create = fake_log.index { |l| l.start_with?("secret create ") }
      run = fake_log.index { |l| l.start_with?("run ") && l.include?("--secret") }
      stale = fake_log.index("secret rm #{name}")
      remove = fake_log.rindex("secret rm #{name}")
      refute_nil create, fake_log.join("\n")
      assert_equal "secret create --label shotgun.session=#{id} #{name} -", fake_log[create]
      assert_operator stale, :<, create, "a same-named leftover is removed first"
      assert_operator create, :<, run
      assert_operator run, :<, remove
      assert_includes fake_log[run], "--secret #{name},type=mount,target=/run/secrets/#{name},"
      key_dir = Shotgun::Signing.dir(@home)
      refute(fake_log.any? { |l| l.include?(key_dir) }, "no host key path reaches podman's argv")
    end

    # D26: a launch run against a fake podman whose key is removed or
    # rotated right after the session is claimed, i.e. between planning and
    # the key handover (the window an approval prompt holds open). The stub
    # also stands in for an earlier interactive yes, so the launch can be
    # headless.
    def launch_with_key_changed_after_claim(change)
      stub = File.join(@tmp, "change_key.rb")
      File.write(stub, <<~RUBY)
        require "shotgun"
        Shotgun::Approval.singleton_class.prepend(Module.new do
          def check(request, **opts)
            save(request, store_path) if request
            super
          end
        end)
        Shotgun::Session.singleton_class.prepend(Module.new do
          def claim(*args, **opts)
            super.tap do
              #{case change
                when :expire
                  'meta = File.join(Shotgun::Signing.dir, Shotgun::Signing::META); File.write(meta, JSON.generate(JSON.parse(File.read(meta)).merge("expires" => (Date.today - 1).iso8601)))'
                when :corrupt
                  'File.write(File.join(Shotgun::Signing.dir, Shotgun::Signing::META), "{ truncated")'
                else
                  'Shotgun::Signing.remove'
                end}
              #{change == :rotate ? 'Shotgun::Signing.create(name: "New", email: "new@x", expires: "30d", today: Date.today)' : ""}
            end
          end
        end)
      RUBY
      lib = File.expand_path("../../lib", __dir__)
      events = File.join(@tmp, "events.jsonl")
      _, err, st = Open3.capture3({"HOME" => @home, "RUBYOPT" => "-I#{lib} -r#{stub}"}.merge(fake_podman),
                                  exe, "--headless", "--events", events, @repo, "sh", stdin_data: "")
      [err, st, File.readlines(events).map { |l| JSON.parse(l) }]
    end

    def assert_refused_at_handover(err, st, stream, reason, extra = {})
      assert_equal 2, st.exitstatus, err
      refute_match(/usage:/, err)
      json = JSON.parse(err.lines.reverse.find { |l| l.start_with?("{") })
      assert_equal({"headless" => "refused", "reason" => reason, "repo" => @repo}.merge(extra).merge("exit_code" => 2), json)
      id = claimed_ids.fetch(0)
      exit_event = stream.find { |e| e["event"] == "exit" }
      assert_equal [id, 2, "refused", reason], exit_event.values_at("session_id", "exit_code", "reason", "refusal")
      assert(stream.any? { |e| e["event"] == "launch" }, "refused after the claim")
      record = Shotgun::Lifecycle.read_exit(Shotgun::Session.dir(@repo, home: @home), id)
      assert_equal [2, "refused", reason], record.values_at("exit_code", "reason", "refusal")
      refute(fake_log.any? { |l| l.start_with?("secret create") || l.start_with?("run ") },
             "no key copy, no container: #{fake_log}")
    end

    def test_a_key_rotated_after_planning_is_refused_at_handover
      need_keygen
      planned = SigningHelper.with_signing_key(@home)
      err, st, stream = launch_with_key_changed_after_claim(:rotate)
      assert_refused_at_handover(err, st, stream, "signing_key_changed")
      assert_match(/^shotgun: the agent signing key changed after this launch was planned .*launch again/, err)
      assert_includes err, planned.short_fingerprint
      assert_equal planned.fingerprint, stream.find { |e| e["event"] == "launch" }.dig("signing", "fingerprint")
    end

    def test_a_key_removed_after_planning_is_refused_at_handover
      need_keygen
      SigningHelper.with_signing_key(@home)
      err, st, stream = launch_with_key_changed_after_claim(:remove)
      assert_refused_at_handover(err, st, stream, "signing_key_missing")
      assert_match(/^shotgun: the agent signing key was removed after this launch was planned/, err)
    end

    def test_a_key_expired_after_planning_is_refused_at_handover
      need_keygen
      SigningHelper.with_signing_key(@home)
      err, st, stream = launch_with_key_changed_after_claim(:expire)
      assert_refused_at_handover(err, st, stream, "signing_key_expired", "expires" => (Date.today - 1).iso8601)
      assert_match(/^shotgun: the agent signing key expired on \S+ after this launch was planned/, err)
    end

    def test_a_key_record_malformed_after_planning_is_refused_at_handover
      need_keygen
      SigningHelper.with_signing_key(@home)
      err, st, stream = launch_with_key_changed_after_claim(:corrupt)
      assert_refused_at_handover(err, st, stream, "signing_key_malformed")
      assert_match(/^shotgun: the agent signing key store became malformed after this launch was planned/, err)
    end

    def test_signing_without_git_exits_2
      pi_sandbox("signing = true\n")
      _, err, st = run_cli("--yolo", @repo, "sh")
      assert_equal 2, st.exitstatus
      assert_match(/^shotgun: \.pi-sandbox: signing = true needs git mode \(git = true or --git\)$/, err)
    end

    # D29: the host's --git supplies the git mode signing needs
    def test_git_flag_supplies_git_mode_for_signing
      need_keygen
      key = SigningHelper.with_signing_key(@home)
      pi_sandbox("signing = true\n")
      out, err, st = run_cli("--yolo", "--git", @repo, "sh")
      assert_equal 0, st.exitstatus, err
      lines = out.lines.map(&:chomp)
      assert_includes lines, "git mode: on (--git)"
      at = lines.index { |l| l.start_with?("private clone:") }
      refute_nil at, out
      assert_equal "signing: #{key.summary(Date.today)}", lines[at + 1]
    end

    # D29: --git grants git mode only; signing still needs its own approval
    def test_git_flag_headless_with_signing_unapproved_exits_75
      need_keygen
      SigningHelper.with_signing_key(@home)
      pi_sandbox("signing = true\n")
      _, err, st = run_cli("--git", "--headless", @repo, "sh")
      assert_equal 75, st.exitstatus, err
      json = JSON.parse(err.lines.reverse.find { |l| l.start_with?("{") })
      assert_equal "approval_required", json["headless"]
      assert(json["requests"].any? { |l| l.include?("signing") }, json["requests"].inspect)
      refute_includes json["requests"], Approval::GIT_LINE
    end

    # D29: a missing key is refused before approval, also when --git gives git mode
    def test_git_flag_headless_missing_key_is_2_not_75
      pi_sandbox("signing = true\n")
      _, err, st = run_cli("--git", "--headless", @repo, "sh")
      assert_equal 2, st.exitstatus, err
      assert_equal "signing_key_missing", JSON.parse(err.lines.reverse.find { |l| l.start_with?("{") })["reason"]
    end
  end
end
