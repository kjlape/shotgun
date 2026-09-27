require "digest"

class Shotgun::Slug
  # Maps an absolute repo dir to e.g. "shotgun-clientrails-a1b2c3".
  # Deterministic across processes (Digest::SHA256 of the path, first 6 hex chars).
  # @param repo_dir [String] @return [String]
  def self.state_volume(repo_dir)
    abs = File.expand_path(repo_dir)
    hash = Digest::SHA256.hexdigest(abs)[0, 6]
    "shotgun-#{File.basename(abs).downcase.gsub(/[^a-z0-9]+/, "")}-#{hash}"
  end
end
