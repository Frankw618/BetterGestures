#!/usr/bin/env ruby
# Capture both production versions and compile Finder trials without launching anything.
require 'digest'
require 'fileutils'
require 'json'
require 'open3'
require 'securerandom'

abort 'usage: ruby Support/QuickLookAcceptance/build.rb NEW_OUTPUT_DIRECTORY' unless ARGV.length == 1
repo = File.realpath(File.join(__dir__, '../..'))
output = File.expand_path(ARGV.first)
baseline = '81af6f9677eec061e9a7d8a78a90bdef77f52f2c'
FileUtils.mkdir_p(File.dirname(output))
Dir.mkdir(output) # This builder owns a fresh directory; retries preserve failed evidence.

def git(repo, *args)
  text, status = Open3.capture2('git', '-C', repo, *args)
  raise "Git failed: #{args.first}" unless status.success?
  text
end

def build31_source(path, source)
  case File.basename(path)
  when 'PointerWindow.swift'
    signature = '@MainActor static func interactiveWindow(at point: CGPoint) -> CGWindowID? {'
    source = RoutingSource.replace_once(source, signature, signature + "\n        Probe.recordHit()")
    focus = 'systemQuery { readElement($0, kAXFocusedUIElementAttribute) }'
    source = RoutingSource.replace_once(source, focus, "Probe.recordFocus()\n        return " + focus)
  when 'ShortcutSender.swift'
    source = RoutingSource.restrict_sender(source)
  end
  RoutingSource.check_endpoints!(path, source)
  source
end

def compile(*arguments)
  raise 'Swift compilation failed' unless system('/usr/bin/xcrun', 'swiftc', *arguments)
end

fixture = File.join(output, 'fixture')
Dir.mkdir(fixture)
fixture_hashes = {}
tools = %w[FinderTrial.swift build.rb run.rb README.md].map { |n| "Support/QuickLookAcceptance/#{n}" }
legacy_adapter = 'Support/Acceptance/routing_source.rb'
fixture_binding = 'Support/Acceptance/FixtureRoutingPlatform.swift'
system_binding = 'Sources/BetterGestures/ShortcutRoutingPlatform.swift'
(tools + [legacy_adapter, fixture_binding]).each do |relative|
  bytes = File.binread(File.join(repo, relative))
  dest = File.join(fixture, relative)
  FileUtils.mkdir_p(File.dirname(dest))
  File.binwrite(dest, bytes)
  fixture_hashes[relative] = Digest::SHA256.hexdigest(bytes)
end
require File.join(fixture, legacy_adapter)
RoutingSource.check_endpoints!(fixture_binding, File.binread(File.join(fixture, fixture_binding)))

sample_folder = "BetterGestures Quick Look #{SecureRandom.hex(6)}"
samples = File.join(output, sample_folder)
Dir.mkdir(samples)
text_sample = Dir.glob('/usr/share/vim/vim*/compiler/README.txt').sort.last
raise 'System Vim text sample missing' unless text_sample
sample_hashes = {}
['/usr/share/doc/bash/article.pdf', text_sample].each do |path|
  name = File.basename(path)
  FileUtils.cp(path, File.join(samples, name))
  sample_hashes[name] = { 'source' => path, 'sha256' => Digest::SHA256.file(File.join(samples, name)).hexdigest }
end

repository_head = git(repo, 'rev-parse', 'HEAD').strip
builds = %w[baseline candidate].map do |variant|
  read_source = lambda do |path|
    variant == 'baseline' ? git(repo, 'show', "#{baseline}:#{path}") : File.binread(File.join(repo, path))
  end
  core = if variant == 'baseline'
    git(repo, 'ls-tree', '-r', '--name-only', baseline, '--', 'Sources/GestureCore').lines.map(&:chomp).select { |p| p.end_with?('.swift') }
  else
    Dir.glob('Sources/GestureCore/*.swift', base: repo)
  end.sort
  folder = File.join(output, variant)
  Dir.mkdir(folder)
  inputs = {}
  mirrors = {}
  names = variant == 'candidate' ? RoutingSource::CURRENT : %w[GestureOutcome PointerWindow ShortcutSender WindowFocus]
  routing_files = names.map { |name| "Sources/BetterGestures/#{name}.swift" }
  routing_files << 'Support/FocusAcceptance/FixtureTypes.swift' if variant == 'baseline'
  (core + routing_files).each do |relative|
    original = read_source.call(relative)
    inputs[relative] = Digest::SHA256.hexdigest(original)
    compiled = if variant == 'baseline'
      build31_source(relative, original)
    else
      RoutingSource.check_endpoints!(relative, original)
      original
    end
    path = File.join(folder, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, compiled)
    mirrors[relative] = Digest::SHA256.hexdigest(compiled)
  end
  compiler_inputs = routing_files.map { |path| File.join(folder, path) }
  if variant == 'candidate'
    platform = read_source.call(system_binding)
    File.binwrite(File.join(folder, system_binding), platform)
    inputs[system_binding] = Digest::SHA256.hexdigest(platform)
    compiler_inputs << File.join(fixture, fixture_binding)
  end
  kit = variant == 'candidate' ? RoutingSource.snapshot_focus_kit(repo, folder, inputs, mirrors) : nil
  source_hash = Digest::SHA256.hexdigest(JSON.generate(inputs.sort.to_h))
  data = { 'variant' => variant, 'source' => variant == 'baseline' ? 'git' : 'working-tree',
           'revision' => variant == 'baseline' ? baseline : repository_head, 'sourceInputSHA256' => source_hash,
           'repository' => repo, 'evidenceDirectory' => output, 'originalInputs' => inputs,
           'compiledSources' => mirrors, 'fixture' => fixture_hashes, 'sampleFolder' => sample_folder, 'samples' => sample_hashes }
  [folder, variant, core, compiler_inputs, data, kit]
end

builds.each do |folder, variant, core, compiler_inputs, manifest, kit|
  flags = ['-O', '-whole-module-optimization', '-swift-version', '6', '-module-cache-path', File.join(output, 'module-cache')]
  compile(*flags, '-emit-library', '-static', '-emit-module', '-module-name', 'GestureCore',
          '-emit-module-path', File.join(folder, 'GestureCore.swiftmodule'), *core.map { |n| File.join(folder, n) },
          '-o', File.join(folder, 'libGestureCore.a'))
  executable = File.join(folder, 'FinderTrial')
  conditions = variant == 'candidate' ? %w[-D CLOSE_FOCUS_CANDIDATE] : []
  libraries = RoutingSource.link_focus_kit(folder, kit) { |*args| compile(*flags, *args) }
  compile(*flags, *conditions, *libraries, '-I', folder, '-L', folder, '-lGestureCore', *compiler_inputs,
          File.join(fixture, 'Support/QuickLookAcceptance/FinderTrial.swift'), '-o', executable)
  manifest['executableSHA256'] = Digest::SHA256.file(executable).hexdigest
  File.write(File.join(output, "#{variant}-inputs.json"), JSON.pretty_generate(manifest) + "\n")
end
puts "Compiled both Finder trials in #{output}"
