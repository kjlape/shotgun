require "json"
require "fileutils"
require "tmpdir"

# Fakes and fixtures shared by the Images test files.
module Shotgun::ImagesTestHelper
  IMAGE_ID = "sha256:#{"ab" * 32}"
  GOOD_CONFIG = {"User" => "dev", "WorkingDir" => "/workspace",
                 "Entrypoint" => [Shotgun::Images::ENTRYPOINT]}.freeze

  private

  def result(status = 0, out: "", err: "")
    Shotgun::Images::Result.new(status, out, err)
  end

  # A podman stand-in for build + verify: `build` writes the iidfile,
  # `image inspect` answers the given Config overrides, the probe `run`
  # answers the given lines.
  def fake_podman(iid: IMAGE_ID, config: {}, probe: "65535\n65535\ndev\nexecutable\n",
                  probe_status: 0, probe_err: "")
    lambda do |argv|
      case argv[1]
      when "build"
        File.write(argv[argv.index("--iidfile") + 1], iid)
        result
      when "image" then result(out: JSON.generate([{"Config" => GOOD_CONFIG.merge(config)}]))
      when "run" then result(probe_status, out: probe, err: probe_err)
      else flunk "unexpected podman call #{argv.inspect}"
      end
    end
  end

  # A contract-passing recipe (unit builds never run podman, so it needs no
  # real base or companions).
  def contract_recipe
    <<~CONTAINERFILE
      FROM docker.io/library/alpine:3.24
      USER dev
      WORKDIR /workspace
      ENTRYPOINT ["#{Shotgun::Images::ENTRYPOINT}"]
    CONTAINERFILE
  end

  # Writes a containerfile at sandbox/Containerfile in a fresh repo and yields
  # the repo and rel path.
  def with_containerfile(text)
    Dir.mktmpdir do |tmp|
      repo = File.join(File.realpath(tmp), "repo")
      FileUtils.mkdir_p(File.join(repo, "sandbox"))
      File.write(File.join(repo, "sandbox", "Containerfile"), text)
      yield repo, "sandbox/Containerfile"
    end
  end

  # The approval snapshot build expects: the path as written plus the digest
  # of these exact bytes.
  def approved(text)
    {path: "sandbox/Containerfile", digest: Shotgun::Images.digest(text)}
  end
end
