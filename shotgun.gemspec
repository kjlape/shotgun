Gem::Specification.new do |s|
  s.name = "shotgun"
  s.version = "0.1.0"
  s.summary = "Sandboxed launcher for agent work on client repos"
  s.description = "Detects a capability profile from repo files and launches the agent inside a rootless container whose only writable host path is the repo."
  s.authors = ["Kaleb Lape"]
  s.files = Dir["exe/*", "lib/**/*.rb"]
  s.executables = ["shotgun"]
  s.required_ruby_version = ">= 3.2"
  s.add_development_dependency "rake", "~> 13.0"
  s.add_dependency "toml-rb", "~> 2.0"
  s.add_development_dependency "minitest", "~> 5.0"
end
