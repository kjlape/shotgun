require "date"
require "json"
require "shotgun"

# A real agent-key store under a tmp HOME, made through Signing.create (so it
# is what the launcher will read). Later slices require this read-only.
module SigningHelper
  module_function

  # @param home [String] a tmp HOME (never the real one)
  # @return [Shotgun::Signing::Key]
  def with_signing_key(home, expires: (Date.today + 30).iso8601, name: "Test agent", email: "agent@example.test")
    Shotgun::Signing.create(name: name, email: email, expires: expires, today: Date.today, home: home)
  end

  # Rewrites key.json's expires to yesterday.
  def write_expired_key(home)
    meta = File.join(Shotgun::Signing.dir(home), Shotgun::Signing::META)
    data = JSON.parse(File.read(meta)).merge("expires" => (Date.today - 1).iso8601)
    File.write(meta, JSON.pretty_generate(data) + "\n")
  end

  def ssh_keygen? = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).any? { |d| File.executable?(File.join(d, "ssh-keygen")) }
end
