require_relative "../test_helper"
require "fileutils"
require "open3"
require "tmpdir"

# SessionRefs against a plain-directory clone (wrap: []).
class Shotgun::SessionRefsTest < Minitest::Test
  GIT = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"].freeze

  def setup
    @tmp = File.realpath(Dir.mktmpdir)
    @clone = File.join(@tmp, "clone")
    system(*GIT, "init", "-q", "-b", "master", @clone, exception: true)
    system(*GIT, "-C", @clone, "commit", "-q", "--allow-empty", "-m", "base", exception: true)
    system(*GIT, "-C", @clone, "checkout", "-q", "-b", "shotgun/x", exception: true)
    system(*GIT, "-C", @clone, "checkout", "-q", "-b", "experiment", exception: true)
    system(*GIT, "-C", @clone, "commit", "-q", "--allow-empty", "-m", "work", exception: true)
    system(*GIT, "-C", @clone, "checkout", "-q", "shotgun/x", exception: true)
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  def test_lists_branches_and_the_head_target
    refs = Shotgun::SessionRefs.list(@tmp, @clone)
    assert_equal "refs/heads/shotgun/x", refs[:head]
    assert_equal %w[experiment master shotgun/x], refs[:branches].keys.sort
    assert_equal rev("experiment"), refs[:branches]["experiment"]
    assert_equal rev("master"), refs[:branches]["master"]
  end

  def test_a_detached_head_has_no_target
    system(*GIT, "-C", @clone, "checkout", "-q", "--detach", exception: true)
    refs = Shotgun::SessionRefs.list(@tmp, @clone)
    assert_nil refs[:head]
    assert_includes refs[:branches], "experiment"
  end

  def test_refuses_a_redirected_clone_before_running_ls_remote
    File.write(File.join(@clone, ".git", "commondir"), File.join(@tmp, "elsewhere"))
    real = Open3.method(:capture3)
    Open3.stub(:capture3, ->(*args) { flunk "ran #{args.inspect}" if args.include?("ls-remote"); real.call(*args) }) do
      assert_raises(Shotgun::Error) { Shotgun::SessionRefs.list(@tmp, @clone) }
    end
  end

  def test_refuses_a_symlink_under_git
    File.symlink(@tmp, File.join(@clone, ".git", "refs", "evil"))
    assert_raises(Shotgun::Error) { Shotgun::SessionRefs.list(@tmp, @clone) }
  end

  def test_asks_the_strict_wrapped_upload_pack
    seen = nil
    real = Open3.method(:capture3)
    Open3.stub(:capture3, ->(*args) { seen = args if args.include?("ls-remote"); real.call(*args) }) do
      Shotgun::SessionRefs.list(@tmp, @clone, wrap: ["env"])
    end
    i = seen.index("--upload-pack")
    assert_equal "env git upload-pack --strict", seen[i + 1]
    assert_equal File.join(@clone, ".git"), seen.last
    assert_equal [Shotgun::GitDir::CLEAN_ENV, "git", "-C"], seen[0, 3], "the same clean git env as the rest of shotgun"
  end

  def test_parse_ignores_everything_but_head_and_branches
    out = "ref: refs/heads/a\tHEAD\n#{"a" * 40}\tHEAD\n#{"b" * 40}\trefs/heads/a\n" \
          "#{"c" * 40}\trefs/tags/v1\n#{"d" * 40}\trefs/heads/x/y\njunk\n"
    assert_equal({head: "refs/heads/a", branches: {"a" => "b" * 40, "x/y" => "d" * 40}}, Shotgun::SessionRefs.parse(out))
  end

  private

  def rev(ref) = Open3.capture2("git", "-C", @clone, "rev-parse", ref).first.strip
end
