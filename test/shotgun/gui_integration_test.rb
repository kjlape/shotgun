require_relative "../integration_helper"
require "open3"
require "fileutils"
require "tmpdir"

class Shotgun::GuiIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  def test_gui_client_runs_and_sees_only_fixture
    Dir.mktmpdir do |dir|
      sandbox_repo(dir)
      FileUtils.touch File.join(dir, "README.md")
      # sibling repo must be invisible
      out, err, status = Open3.capture3(exe, "run", dir, "--", "sh", "-c", "ls /workspace && ! ls /workspace/../otherrepo 2>/dev/null")
      assert_equal 0, status.exitstatus, err
      assert_match(/README\.md/, out)
      refute_match(/otherrepo/, out)
    end
  end

  def test_gui_keeps_wayland_socket_and_has_no_privileges_to_gain
    skip "needs a Wayland session" unless ENV["WAYLAND_DISPLAY"] && ENV["XDG_RUNTIME_DIR"]
    Dir.mktmpdir do |dir|
      sandbox_repo(dir)
      File.write File.join(dir, ".pi-sandbox"), 'profile = "gui"'
      script = 'test -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" && grep -E "^(NoNewPrivs|CapBnd):" /proc/self/status'
      out, err, status = Open3.capture3(exe, "run", "--yolo", dir, "--", "sh", "-c", script)
      assert_equal 0, status.exitstatus, out + err
      assert_match(/^NoNewPrivs:\s+1$/, out)
      assert_match(/^CapBnd:\s+0+$/, out)
    end
  end

  def test_gui_compose_keeps_wayland_socket_and_nested_engine
    skip "needs a Wayland session" unless ENV["WAYLAND_DISPLAY"] && ENV["XDG_RUNTIME_DIR"]
    Dir.mktmpdir do |dir|
      sandbox_repo(dir)
      File.write File.join(dir, ".pi-sandbox"), 'profile = "gui-compose"'
      # the nested engine keeps its runroot under XDG_RUNTIME_DIR
      script = 'test -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" && podman ps >/dev/null && echo both-ok'
      out, err, status = Open3.capture3(exe, "run", "--yolo", dir, "--", "sh", "-c", script)
      assert_equal 0, status.exitstatus, out + err
      assert_match(/both-ok/, out)
    end
  end
end
