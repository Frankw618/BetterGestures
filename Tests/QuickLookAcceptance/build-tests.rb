#!/usr/bin/env ruby
# Run the real builder against a disposable checkout; the compiler only records its inputs.
require 'digest'
require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'

if ARGV.first == '--build-fixture'
  _, repo, output = ARGV
  baseline = '81af6f9677eec061e9a7d8a78a90bdef77f52f2c'
  status = Struct.new(:success?).new(true)
  Open3.define_singleton_method(:capture2) do |git, flag, directory, command, *args|
    if [git, flag, directory] == %w[swift package --package-path] && File.identical?(command, repo) &&
       args == %w[--force-resolved-versions show-dependencies --format json]
      kit = {identity: 'windowfocuskit', path: File.join(repo, '.build/checkouts/WindowFocusKit')}
      next [JSON.generate(dependencies: [kit]), status]
    end
    raise 'Unexpected Git invocation' unless [git, flag, directory] == ['git', '-C', repo]
    case command
    when 'rev-parse' then ["test-head\n", status]
    when 'ls-tree' then ["Sources/GestureCore/Test.swift\n", status]
    when 'show'
      revision, path = args.first.split(':', 2)
      raise 'Wrong baseline revision' unless revision == baseline
      [File.binread(File.join(repo, 'old', path)), status]
    else raise "Unexpected command: #{command}"
    end
  end
  # Supply independent samples so make test-tools also works without the system Vim docs.
  sample_dir = File.join(repo, 'samples')
  Dir.singleton_class.prepend(Module.new do
    define_method(:glob) do |pattern, *args, **kwargs|
      next [File.join(sample_dir, 'README.txt')] if pattern == '/usr/share/vim/vim*/compiler/README.txt'
      super(pattern, *args, **kwargs)
    end
  end)
  FileUtils.singleton_class.prepend(Module.new do
    define_method(:cp) do |from, to|
      from = File.join(sample_dir, 'article.pdf') if from == '/usr/share/doc/bash/article.pdf'
      super(from, to)
    end
  end)
  Kernel.define_method(:system) do |*args|
    raise 'Only an inert Swift compiler is allowed' unless args.take(2) == ['/usr/bin/xcrun', 'swiftc']
    compiled = args.fetch(args.index('-o') + 1)
    File.write(compiled, args.select { |arg| arg.end_with?('.swift') }.join("\n"))
    if File.basename(compiled) == 'libGestureCore.a'
      File.write(File.join(repo, 'Sources/BetterGestures/ShortcutSender.swift'), '// Edited during compilation')
    end
    true
  end
  ARGV.replace([output])
  load File.join(repo, 'Support/QuickLookAcceptance/build.rb')
  adapter = File.join(output, 'fixture/Support/Acceptance/routing_source.rb')
  raise 'Builder executed a different adapter than it archived' unless RoutingSource.method(:replace_once).source_location.first == adapter
  exit
end

require_relative '../../Support/Acceptance/routing_source'
Dir.mktmpdir('finder-builder-') do |root|
  root = File.realpath(root)
  repo = File.join(root, 'checkout')
  output = File.join(root, 'output')
  project = File.expand_path('../..', __dir__)
  FileUtils.mkdir_p(repo)
  FileUtils.cp_r(File.join(project, 'Support'), repo)
  def write(root, path, contents)
    target = File.join(root, path)
    FileUtils.mkdir_p(File.dirname(target))
    File.binwrite(target, contents)
  end
  %w[Sources/GestureCore/Test.swift Sources/BetterGestures/GestureOutcome.swift
     Sources/BetterGestures/PointerWindow.swift Sources/BetterGestures/ShortcutSender.swift
     Sources/BetterGestures/WindowFocus.swift].each do |path|
    write(repo, path, "// Unmodified candidate #{path}\n")
    write(File.join(repo, 'old'), path, "// Historical #{path}\n")
  end
  write(repo, 'Sources/BetterGestures/ShortcutRoutingPlatform.swift', '// Live system binding')
  RoutingSource::CURRENT.each do |name|
    write(repo, "Sources/BetterGestures/#{name}.swift", "// Unmodified candidate #{name}")
  end
  %w[Package.swift LICENSE Sources/WindowFocusKit/Focus.swift].each do |file|
    write(repo, ".build/checkouts/WindowFocusKit/#{file}", "// #{file}")
  end
  write(repo, 'samples/article.pdf', 'PDF sample')
  write(repo, 'samples/README.txt', 'Text sample')
  old = File.join(repo, 'old')
  write(old, 'Support/FocusAcceptance/FixtureTypes.swift', '// Historical event shim')
  write(old, 'Sources/BetterGestures/PointerWindow.swift', <<~'SWIFT')
    @MainActor static func interactiveWindow(at point: CGPoint) -> CGWindowID? {
    systemQuery { readElement($0, kAXFocusedUIElementAttribute) }
  SWIFT
  write(old, 'Sources/BetterGestures/ShortcutSender.swift', <<~'SWIFT')
    let point = CGEvent(source: nil)?.location
    case .success(let target):
    $0.postToPid(target.pid)
    $0.post(tap: .cghidEventTap)
  SWIFT
  log, status = Open3.capture2e(RbConfig.ruby, __FILE__, '--build-fixture', repo, output)
  raise log unless status.success?
  candidate = JSON.parse(File.read(File.join(output, 'candidate-inputs.json')))
  candidate.fetch('compiledSources').each do |path, sum|
    raise "Rewritten candidate source: #{path}" unless candidate.fetch('originalInputs').fetch(path) == sum
    raise "Different archived bytes: #{path}" unless Digest::SHA256.file(File.join(output, 'candidate', path)).hexdigest == sum
  end
  raise 'System binding missing from verification inputs' unless candidate.fetch('originalInputs').key?('Sources/BetterGestures/ShortcutRoutingPlatform.swift')
  trial = File.readlines(File.join(output, 'candidate/FinderTrial'), chomp: true)
  raise 'Missing shared focus library' unless candidate['compiledSources'].key?('WindowFocusKit/Sources/WindowFocusKit/Focus.swift')
  names = trial.grep(%r{/candidate/Sources/BetterGestures/}).map { |path| File.basename(path, '.swift') }
  raise 'Incorrect modern router inputs' unless names.sort == RoutingSource::CURRENT.sort
  raise 'Candidate linked an incorrect binding or shim' unless trial.grep(/RoutingPlatform|FixtureTypes/).map { |path| path.delete_prefix(output + '/') } == ['fixture/Support/Acceptance/FixtureRoutingPlatform.swift']
  raise 'Baseline must compile its original event shim' unless File.read(File.join(output, 'baseline/FinderTrial')).include?('/baseline/Support/FocusAcceptance/FixtureTypes.swift')
  sender = File.read(File.join(output, 'candidate/Sources/BetterGestures/ShortcutSender.swift'))
  raise 'Compiler inputs included a live edit' unless sender.start_with?('// Unmodified candidate')
  puts 'OK: Finder builder uses the archived adapter, pinned baseline and unmodified candidate with fixture-only event posting'
end
