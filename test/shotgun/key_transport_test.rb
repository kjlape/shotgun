require_relative "../test_helper"
require "fileutils"
require "tmpdir"

# KeyTransport's contract and its podman-secret backend, with podman faked:
# exact run flags and paths, the key on stdin only, idempotent teardown, the
# session wrapper's ensure, and clean's listing.
class Shotgun::KeyTransportTest < Minitest::Test
  SECRET = Shotgun::KeyTransport::PodmanSecret
  ID = "20261205-090000-abcd"

  # Records every call; answers from a block (args, stdin) → [out, ok].
  class FakePodman
    attr_reader :calls

    def initialize(&answer)
      @calls = []
      @answer = answer || ->(_args, _stdin) { ["", true] }
    end

    def call(args, stdin = nil)
      @calls << [args, stdin]
      @answer.call(args, stdin)
    end
  end

  def setup
    @tmp = Dir.mktmpdir
    @key = File.join(@tmp, "agent_ed25519")
    File.binwrite(@key, "-----BEGIN OPENSSH PRIVATE KEY-----\nc2VjcmV0\n-----END OPENSSH PRIVATE KEY-----\n")
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  def test_default_is_the_podman_secret_backend
    assert_equal SECRET, Shotgun::KeyTransport::DEFAULT
  end

  def test_names_paths_and_args_are_exact
    assert_equal "shotgun-signing-#{ID}", SECRET.name(ID)
    assert_equal "/run/secrets/shotgun-signing-#{ID}", SECRET.key_path(ID)
    assert_equal ["--secret", "shotgun-signing-#{ID},type=mount,target=/run/secrets/shotgun-signing-#{ID}," \
                              "uid=65535,gid=65535,mode=0400"], SECRET.args(ID)
  end

  def test_swap_id_renames_the_secret_with_the_rest_of_the_argv
    swapped = Shotgun::Session.swap_id(SECRET.args(ID), ID, "20261205-090000-wxyz")
    assert_equal SECRET.args("20261205-090000-wxyz"), swapped
  end

  def test_prepare_sends_the_key_on_stdin_only
    podman = FakePodman.new
    SECRET.prepare(ID, @key, podman: podman)
    assert_equal 1, podman.calls.size
    args, stdin = podman.calls.first
    assert_equal ["secret", "create", "--label", "shotgun.session=#{ID}", "shotgun-signing-#{ID}", "-"], args
    assert_equal File.binread(@key), stdin
    refute(args.any? { |a| a.include?("c2VjcmV0") || a.include?("PRIVATE KEY") }, "no key bytes in argv")
  end

  # the real runner: no env hash, argv as given, the key only as stdin_data
  def test_the_default_runner_passes_stdin_and_no_env
    seen = nil
    status = Struct.new(:ok) { def success? = ok }.new(true)
    fake = lambda do |*argv, **opts|
      seen = [argv, opts]
      ["", "", status]
    end
    Open3.stub(:capture3, fake) { SECRET.prepare(ID, @key) }
    argv, opts = seen
    assert_equal ["podman", "secret", "create", "--label", "shotgun.session=#{ID}", "shotgun-signing-#{ID}", "-"], argv
    assert_equal({stdin_data: File.binread(@key)}, opts)
  end

  def test_prepare_raises_without_the_key_or_on_a_podman_failure
    podman = FakePodman.new
    assert_raises(Shotgun::Error) { SECRET.prepare(ID, File.join(@tmp, "missing"), podman: podman) }
    assert_empty podman.calls

    failing = FakePodman.new { ["Error: secret name in use", false] }
    err = assert_raises(Shotgun::Error) { SECRET.prepare(ID, @key, podman: failing) }
    assert_match(/secret name in use/, err.message)
    refute_match(/c2VjcmV0/, err.message)
  end

  def test_prepare_rejects_an_invalid_id
    assert_raises(Shotgun::Error) { SECRET.prepare("../x", @key, podman: FakePodman.new) }
  end

  def test_teardown_removes_and_swallows_no_such_secret
    podman = FakePodman.new
    assert_equal [], SECRET.teardown(ID, podman: podman)
    assert_equal [["secret", "rm", "shotgun-signing-#{ID}"]], podman.calls.map(&:first)

    gone = FakePodman.new { [%(Error: no secret with name or id "shotgun-signing-#{ID}": no such secret), false] }
    assert_equal [], SECRET.teardown(ID, podman: gone)
  end

  def test_teardown_warns_on_any_other_failure_and_never_raises
    broken = FakePodman.new { ["podman is not installed", false] }
    lines = SECRET.teardown(ID, podman: broken)
    assert_equal 1, lines.size
    assert_match(/\Ashotgun: podman secret rm shotgun-signing-#{ID} failed: podman is not installed/, lines.first)
  end

  def test_remove_raises_on_failure_and_refuses_other_names
    assert_raises(Shotgun::Error) { SECRET.remove("shotgun-signing-x", podman: FakePodman.new { ["boom", false] }) }
    podman = FakePodman.new
    assert_raises(Shotgun::Error) { SECRET.remove("someone-elses-secret", podman: podman) }
    assert_empty podman.calls
  end

  def test_list_maps_names_to_ids_and_ignores_other_secrets
    podman = FakePodman.new do |args, _stdin|
      ["shotgun-signing-#{ID}\nshotgun-signing-20261205-080000-efgh\nmy-db-password\nshotgun-signing-\n", true]
    end
    assert_equal({ID => "shotgun-signing-#{ID}", "20261205-080000-efgh" => "shotgun-signing-20261205-080000-efgh"},
                 SECRET.list(podman: podman))
    assert_equal ["secret", "ls", "--filter", "name=shotgun-signing-", "--format", "{{.Name}}"], podman.calls.first.first
  end

  def test_list_is_empty_when_podman_cant_be_asked
    assert_equal({}, SECRET.list(podman: FakePodman.new { ["podman is not installed", false] }))
  end

  def test_with_session_prepares_yields_and_tears_down
    podman = FakePodman.new
    value = Shotgun::KeyTransport.with_session(SECRET, ID, @key, podman: podman) do
      assert_equal [%w[secret create]], podman.calls.map { |a, _| a.first(2) }
      :done
    end
    assert_equal :done, value
    assert_equal %w[create rm], podman.calls.map { |a, _| a[1] }
  end

  def test_with_session_tears_down_when_the_block_raises
    podman = FakePodman.new
    assert_raises(RuntimeError) do
      Shotgun::KeyTransport.with_session(SECRET, ID, @key, podman: podman) { raise "agent crashed" }
    end
    assert_equal %w[create rm], podman.calls.map { |a, _| a[1] }
  end

  def test_with_session_tears_down_after_a_failed_prepare_and_keeps_its_error
    podman = FakePodman.new { |args, _| args[1] == "create" ? ["Error: boom", false] : ["", true] }
    ran = false
    err = assert_raises(Shotgun::Error) do
      Shotgun::KeyTransport.with_session(SECRET, ID, @key, podman: podman) { ran = true }
    end
    refute ran
    assert_match(/boom/, err.message)
    assert_equal %w[create rm], podman.calls.map { |a, _| a[1] }
  end

  def test_with_session_warns_on_a_failed_teardown_without_masking_the_block
    podman = FakePodman.new { |args, _| args[1] == "rm" ? ["Error: busy", false] : ["", true] }
    _out, err = capture_io do
      assert_equal 1, Shotgun::KeyTransport.with_session(SECRET, ID, @key, podman: podman) { 1 }
    end
    assert_match(/podman secret rm shotgun-signing-#{ID} failed: Error: busy/, err)
  end
end
