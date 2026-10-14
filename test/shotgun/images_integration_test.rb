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
      begin
        image = Shotgun::Images.build(repo, "Containerfile",
                                      approved: {path: "Containerfile", digest: Shotgun::Images.digest(recipe)})
        assert_equal Shotgun::Images.repo_image(repo), image
      ensure
        # The tag hashes a fresh tmpdir path, so each run would leave a new one.
        system("podman", "rmi", "-f", Shotgun::Images.repo_image(repo), out: File::NULL, err: File::NULL)
      end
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

  # REVIEW.md finding 1, checked against podman itself: every step podman
  # reports running must appear on Shotgun's approval list. The recipes cover
  # the continued comment, comments and blanks inside a continuation, a
  # backslash with trailing blanks, a final continuation, and `# escape=`.
  def test_every_step_podman_runs_is_on_the_approval_list
    recipes = {
      "continuation" => "FROM localhost/shotgun-agent:latest\n# merely a comment \\\n" \
                        "RUN echo REVIEW_HIDDEN_INSTRUCTION\nRUN echo a \\\n   # mid comment \\\n\n  b\n" \
                        "RUN echo e \\  \n  f\n  # indented comment \\\nRUN echo g \\",
      "escape" => "# escape=`\nFROM localhost/shotgun-agent:latest\nRUN echo a `\n  b\n" \
                  "# c \\\nRUN echo d \\\nRUN echo e\n"
    }
    recipes.each do |name, recipe|
      Dir.mktmpdir do |tmp|
        File.write(File.join(tmp, "Containerfile"), recipe)
        tag = "localhost/shotgun-parser-check-#{Process.pid}-#{name}:test"
        begin
          out, status = Open3.capture2e("podman", "build", "--no-cache", "-t", tag,
                                        "-f", File.join(tmp, "Containerfile"), tmp)
          assert status.success?, out
          steps = out.scan(%r{^STEP \d+/\d+: (.*)$}).flatten.map { |s| s.strip.gsub(/\s+/, " ") }
          refute_empty steps, out
          assert_equal steps, Shotgun::Images.instructions(recipe), "#{name}: podman ran\n#{out}"
        ensure
          system("podman", "rmi", "-f", tag, out: File::NULL, err: File::NULL)
        end
      end
    end
  end
end
