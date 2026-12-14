#!/usr/bin/env ruby
# Compile only; this command never launches a helper or asks for Accessibility access.
require 'fileutils'
require 'digest'
require 'open3'
require 'json'
require 'cgi'

support = File.expand_path(__dir__)
repo = File.expand_path('../..', support)
pipeline = ARGV[2] == '--pipeline'
ARGV.pop if pipeline
baseline_build = ARGV.fetch(1, '31')
# Use the same fixture bytes to validate the CLI before creating any output and to build the replay package.
fixtures = Dir[File.join(support, '*')].select { |file| File.file?(file) }.sort.to_h do |file|
  [File.basename(file), File.binread(file)]
end
protocol = Module.new
protocol.module_eval(fixtures.fetch('protocol.rb'), File.join(support, 'protocol.rb'), 1)
rules = protocol::FocusAcceptanceProtocol
usage = "usage: ruby Support/FocusAcceptance/build.rb NEW_OUTPUT_DIRECTORY [#{rules::BASELINES.keys.join('|')}] " \
        "[--pipeline (#{rules::PIPELINE_BUILDS.join(', ')})]"
baseline = rules::BASELINES[baseline_build]
abort usage unless (1..2).cover?(ARGV.length) && baseline
abort usage if pipeline && !rules::PIPELINE_BUILDS.include?(baseline_build)
output = File.expand_path(ARGV.fetch(0))
claimed_output = false
begin
  FileUtils.mkdir_p(File.dirname(output))
  # The final directory is the ownership boundary. mkdir_p would let two builders share it.
  Dir.mkdir(output)
  claimed_output = true
  identity = ENV['SIGN_IDENTITY']
  unless identity
    identities, status = Open3.capture2('/usr/bin/security', 'find-identity', '-v', '-p', 'codesigning')
    raise 'Cannot read signing identities' unless status.success?
    development = identities.lines.filter_map do |line|
      match = line.match(/\)\s+([A-Fa-f0-9]+)\s+"(Apple Development:[^"]+)"/)
      [match[1], match[2]] if match
    end
    # Match the app builder's renewal handling: identical display names require a fingerprint.
    identity = development.length > 1 && development.map(&:last).uniq.length == 1 ? development.first.first : 'Apple Development'
  end

  def run(*arguments)
    raise "Command failed: #{arguments.first}" unless system(*arguments)
  end
  def bundle(path, executable, identifier, name)
    FileUtils.mkdir_p(File.join(path, 'Contents', 'MacOS'))
    fields = {
      'CFBundleIdentifier' => identifier, 'CFBundleName' => name,
      'CFBundleExecutable' => executable, 'CFBundlePackageType' => 'APPL',
      'CFBundleShortVersionString' => '1.0', 'CFBundleVersion' => '36',
      'LSMinimumSystemVersion' => '15.0', 'NSPrincipalClass' => 'NSApplication'
    }
    entries = fields.map { |key, value| "<key>#{CGI.escapeHTML(key)}</key><string>#{CGI.escapeHTML(value)}</string>" }.join
    File.write(File.join(path, 'Contents', 'Info.plist'), "<?xml version=\"1.0\" encoding=\"UTF-8\"?><!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\"><plist version=\"1.0\"><dict>#{entries}</dict></plist>\n")
  end

  manifest = { 'baseline' => baseline, 'benchmarkTimingVersion' => 2, 'variants' => {}, 'fixture' => {} }
  manifest['pipeline'] = true if pipeline
  fixture = File.join(output, 'fixture')
  Dir.mkdir(fixture)
  # Capture every fixture and production input before invoking a compiler. The replay runner
  # is kept with its matching sender protocol instead of borrowing a future checkout's script.
  fixtures.each do |name, bytes|
    File.binwrite(File.join(fixture, name), bytes)
    manifest['fixture'][name] = Digest::SHA256.hexdigest(bytes)
  end
  %w[routing_source.rb FixtureRoutingPlatform.swift].each do |name|
    bytes = File.binread(File.join(support, '../Acceptance', name))
    File.binwrite(File.join(fixture, name), bytes)
    manifest['fixture'][name] = Digest::SHA256.hexdigest(bytes)
  end
  require File.join(fixture, 'routing_source.rb')
  fixture_platform = File.join(fixture, 'FixtureRoutingPlatform.swift')
  RoutingSource.check_endpoints!(fixture_platform, File.binread(fixture_platform))
  if pipeline
    RoutingSource.check_endpoints!('PipelineTrial.swift', fixtures.fetch('PipelineTrial.swift'))
  end
  archived = rules::ARCHIVES.key?(baseline_build)
  if archived
    # Pin the actual bytes before listing or reading members. Never substitute HEAD or the
    # working tree if the verified archive is missing or a later build has replaced it.
    archive = File.join(output, "build-#{baseline_build}-source-inputs.zip")
    FileUtils.cp(File.join(repo, "build.noindex/validation/build-#{baseline_build}/source-inputs.zip"), archive)
    raise "Build #{baseline_build} archive checksum mismatch" unless Digest::SHA256.file(archive).hexdigest == baseline
    paths, status = Open3.capture2('/usr/bin/unzip', '-Z1', archive)
    raise "Cannot list build #{baseline_build} source archive" unless status.success?
    archived_paths = paths.lines.map(&:chomp)
    raise "Duplicate build #{baseline_build} source" unless archived_paths.uniq == archived_paths
    manifest['productionArchiveSHA256'] = baseline
  end
  builds = %w[baseline candidate].map do |variant|
    legacy_bindings = variant == 'baseline' && %w[31 33].include?(baseline_build)
    frozen = variant == 'baseline' && archived
    destination = File.join(output, variant)
    FileUtils.mkdir_p(destination)
    read_source = lambda do |relative|
      if frozen
        raise "Missing build #{baseline_build} input #{relative}" unless archived_paths.include?(relative)
        text, status = Open3.capture2('/usr/bin/unzip', '-p', archive, relative)
        raise "Cannot read build #{baseline_build} input #{relative}" unless status.success?
        text
      elsif variant == 'baseline'
        text, status = Open3.capture2('git', '-C', repo, 'show', "#{baseline}:#{relative}")
        raise "Missing baseline source #{relative}" unless status.success?
        text
      else
        File.read(File.join(repo, relative))
      end
    end
    inputs = {}
    core_paths = if frozen
      archived_paths.select { |p| File.fnmatch?('Sources/GestureCore/*.swift', p, File::FNM_PATHNAME) }.sort
    elsif variant == 'baseline'
      paths, status = Open3.capture2('git', '-C', repo, 'ls-tree', '-r', '--name-only', baseline, '--', 'Sources/GestureCore')
      raise 'Cannot list baseline GestureCore sources' unless status.success?
      paths.lines.map(&:strip).select { |path| path.end_with?('.swift') }.sort
    else
      Dir[File.join(repo, 'Sources/GestureCore/*.swift')].sort.map { |path| path.delete_prefix(repo + '/') }
    end
    core = core_paths.map do |relative|
      contents = read_source.call(relative)
      RoutingSource.check_endpoints!(relative, contents)
      inputs[relative] = Digest::SHA256.hexdigest(contents)
      FileUtils.mkdir_p(File.join(destination, 'GestureCore'))
      target = File.join(destination, 'GestureCore', File.basename(relative))
      File.write(target, contents)
      target
    end
    names = if frozen
      RoutingSource::ARCHIVED.fetch(baseline_build)
    elsif variant == 'candidate'
      RoutingSource::CURRENT
    else
      %w[GestureOutcome PointerWindow ShortcutSender WindowFocus]
    end
    if pipeline
      names += %w[TouchPipeline TouchPipeline+Live GestureHistory GestureActionDispatcher DebugLogger
                  NativeDragReleaseTracker StationaryThreeAnchorPress TrackpadFrameSample InputFilter]
      names += %w[OverviewSwipe] if variant == 'candidate'
    end
    sources = names.map do |name|
      relative = "Sources/BetterGestures/#{name}.swift"
      contents = read_source.call(relative)
      inputs[relative] = Digest::SHA256.hexdigest(contents)
      if name == 'InputFilter'
        # Only the value types shared with TouchPipeline. No HID or event tap.
        parts = contents.split('/// Captures a trackpad button press', -1)
        raise 'Unexpected input declarations' unless parts.length == 2 && parts.first.include?('struct TrackpadPress:')
        contents = parts.first
      end
      if legacy_bindings
        contents = RoutingSource.restrict_sender(contents) if name == 'ShortcutSender'
        contents = RoutingSource.count_baseline_window_list(contents) if name == 'PointerWindow'
      end
      RoutingSource.check_endpoints!(relative, contents)
      target = File.join(destination, name + '.swift')
      File.write(target, contents)
      target
    end
    if legacy_bindings
      relative = 'Support/FocusAcceptance/FixtureTypes.swift'
      contents = read_source.call(relative)
      inputs[relative] = Digest::SHA256.hexdigest(contents)
      RoutingSource.check_endpoints!(relative, contents)
      shim = File.join(destination, 'FixtureTypes.swift')
      File.binwrite(shim, contents)
      sources << shim
    else
      relative = 'Sources/BetterGestures/ShortcutRoutingPlatform.swift'
      contents = read_source.call(relative)
      inputs[relative] = Digest::SHA256.hexdigest(contents)
      File.binwrite(File.join(destination, 'ShortcutRoutingPlatform.swift'), contents)
      sources << fixture_platform
    end
    manifest['variants'][variant] = inputs
    { variant: variant, destination: destination, core: core, sources: sources }
  end

  %w[Receiver Host].each do |kind|
    app = File.join(output, "#{kind}.app")
    bundle(app, 'receiver', "local.bettergestures.focus29.#{kind.downcase}", "Focus acceptance #{kind}")
    run('/usr/bin/xcrun', 'clang', '-fobjc-arc', '-O2', File.join(fixture, 'Receiver.m'),
        '-framework', 'AppKit', '-framework', 'CoreGraphics', '-o', File.join(app, 'Contents/MacOS/receiver'))
    run('/usr/bin/codesign', '--force', '--timestamp=none', '--sign', identity, app)
  end

  compiler = ['/usr/bin/xcrun', 'swiftc', '-O', '-whole-module-optimization', '-swift-version', '6',
              '-module-cache-path', File.join(output, 'module-cache')]
  builds.each do |build|
    variant = build.fetch(:variant)
    destination = build.fetch(:destination)
    run(*compiler, '-emit-library', '-static', '-emit-module', '-module-name', 'GestureCore',
        '-emit-module-path', File.join(destination, 'GestureCore.swiftmodule'), *build.fetch(:core),
        '-o', File.join(destination, 'libGestureCore.a'))
    app = File.join(output, "#{variant.capitalize}Sender.app")
    bundle(app, 'sender', "local.bettergestures.focus29.#{variant}", "Focus acceptance #{variant} sender")
    conditions = variant == 'candidate' || archived ? %w[-D CLOSE_FOCUS_CANDIDATE] : []
    conditions += ['-D', 'PIPELINE_ACCEPTANCE', File.join(fixture, 'PipelineTrial.swift')] if pipeline
    run(*compiler, *conditions, '-I', destination, '-L', destination, '-lGestureCore', *build.fetch(:sources),
        File.join(fixture, 'Sender.swift'),
        '-o', File.join(app, 'Contents/MacOS/sender'))
    run('/usr/bin/codesign', '--force', '--timestamp=none', '--sign', identity, app)
  end
  manifest['executables'] = rules::EXECUTABLES.to_h do |path|
    [path, Digest::SHA256.file(File.join(output, path)).hexdigest]
  end
  File.write(File.join(output, 'inputs.json'), JSON.pretty_generate(manifest) + "\n")
  puts "Compiled and signed helpers without launching them: #{output}"
rescue StandardError => error
  # A failed owner keeps its partial artifacts and diagnostics. A losing concurrent process
  # must not touch the winning process's directory or its completion manifest.
  File.write(File.join(output, 'build-error.txt'), error.full_message) if claimed_output
  warn error.message
  exit 1
end
