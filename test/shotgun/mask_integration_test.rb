require_relative "../integration_helper"
require "open3"
require "fileutils"
require "tmpdir"

# Secrets in the workspace stay unreadable (enhancements/archive/workspace-secret-masking.md):
# a real sandbox sees an empty file where .env was, can't write through it,
# and the host file is unchanged afterwards.
class Shotgun::MaskIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  SECRET = "MODEL_API_KEY=sk-live-do-not-leak\n"

  # prints the masked file's bytes between markers, then tries every way to
  # change or move it
  PROBE = <<~SH
    root=$1
    printf '<%s>' "$(cat "$root/.env")"
    echo; ls -l "$root/.env"
    echo x > "$root/.env" && echo WRITE-OK
    rm -f "$root/.env" && echo RM-OK
    mv "$root/.env" "$root/moved" && echo MV-OK
    printf '<%s>' "$(cat "$root/config/master.key")"
    printf '[%s]' "$(cat "$root/.env.example")"
    exit 0
  SH

  def secret_repo(dir)
    FileUtils.mkdir_p(File.join(dir, "config"))
    File.write(File.join(dir, ".env"), SECRET)
    File.write(File.join(dir, ".env.example"), "MODEL_API_KEY=\n")
    File.write(File.join(dir, "config", "master.key"), "0123abcd\n")
    sandbox_repo(dir)
  end

  def assert_masked(out, dir)
    assert_equal 2, out.scan("<>").size, "both secrets read as empty"
    assert_match(%r{^-r--r--r-- .* 0 .*/\.env$}, out, "an empty read-only file")
    assert_includes out, "[MODEL_API_KEY=]", "the template stays readable"
    refute_match(/sk-live|0123abcd/, out)
    refute_match(/WRITE-OK|RM-OK|MV-OK/, out)
    assert_equal SECRET, File.read(File.join(dir, ".env")), "the host file is unchanged"
    assert_equal "0123abcd\n", File.read(File.join(dir, "config", "master.key"))
    refute File.exist?(File.join(dir, "moved"))
  end

  def test_repo_profile_masks_env_and_master_key
    Dir.mktmpdir do |dir|
      secret_repo(dir)
      out, err, status = Open3.capture3(exe, "run", dir, "--", "sh", "-c", PROBE, "probe", "/workspace")
      assert_equal 0, status.exitstatus, out + err
      assert_masked(out, dir)
    end
  end

  # a `mask` directory is an empty read-only tmpfs: none of the host
  # directory's files show through, and nothing can be created in it
  def test_masked_directory_is_empty_and_read_only
    Dir.mktmpdir do |dir|
      sandbox_repo(dir)
      FileUtils.mkdir_p(File.join(dir, "secrets"))
      File.write(File.join(dir, "secrets", "token"), "tok-123\n")
      File.write(File.join(dir, ".pi-sandbox"), %(mask = ["secrets/"]\n))
      script = 'printf "<%s>" "$(ls -A /workspace/secrets)"; touch /workspace/secrets/x && echo TOUCH-OK; exit 0'
      out, err, status = Open3.capture3(exe, "run", dir, "--", "sh", "-c", script)
      assert_equal 0, status.exitstatus, out + err
      assert_includes out, "<>"
      refute_match(/token|TOUCH-OK/, out.sub(/\A.*launching agent…\n/m, ""))
      assert_equal %w[token], Dir.children(File.join(dir, "secrets"))
    end
  end

  # git mode's /host is the checkout itself: the secrets are masked there
  def test_git_mode_masks_secrets_under_host
    Dir.mktmpdir do |dir|
      git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
      system(*git, "init", "-q", "-b", "main", dir, exception: true)
      File.write(File.join(dir, ".gitignore"), ".env\nconfig/master.key\n")
      File.write(File.join(dir, ".pi-sandbox"), "git = true\n")
      system(*git, "-C", dir, "add", ".", exception: true)
      system(*git, "-C", dir, "commit", "-q", "-m", "init", exception: true)
      secret_repo(dir)
      out, err, status = Open3.capture3(exe, "run", "--yolo", dir, "--", "sh", "-c",
                                        "#{PROBE.sub("exit 0\n", "")}test ! -e /workspace/.env && echo CLONE-CLEAN",
                                        "probe", "/host")
      assert_equal 0, status.exitstatus, out + err
      assert_masked(out, dir)
      assert_includes out, "CLONE-CLEAN", "the clone never held the gitignored secret"
    end
  end

  # Nested containers bind from inside the outer sandbox. A recursive bind of
  # /workspace carries the overlay along; a non-recursive one, and an unmount
  # from a user namespace the agent makes, are refused by the kernel.
  def test_compose_nested_container_cannot_bypass_the_mask
    Dir.mktmpdir do |dir|
      secret_repo(dir)
      File.write(File.join(dir, "compose.yml"), "services: {}\n")
      script = <<~SH
        printf 'nested<%s>\\n' "$(podman run --rm -v /workspace:/w docker.io/library/busybox:latest cat /w/.env /w/.env.example)"
        podman run --rm --mount type=bind,src=/workspace,dst=/w,bind-nonrecursive docker.io/library/busybox:latest cat /w/.env \
          && echo NONRECURSIVE-READ
        unshare -Urm sh -c 'umount /workspace/.env && cat /workspace/.env' && echo UMOUNT-OK
        unshare -Urm sh -c 'mkdir -p /tmp/w && mount --bind /workspace /tmp/w && cat /tmp/w/.env' && echo BIND-OK
        exit 0
      SH
      out, err, status = Open3.capture3(exe, "run", dir, "--", "sh", "-c", script)
      assert_equal 0, status.exitstatus, out + err
      # the template beside it reads fine, so the empty result is the mask,
      # not a failed nested run
      assert_includes out, "nested<MODEL_API_KEY=>", out + err
      refute_match(/sk-live|NONRECURSIVE-READ|UMOUNT-OK|BIND-OK/, out, out + err)
      assert_equal SECRET, File.read(File.join(dir, ".env"))
    end
  end
end
