#!/usr/bin/env ruby
# Compile only; this command never launches a helper or asks for Accessibility access.
require 'fileutils'
require 'digest'
require 'open3'
require 'json'
require 'cgi'

support = File.expand_path(__dir__)
repo = File.expand_path('../..', support)
abort 'usage: ruby Support/FocusAcceptance/build.rb NEW_OUTPUT_DIRECTORY' unless ARGV.length == 1
output = File.expand_path(ARGV.fetch(0))
claimed_output = false
begin
  FileUtils.mkdir_p(File.dirname(output))
  # The final directory is the ownership boundary. mkdir_p would let two builders share it.
  Dir.mkdir(output)
  claimed_output = true
  baseline = '59e3c80c3d025530b1fc790988610168363041d5'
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
  def substitute_once(source, original, replacement)
    raise "Expected exactly one source seam: #{original}" unless source.scan(original).length == 1
    source.sub(original, replacement)
  end
  def bundle(path, executable, identifier, name)
    FileUtils.mkdir_p(File.join(path, 'Contents', 'MacOS'))
    fields = {
      'CFBundleIdentifier' => identifier, 'CFBundleName' => name,
      'CFBundleExecutable' => executable, 'CFBundlePackageType' => 'APPL',
      'CFBundleShortVersionString' => '1.0', 'CFBundleVersion' => '30',
      'LSMinimumSystemVersion' => '15.0', 'NSPrincipalClass' => 'NSApplication'
    }
    entries = fields.map { |key, value| "<key>#{CGI.escapeHTML(key)}</key><string>#{CGI.escapeHTML(value)}</string>" }.join
    File.write(File.join(path, 'Contents', 'Info.plist'), "<?xml version=\"1.0\" encoding=\"UTF-8\"?><!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\"><plist version=\"1.0\"><dict>#{entries}</dict></plist>\n")
  end

  manifest = { 'baseline' => baseline, 'variants' => {}, 'fixture' => {} }
  fixture = File.join(output, 'fixture')
  Dir.mkdir(fixture)
  # Capture every fixture and production input before invoking a compiler. The replay runner
  # is kept with its matching sender protocol instead of borrowing a future checkout's script.
  Dir[File.join(support, '*')].select { |file| File.file?(file) }.sort.each do |file|
    bytes = File.binread(file)
    File.binwrite(File.join(fixture, File.basename(file)), bytes)
    manifest['fixture'][File.basename(file)] = Digest::SHA256.hexdigest(bytes)
  end
  builds = %w[baseline candidate].map do |variant|
    destination = File.join(output, variant)
    FileUtils.mkdir_p(destination)
    read_source = lambda do |relative|
      if variant == 'baseline'
        text, status = Open3.capture2('git', '-C', repo, 'show', "#{baseline}:#{relative}")
        raise "Missing baseline source #{relative}" unless status.success?
        text
      else
        File.read(File.join(repo, relative))
      end
    end
    inputs = {}
    core_paths = if variant == 'baseline'
      paths, status = Open3.capture2('git', '-C', repo, 'ls-tree', '-r', '--name-only', baseline, '--', 'Sources/GestureCore')
      raise 'Cannot list baseline GestureCore sources' unless status.success?
      paths.lines.map(&:strip).select { |path| path.end_with?('.swift') }.sort
    else
      Dir[File.join(repo, 'Sources/GestureCore/*.swift')].sort.map { |path| path.delete_prefix(repo + '/') }
    end
    core = core_paths.map do |relative|
      contents = read_source.call(relative)
      inputs[relative] = Digest::SHA256.hexdigest(contents)
      FileUtils.mkdir_p(File.join(destination, 'GestureCore'))
      target = File.join(destination, 'GestureCore', File.basename(relative))
      File.write(target, contents)
      target
    end
    names = %w[GestureOutcome PointerWindow ShortcutSender WindowFocus]
    sources = names.map do |name|
      relative = "Sources/BetterGestures/#{name}.swift"
      contents = read_source.call(relative)
      inputs[relative] = Digest::SHA256.hexdigest(contents)
      if name == 'ShortcutSender'
        contents = substitute_once(contents, 'let point = CGEvent(source: nil)?.location', 'let point = Probe.point')
        if variant == 'baseline'
          contents = substitute_once(contents, 'focus: { target -> PointerWindow? in',
                                     "focus: { target -> PointerWindow? in\n                        guard Probe.permits(target) else { return nil }")
          contents = substitute_once(contents, '$0.postToPid(window.pid)', 'Probe.post($0, recipient: window.pid)')
        else
          contents = substitute_once(contents, 'case .success(let target):',
                                     "case .success(let target):\n                    guard Probe.permits(target) else { return .targetChanged }")
          contents = substitute_once(contents, '$0.postToPid(target.pid)', 'Probe.post($0, recipient: target.pid)')
        end
        contents = contents.gsub('$0.post(tap: .cghidEventTap)', 'Probe.rejectGlobal($0)')
      end
      raise "Unrestricted event-post endpoint in #{relative}" if contents.match?(/\.postToPid\(|\.post\(tap:|CGEventPost(?:ToPid)?\(/)
      target = File.join(destination, name + '.swift')
      File.write(target, contents)
      target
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
    run(*compiler, '-I', destination, '-L', destination, '-lGestureCore', *build.fetch(:sources),
        File.join(fixture, 'FixtureTypes.swift'), File.join(fixture, 'Sender.swift'),
        '-o', File.join(app, 'Contents/MacOS/sender'))
    run('/usr/bin/codesign', '--force', '--timestamp=none', '--sign', identity, app)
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
