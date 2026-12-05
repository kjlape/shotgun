require_relative "../test_helper"
require_relative "../signing_helper"
require "open3"

module Shotgun
  class SigningTest < Minitest::Test
    S = Shotgun::Signing
    TODAY = Date.new(2026, 12, 5)

    def setup
      @home = File.realpath(Dir.mktmpdir)
    end

    def teardown
      FileUtils.rm_rf(@home)
    end

    def key(expires)
      S::Key.new(fingerprint: "SHA256:Qm4vAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA9xT", public_key: "ssh-ed25519 AAA e",
                 name: "N", email: "e@x", created: "2026-12-05", expires: expires)
    end

    def test_parse_expires
      assert_equal Date.new(2026, 12, 12), S.parse_expires("7d", today: TODAY)
      assert_equal Date.new(2026, 12, 19), S.parse_expires("2w", today: TODAY)
      assert_equal Date.new(2027, 1, 4), S.parse_expires("2027-01-04", today: TODAY)
      assert_equal TODAY, S.parse_expires("0d", today: TODAY)
      %w[never 30 d 2027-13-45 1y].each { |bad| assert_raises(Shotgun::Error, bad) { S.parse_expires(bad, today: TODAY) } }
      assert_raises(Shotgun::Error) { S.parse_expires("2020-01-01", today: TODAY) }
    end

    def test_expiry_is_through_the_displayed_date
      k = key("2026-12-10")
      refute k.expired?(Date.new(2026, 12, 10))
      assert k.expired?(Date.new(2026, 12, 11))
    end

    def test_days_left_near_expiry_and_summary
      k = key("2026-12-10")
      assert_equal 5, k.days_left(TODAY)
      assert k.near_expiry?(TODAY)
      assert_match(/, in 5 days\z/, k.summary(TODAY))
      far = key("2027-01-04")
      refute far.near_expiry?(TODAY)
      assert_equal "agent key SHA256:Qm4v…9xT as N <e@x>, expires 2027-01-04", far.summary(TODAY)
      refute key("2026-12-01").near_expiry?(TODAY)
    end

    def test_record_never_holds_the_private_key
      assert_equal %w[fingerprint public_key name email expires], key("2027-01-04").to_record.keys
    end

    def test_load_is_nil_for_an_empty_home
      assert_nil S.load(home: @home)
    end

    def test_create_writes_the_store
      skip "no ssh-keygen" unless SigningHelper.ssh_keygen?
      k = S.create(name: "Agent", email: "a@example.test", expires: "7d", today: TODAY, home: @home)
      dir = S.dir(@home)
      assert_equal 0o700, File.stat(dir).mode & 0o777
      assert_equal 0o600, File.stat(File.join(dir, "agent_ed25519")).mode & 0o777
      assert_equal 0o600, File.stat(File.join(dir, "key.json")).mode & 0o777
      assert_equal %w[agent_ed25519 agent_ed25519.pub key.json], Dir.children(dir).sort
      assert_match(/\ABEGIN|\A-----BEGIN OPENSSH PRIVATE KEY/, File.read(S.private_key_path(@home)))
      meta = JSON.parse(File.read(File.join(dir, "key.json")))
      assert_equal %w[created email expires fingerprint name public_key], meta.keys.sort
      assert_equal "2026-12-12", meta["expires"]
      assert_equal "2026-12-05", meta["created"]
      out, = Open3.capture2("ssh-keygen", "-lf", File.join(dir, "agent_ed25519.pub"))
      assert_equal out.split[1], k.fingerprint
      assert_equal k.fingerprint, S.load(home: @home).fingerprint
      assert_match(/\Assh-ed25519 /, k.public_key)
    end

    def test_second_create_raises_exists
      skip "no ssh-keygen" unless SigningHelper.ssh_keygen?
      k = SigningHelper.with_signing_key(@home)
      err = assert_raises(S::Exists) { SigningHelper.with_signing_key(@home) }
      assert_equal k.fingerprint, err.key.fingerprint
      assert_match(/shotgun signing remove/, err.message)
    end

    def test_missing_keygen_raises_with_hint_and_writes_nothing
      err = assert_raises(Shotgun::Error) do
        S.create(name: "A", email: "a@x", expires: "7d", today: TODAY, home: @home, keygen: "/nonexistent/ssh-keygen")
      end
      assert_match(/install/, err.message)
      refute File.exist?(File.join(@home, ".local"))
    end

    def test_symlinked_store_is_refused
      FileUtils.mkdir_p([File.join(@home, ".local", "share", "shotgun"), File.join(@home, "elsewhere")])
      File.symlink(File.join(@home, "elsewhere"), S.dir(@home))
      assert_raises(Shotgun::Error) { S.load(home: @home) }
      assert_raises(Shotgun::Error) { S.create(name: "A", email: "a@x", expires: "7d", today: TODAY, home: @home) }
    end

    def test_malformed_key_json_is_an_error
      skip "no ssh-keygen" unless SigningHelper.ssh_keygen?
      SigningHelper.with_signing_key(@home)
      File.write(File.join(S.dir(@home), "key.json"), "{nope")
      assert_raises(Shotgun::Error) { S.load(home: @home) }
    end

    def test_runnable_finds_files_not_directories
      Dir.mktmpdir do |d|
        FileUtils.mkdir(File.join(d, "adir"))
        File.write(File.join(d, "tool"), "#!/bin/sh\n")
        File.chmod(0o755, File.join(d, "tool"))
        old = ENV["PATH"]
        ENV["PATH"] = d
        assert S.runnable?("tool")
        assert S.runnable?(File.join(d, "tool"))
        refute S.runnable?("adir")
        refute S.runnable?(File.join(d, "adir"))
        refute S.runnable?("missing")
      ensure
        ENV["PATH"] = old
      end
    end

    def test_remove_deletes_files_and_the_empty_dir
      skip "no ssh-keygen" unless SigningHelper.ssh_keygen?
      SigningHelper.with_signing_key(@home)
      key = S.load(home: @home)
      assert_equal key, S.remove(home: @home)
      refute File.exist?(S.dir(@home))
      assert_nil S.load(home: @home)
    end

    def test_remove_deletes_a_malformed_store
      skip "no ssh-keygen" unless SigningHelper.ssh_keygen?
      SigningHelper.with_signing_key(@home)
      File.write(File.join(S.dir(@home), "key.json"), "{nope")
      assert_equal :malformed, S.remove(home: @home)
      refute File.exist?(S.dir(@home))
    end

    def test_remove_without_a_key_returns_nil
      assert_nil S.remove(home: @home)
    end

    def test_remove_refuses_a_symlinked_dir
      skip "no ssh-keygen" unless SigningHelper.ssh_keygen?
      SigningHelper.with_signing_key(@home)
      real = File.join(@home, "elsewhere")
      File.rename(S.dir(@home), real)
      File.symlink(real, S.dir(@home))
      assert_raises(Shotgun::Error) { S.remove(home: @home) }
      assert File.file?(File.join(real, "key.json"))
    end

    def test_expired_fixture
      skip "no ssh-keygen" unless SigningHelper.ssh_keygen?
      SigningHelper.with_signing_key(@home)
      SigningHelper.write_expired_key(@home)
      assert S.load(home: @home).expired?(Date.today)
    end
  end
end
