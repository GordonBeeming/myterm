#!/usr/bin/env ruby
# Exercise the checked-in path filters without GitHub credentials or a release.
require 'yaml'

ROOT = File.expand_path('..', __dir__)
MATCH_FLAGS = File::FNM_PATHNAME | File::FNM_DOTMATCH

def workflow(name)
  YAML.load_file(File.join(ROOT, '.github', 'workflows', name))
end

def events(name)
  definition = workflow(name)
  definition.fetch('on') { definition.fetch(true) }
end

def matches?(pattern, path)
  # GitHub's trailing ** includes descendants; Ruby needs a final path component.
  glob = pattern.end_with?('**') ? "#{pattern}/*" : pattern
  File.fnmatch?(glob, path, MATCH_FLAGS)
end

def accepts?(event, paths)
  raise 'An event cannot combine paths and paths-ignore' if event.key?('paths') && event.key?('paths-ignore')

  if event.key?('paths-ignore')
    return paths.any? do |path|
      event.fetch('paths-ignore').none? { |pattern| matches?(pattern, path) }
    end
  end

  return true unless event.key?('paths')

  paths.any? do |path|
    included = false
    event.fetch('paths').each do |pattern|
      negative = pattern.start_with?('!')
      glob = negative ? pattern[1..-1] : pattern
      included = !negative if matches?(glob, path)
    end
    included
  end
end

checks = 0
docs = ['README.md', 'AGENTS.md', 'docs/research/notes.md',
        'docs/planning/prototype.html', 'Services/relay/README.md',
        'Packages/MyTermRemote/design.rst', 'Companion/help.mdx', 'LICENSE']
sources = {
  'beta.yml' => ['push', 'Sources/MyTerm/App/MyTermApp.swift'],
  'build.yml' => ['pull_request', 'Sources/MyTerm/App/MyTermApp.swift'],
  'companion.yml' => ['pull_request', 'Companion/App/MyTermCompanionApp.swift'],
  'relay-release.yml' => ['push', 'Services/relay/internal/auth/auth.go']
}

sources.each do |name, (event_name, source)|
  triggers = events(name)
  %w[push pull_request].each do |event|
    next unless triggers.key?(event)

    docs.each do |path|
      raise "#{name} #{event} runs for documentation: #{path}" if accepts?(triggers.fetch(event), [path])
      checks += 1
    end
    raise "#{name} #{event} runs for combined documentation" if accepts?(triggers.fetch(event), docs)
    checks += 1
  end
  raise "#{name} skips product source" unless accepts?(triggers.fetch(event_name), [source])
  raise "#{name} skips mixed source and documentation" unless accepts?(triggers.fetch(event_name), docs + [source])
  checks += 2
end

beta = events('beta.yml')
raise 'Manual beta rebuild is missing' unless beta.key?('workflow_dispatch')
%w[beta.yml build.yml].each do |name|
  raise "Publication workflow fix skips beta: #{name}" unless accepts?(beta.fetch('push'), [".github/workflows/#{name}"])
  checks += 1
end
['.github/FUNDING.yml', '.github/actionlint.yaml', '.github/ISSUE_TEMPLATE/bug.yml'].each do |path|
  raise "Non-release metadata publishes a beta: #{path}" if accepts?(beta.fetch('push'), [path])
  checks += 1
end
test_paths = ['Tests/CoreTests.swift', 'script/test_workflow_paths.rb',
              'Companion/Tests/MachineNavigationTests.swift',
              'Companion/UITests/CompanionTouchTests.swift',
              'Packages/MyTermRemote/Tests/MyTermRemoteTests/AuthenticatedChannelTests.swift',
              'Services/relay/internal/auth/auth_test.go',
              'Services/relay/tests/browser/fixture/main.go',
              'Services/push-gateway/internal/apns/client_test.go',
              'script/zsh_shim_test.sh', 'script/channel_isolation_test.sh',
              'script/codex_shim_test.sh', 'script/archive_test_app.sh']
test_paths.each do |path|
  raise "Test-only change publishes a beta: #{path}" if accepts?(beta.fetch('push'), [path])
  checks += 1
end
raise 'Combined test-only changes publish a beta' if accepts?(beta.fetch('push'), test_paths)
raise 'Tests mixed with product source skip beta' unless accepts?(beta.fetch('push'), test_paths + ['Sources/MyTerm/App/MyTermApp.swift'])
raise 'Relay source no longer publishes a beta' unless accepts?(beta.fetch('push'), ['Services/relay/internal/auth/auth.go'])
checks += 2
raise 'Release packaging no longer publishes a beta' unless accepts?(beta.fetch('push'), ['Packaging/Info.plist'])
raise 'Runtime build scripts no longer publish a beta' unless accepts?(beta.fetch('push'), ['script/build_and_run.sh'])
companion = events('companion.yml')
raise 'Manual TestFlight upload is missing' unless companion.key?('workflow_dispatch')
companion_only = ['Companion/App/MyTermCompanionApp.swift', '.github/workflows/companion.yml',
                  'script/companion_release.py', 'script/deploy_companion_testflight.sh']
companion_only.each do |path|
  %w[push pull_request].each do |event|
    raise "Companion #{event} skips #{path}" unless accepts?(companion.fetch(event), [path])
    checks += 1
  end
  raise "Companion-only change publishes a macOS beta: #{path}" if accepts?(beta.fetch('push'), [path])
  checks += 1
end
['Sources/MyTermCore/WorkspaceStore.swift', 'Sources/MyTermUI/Theme.swift',
 'Packages/MyTermRemote/Sources/MyTermRemote/PairingCrypto.swift', 'script/beta_release.py'].each do |path|
  %w[push pull_request].each do |event|
    raise "Companion #{event} skips its dependency: #{path}" unless accepts?(companion.fetch(event), [path])
    checks += 1
  end
end
['Sources/MyTerm/App/MyTermApp.swift', 'Packaging/Info.plist'].each do |path|
  %w[push pull_request].each do |event|
    raise "Companion #{event} runs for macOS-only change: #{path}" if accepts?(companion.fetch(event), [path])
    checks += 1
  end
end
['Companion/Tests/MachineNavigationTests.swift', 'Services/relay/internal/auth/auth.go',
 'Sources/MyTermPlatform/RemoteBrowserRenderer.swift'].each do |path|
  raise "Companion uploads for a test-only or backend change: #{path}" if accepts?(companion.fetch('push'), [path])
  raise "Companion PR skips validation for #{path}" unless accepts?(companion.fetch('pull_request'), [path])
  checks += 2
end
mixed = companion_only + ['Sources/MyTerm/App/MyTermApp.swift']
raise 'Mixed changes skip macOS beta' unless accepts?(beta.fetch('push'), mixed)
raise 'Mixed changes skip Companion deployment' unless accepts?(companion.fetch('push'), mixed)
checks += 2
beta_jobs = workflow('beta.yml').fetch('jobs')
raise 'macOS beta still calls Companion' if beta_jobs.values.any? { |job| job['uses'] == './.github/workflows/companion.yml' }
raise 'macOS publication depends on an unrelated job' unless beta_jobs.fetch('publish').fetch('needs').sort == %w[macos source]
deploy = workflow('companion.yml').fetch('jobs').fetch('deploy-beta')
raise 'TestFlight upload bypasses validation' unless deploy.fetch('needs').sort == %w[ios relay-browser relay-cloudflare remote-core services source]
deploy_steps = deploy.fetch('steps')
guard = deploy_steps.index { |step| step['id'] == 'current' }
archive = deploy_steps.index { |step| step['name'] == 'Archive, validate, and upload' }
raise 'TestFlight signing bypasses the main ref guard' unless guard && archive && guard < archive &&
  deploy_steps.fetch(archive).fetch('if').include?("steps.current.outputs.upload == 'true'")
checks += 4
%w[build.yml relay-release.yml].each do |name|
  raise "#{name} lost its release trigger" unless events(name).key?('release')
end
puts "Passed #{checks + 6} workflow path and trigger checks."
