require_relative "../test_helper"
require_relative "../signing_helper"
require "open3"

module Shotgun
  # `shotgun signing create|status` through exe/shotgun, under a tmp HOME.
  class CliSigningTest < Minitest::Test
    def setup
      @home = File.realpath(Dir.mktmpdir)
      @gitconfig = File.join(@home, "gitconfig")
      File.write(@gitconfig, "")
      skip "no ssh-keygen" unless SigningHelper.ssh_keygen?
    end

    def teardown
      FileUtils.rm_rf(@home)
    end

    def run_cli(*args)
      Open3.capture3({"HOME" => @home, "GIT_CONFIG_GLOBAL" => @gitconfig}, exe, "signing", *args)
    end

    def exe = File.expand_path("../../exe/shotgun", __dir__)

    def create(*extra)
      run_cli("create", "--name", "Kaleb's agent", "--email", "agent+shotgun@example.com", *extra)
    end

    def test_create_prints_the_block
      out, err, st = create
      assert_equal 0, st.exitstatus, err
      assert_match(/created agent signing key SHA256:[A-Za-z0-9+\/]{4}….{3}$/, out)
      assert_match(/identity: Kaleb's agent <agent\+shotgun@example.com>/, out)
      assert_match(/expires:  \d{4}-\d\d-\d\d \(Shotgun stops using it after this date\)/, out)
      assert_match(/no passphrase/, out)
      assert_match(/\*signing\* key/, out)
      assert_match(/^  ssh-ed25519 \S+ agent\+shotgun@example.com$/, out)
      assert File.file?(File.join(@home, ".local/share/shotgun/signing/agent_ed25519"))
    end

    def test_create_accepts_flag_equals_form_and_expires
      _out, err, st = run_cli("create", "--name=N", "--email=e@x", "--expires=2w")
      assert_equal 0, st.exitstatus, err
      assert_equal (Date.today + 14).iso8601, Signing.load(home: @home).expires
    end

    def test_missing_name_or_email_writes_nothing
      _o, err, st = run_cli("create", "--email", "e@x")
      assert_equal 2, st.exitstatus
      assert_match(/--name/, err)
      _o, _e, st = run_cli("create", "--name", "N")
      assert_equal 2, st.exitstatus
      refute File.exist?(File.join(@home, ".local"))
    end

    def test_bad_and_past_expires_are_usage_errors
      ["never", "2020-01-01", "5y"].each do |bad|
        _o, _e, st = create("--expires", bad)
        assert_equal 2, st.exitstatus, bad
      end
      refute File.exist?(File.join(@home, ".local"))
      _o, err, st = create("--expires", "0d")
      assert_equal 0, st.exitstatus, err
    end

    def test_second_create_names_the_fingerprint_and_remove
      out, = create
      fp = out[/SHA256:[A-Za-z0-9+\/]{4}/]
      _o, err, st = create
      assert_equal 2, st.exitstatus
      assert_includes err, Signing.load(home: @home).fingerprint
      assert_match(/shotgun signing remove/, err)
      assert fp
    end

    def test_warns_when_email_matches_global_git_email
      File.write(@gitconfig, "[user]\n\temail = agent+shotgun@example.com\n")
      _o, err, st = create
      assert_equal 0, st.exitstatus
      assert_match(/warning.*user\.email/, err)
    end

    def test_no_ssh_keygen_on_path
      _o, err, st = Open3.capture3({"HOME" => @home, "PATH" => "/nonexistent", "GIT_CONFIG_GLOBAL" => @gitconfig},
                                   RbConfig.ruby, exe, "signing", "create", "--name", "N", "--email", "e@x")
      assert_equal 2, st.exitstatus
      assert_match(/ssh-keygen/, err)
      refute File.exist?(File.join(@home, ".local"))
    end

    def test_symlinked_store_is_refused
      FileUtils.mkdir_p([File.join(@home, ".local/share/shotgun"), File.join(@home, "elsewhere")])
      File.symlink(File.join(@home, "elsewhere"), File.join(@home, ".local/share/shotgun/signing"))
      assert_equal 2, create[2].exitstatus
      assert_equal 2, run_cli("status")[2].exitstatus
    end

    def test_status_with_a_usable_key
      create
      out, _e, st = run_cli("status")
      assert_equal 0, st.exitstatus
      assert_includes out, Signing.load(home: @home).fingerprint
      assert_match(/identity:\s+Kaleb's agent <agent\+shotgun@example.com>/, out)
      assert_match(/created:/, out)
      assert_match(/expires:\s+\d{4}-\d\d-\d\d \(30 days left\)/, out)
      assert_includes out, File.join(@home, ".local/share/shotgun/signing")
    end

    def test_status_near_expiry_wording
      create("--expires", "3d")
      out, _e, st = run_cli("status")
      assert_equal 0, st.exitstatus
      assert_match(/\(3 days left\), in 3 days/, out)
    end

    def test_status_without_a_key_exits_1
      out, _e, st = run_cli("status")
      assert_equal 1, st.exitstatus
      assert_match(/no agent signing key/, out)
    end

    def test_status_with_an_expired_key_exits_1
      create
      SigningHelper.write_expired_key(@home)
      out, _e, st = run_cli("status")
      assert_equal 1, st.exitstatus
      assert_match(/\(expired\)/, out)
    end

    def test_remove_yes_deletes_and_says_what_to_do_next
      create
      fp = Signing.load(home: @home).fingerprint
      out, err, st = run_cli("remove", "--yes")
      assert_equal 0, st.exitstatus, err
      assert_includes out, fp
      assert_match(/forge/, out)
      assert_match(/running sessions/, out)
      refute File.exist?(File.join(@home, ".local/share/shotgun/signing"))
      assert_equal 1, run_cli("status")[2].exitstatus
    end

    def test_remove_without_a_terminal_or_yes_refuses
      create
      _o, err, st = run_cli("remove")
      assert_equal 2, st.exitstatus
      assert_match(/no terminal to confirm on \(pass --yes\)/, err)
      assert Signing.load(home: @home)
    end

    def test_create_remove_create_rotates
      create
      assert_equal 0, run_cli("remove", "--yes")[2].exitstatus
      _o, err, st = create
      assert_equal 0, st.exitstatus, err
    end

    def test_remove_with_no_key_is_a_no_op
      out, _e, st = run_cli("remove", "--yes")
      assert_equal 0, st.exitstatus
      assert_match(/no agent key/, out)
      assert_equal 0, run_cli("remove")[2].exitstatus
    end

    def test_remove_deletes_a_malformed_store_but_create_refuses_until_then
      create
      File.write(File.join(@home, ".local/share/shotgun/signing/key.json"), "{nope")
      assert_equal 2, create[2].exitstatus
      assert_equal 2, run_cli("status")[2].exitstatus
      out, err, st = run_cli("remove", "--yes")
      assert_equal 0, st.exitstatus, err
      assert_match(/malformed/, out)
      refute_match(/SHA256/, out)
      refute File.exist?(File.join(@home, ".local/share/shotgun/signing"))
      assert_equal 0, create[2].exitstatus
    end

    def test_remove_still_refuses_a_symlinked_store
      FileUtils.mkdir_p([File.join(@home, ".local/share/shotgun"), File.join(@home, "elsewhere")])
      File.write(File.join(@home, "elsewhere/key.json"), "{nope")
      File.symlink(File.join(@home, "elsewhere"), File.join(@home, ".local/share/shotgun/signing"))
      assert_equal 2, run_cli("remove", "--yes")[2].exitstatus
      assert File.file?(File.join(@home, "elsewhere/key.json"))
    end

    SHIM = <<~SH
      #!/bin/sh
      d="$(dirname "$0")"
      case "$1" in
        ps) cat "$d/running" 2>/dev/null; exit 0 ;;
        secret)
          case "$2" in
            ls) ls "$d/secrets"; exit 0 ;;
            rm) [ -f "$d/secrets/$3" ] || { echo "no such secret" >&2; exit 125; }
              rm -f "$d/secrets/$3"; exit 0 ;;
          esac ;;
      esac
      echo "shim: unexpected podman $*" >&2; exit 99
    SH
    ENDED = "aaaaaaaa-0000-4000-8000-000000000001"
    LIVE = "bbbbbbbb-0000-4000-8000-000000000002"

    def with_podman_shim
      bin = File.join(@home, "bin")
      FileUtils.mkdir_p(File.join(bin, "secrets"))
      File.write(File.join(bin, "podman"), SHIM)
      File.chmod(0o755, File.join(bin, "podman"))
      [ENDED, LIVE].each { |id| FileUtils.touch(File.join(bin, "secrets", "shotgun-signing-#{id}")) }
      File.write(File.join(bin, "running"), "#{LIVE}\n")
      yield bin
    end

    def remove_with(path)
      Open3.capture3({"HOME" => @home, "PATH" => path, "GIT_CONFIG_GLOBAL" => @gitconfig},
                     RbConfig.ruby, exe, "signing", "remove", "--yes")
    end

    def test_remove_sweeps_orphaned_secret_copies_but_keeps_running_ones
      create
      with_podman_shim do |bin|
        out, err, st = remove_with("#{bin}:#{ENV.fetch("PATH")}")
        assert_equal 0, st.exitstatus, err
        assert_match(/removed 1 leftover key copy/, out)
        assert_equal ["shotgun-signing-#{LIVE}"], Dir.children(File.join(bin, "secrets"))
      end
    end

    def test_remove_with_no_key_still_sweeps_ended_sessions_secrets
      with_podman_shim do |bin|
        out, err, st = remove_with("#{bin}:#{ENV.fetch("PATH")}")
        assert_equal 0, st.exitstatus, err
        assert_match(/no agent key/, out)
        assert_match(/removed 1 leftover key copy/, out)
        assert_equal ["shotgun-signing-#{LIVE}"], Dir.children(File.join(bin, "secrets"))
      end
    end

    def test_remove_without_podman_warns_and_still_removes_the_store
      create
      only = File.join(@home, "only-keygen")
      FileUtils.mkdir_p(only)
      real = ENV.fetch("PATH").split(File::PATH_SEPARATOR).map { |d| File.join(d, "ssh-keygen") }.find { |f| File.executable?(f) }
      File.symlink(real, File.join(only, "ssh-keygen"))
      out, err, st = remove_with(only)
      assert_equal 0, st.exitstatus, err
      assert_match(/podman is not available/, err)
      assert_match(/removed agent signing key/, out)
      refute File.exist?(File.join(@home, ".local/share/shotgun/signing"))
    end

    def test_store_problems_print_no_usage_line
      FileUtils.mkdir_p([File.join(@home, ".local/share/shotgun"), File.join(@home, "elsewhere")])
      File.symlink(File.join(@home, "elsewhere"), File.join(@home, ".local/share/shotgun/signing"))
      %w[status remove].each do |sub|
        _o, err, st = run_cli(sub, *("--yes" if sub == "remove"))
        assert_equal 2, st.exitstatus
        assert_match(/symlink/, err)
        refute_match(/usage:/, err)
      end
      _o, err, st = create
      assert_equal 2, st.exitstatus
      refute_match(/usage:/, err)
    end

    def test_bad_flags_keep_the_usage_line
      _o, err, st = run_cli("status", "extra")
      assert_equal 2, st.exitstatus
      assert_match(/usage:/, err)
    end

    def test_unknown_subcommand_is_a_usage_error
      assert_equal 2, run_cli("nope")[2].exitstatus
    end
  end
end
