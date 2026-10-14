require_relative "../integration_helper"
require "fileutils"
require "tmpdir"

# Full slice integration is deferred to 05; here the marked test proves the
# contract check does not reject the real default recipe: a copy of
# container/Containerfile (with its three companion files — the recipe only
# builds with them) builds under the per-repo tag.
class Shotgun::ImagesIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  def test_builds_a_copy_of_the_default_recipe
    Dir.mktmpdir do |tmp|
      repo = File.join(File.realpath(tmp), "repo")
      FileUtils.mkdir_p(repo)
      FileUtils.touch(File.join(repo, "Gemfile"))
      %w[Containerfile storage.conf containers.conf entrypoint.sh].each do |file|
        FileUtils.cp(File.expand_path("../../container/#{file}", __dir__), repo)
      end

      recipe = File.read(File.join(repo, "Containerfile"))
      image = Shotgun::Images.build(repo, "Containerfile",
                                    approved: {path: "Containerfile", digest: Shotgun::Images.digest(recipe)})
      assert_equal Shotgun::Images.repo_image(repo), image
    end
  end

  # The byte recheck fires before podman is ever invoked: approved bytes A,
  # on-disk bytes B must abort, not build.
  def test_build_refuses_bytes_that_changed_since_the_approval
    Dir.mktmpdir do |tmp|
      repo = File.join(File.realpath(tmp), "repo")
      FileUtils.mkdir_p(repo)
      FileUtils.touch(File.join(repo, "Gemfile"))
      %w[Containerfile storage.conf containers.conf entrypoint.sh].each do |file|
        FileUtils.cp(File.expand_path("../../container/#{file}", __dir__), repo)
      end

      stale = {path: "Containerfile", digest: Shotgun::Images.digest("FROM scratch\n")}
      error = assert_raises(Shotgun::Error) do
        Shotgun::Images.build(repo, "Containerfile", approved: stale)
      end
      assert_match(/Containerfile: containerfile changed since approval/, error.message)
    end
  end
end
