require_relative "../test_helper"
require "fileutils"
require "tmpdir"

module Shotgun
  # Podman's process lifecycle: the backend delegates to the podman code that
  # already runs these commands, so the argv is exactly what it was.
  class BackendPodmanProcessesTest < Minitest::Test
    Podman = Backend::Podman

    def setup
      @tmp = File.realpath(Dir.mktmpdir)
    end

    def teardown
      FileUtils.rm_rf(@tmp)
    end

    def test_live_handles_asks_ps_for_the_session_label
      calls = []
      podman = ->(args) { calls << args; ["c1\nc2\n", true] }
      assert_equal %w[c1 c2], Podman.live_handles("s1", podman: podman)
      assert_equal [["ps", "-q", "--filter", "label=shotgun.session=s1"]], calls

      failing = ->(_args) { ["boom", false] }
      error = assert_raises(Shotgun::Error) { Podman.live_handles("s1", podman: failing) }
      assert_match(/podman ps failed: boom/, error.message)
      refute_kind_of Backend::Unavailable, error

      missing = ->(_args) { ["podman is not installed", false] }
      error = assert_raises(Backend::Unavailable) { Podman.live_handles("s1", podman: missing) }
      assert_equal "podman is not installed", error.message
    end

    def test_signal_stops_or_kills_the_handles
      calls = []
      podman = ->(args) { calls << args; ["", true] }
      Podman.signal("s1", %w[c1], "stop", podman: podman)
      Podman.signal("s1", %w[c1], "kill", podman: podman)
      Podman.signal("s1", [], "kill", podman: podman)
      assert_equal [["stop", "--time", "5", "c1"], ["kill", "--signal", "KILL", "c1"]], calls
    end

    def test_cleanup_after_lost_launcher_removes_the_secret_and_the_egress
      log = fake_podman
      record = {"id" => "s1", "egress" => {"network" => "shotgun-egress-s1"}}
      with_path(File.dirname(log)) { Podman.cleanup_after_lost_launcher(record) }
      lines = File.readlines(log, chomp: true)
      assert_includes lines, "secret rm shotgun-signing-s1"
      assert_includes lines, "rm -f --time 0 shotgun-egress-s1"
      assert_includes lines, "network rm -f shotgun-egress-s1"
    end

    def test_cleanup_after_lost_launcher_without_egress_touches_only_the_secret
      log = fake_podman
      warnings = with_path(File.dirname(log)) { Podman.cleanup_after_lost_launcher({"id" => "s2"}) }
      assert_equal ["secret rm shotgun-signing-s2"], File.readlines(log, chomp: true)
      assert_kind_of Array, warnings
    end

    def test_running_session_ids_parses_the_label_output
      bin = File.join(@tmp, "bin")
      FileUtils.mkdir_p(bin)
      fake = File.join(bin, "podman")
      File.write(fake, "#!/bin/sh\necho \"$*\" > #{@tmp}/args\nprintf 'a\\n\\n b\\na\\n'\n")
      File.chmod(0o755, fake)
      assert_equal %w[a b], with_path(bin) { Podman.running_session_ids }
      assert_equal %(ps --filter label=shotgun.session --format {{.Label "shotgun.session"}}\n),
                   File.read(File.join(@tmp, "args"))

      File.write(fake, "#!/bin/sh\nexit 125\n")
      error = with_path(bin) { assert_raises(Shotgun::Error) { Podman.running_session_ids } }
      assert_match(/podman ps failed/, error.message)
    end

    def test_session_running_ids_unions_the_backends
      Podman.stub(:running_session_ids, %w[a b a]) do
        assert_equal %w[a b], Session.running_ids
      end
    end

    private

    # a podman on PATH that logs each call and succeeds
    def fake_podman
      bin = File.join(@tmp, "fake")
      FileUtils.mkdir_p(bin)
      log = File.join(bin, "log")
      File.write(File.join(bin, "podman"), "#!/bin/sh\necho \"$*\" >> #{log}\nexit 0\n")
      File.chmod(0o755, File.join(bin, "podman"))
      log
    end

    def with_path(dir)
      old = ENV["PATH"]
      ENV["PATH"] = dir
      yield
    ensure
      ENV["PATH"] = old
    end
  end
end
