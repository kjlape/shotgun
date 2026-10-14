require_relative "error"
require "open3"

class Shotgun::Images
  # Pulls a named image if it isn't present locally. One imperative shell for
  # podman image operations, shared by later sandbox-image-config slices.
  #
  # No-op when `podman image exists <image>` succeeds (exit 0); otherwise
  # `podman pull <image>`. A nonzero existence probe just means "missing" and
  # is not an error; a failed pull raises Shotgun::Error with the image name
  # and podman's own stderr so the CLI reports it instead of exec-ing an argv
  # podman would refuse.
  #
  # @param image [String, nil] the named image; nil or "" (absent key) is a
  #   no-op returning nil
  # @param runner [#call(Array<String>) -> [Integer, String]] shell seam: runs
  #   the argv and returns [exit status, stderr]. Defaults to Open3 capture3 of
  #   `podman`; tests inject a fake so no podman ever runs.
  # @return [String, nil] the image, or nil when absent
  # @raise [Shotgun::Error] when the pull fails
  def self.ensure_pulled(image, runner: method(:shell))
    return nil if image.nil? || image.empty?

    status, = runner.(["podman", "image", "exists", image])
    return image if status.zero?

    status, err = runner.(["podman", "pull", image])
    raise Shotgun::Error, "failed to pull image #{image}: #{err.strip}" unless status.zero?

    image
  end

  # @param argv [Array<String>]  @return [Array(Integer, String)] [exit status, stderr]
  def self.shell(argv)
    _, err, status = Open3.capture3(*argv)
    [status.exitstatus.to_i, err]
  end
end
