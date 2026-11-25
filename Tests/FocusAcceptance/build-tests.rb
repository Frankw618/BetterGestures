#!/usr/bin/env ruby
# Exercise the real builder with isolated inputs and inert compiler/signing substitutes.
require 'tmpdir'
require 'fileutils'
require 'json'
require 'digest'
require 'open3'
require 'rbconfig'

builder = File.expand_path('../../Support/FocusAcceptance/build.rb', __dir__)

loader = <<~'RUBY'
  require 'json'
  require 'digest'
  require 'open3'
  repo = ENV.fetch('BG_TEST_REPO')
  originals = Dir[File.join(repo, 'Sources/**/*.swift')].to_h { |p| [p.delete_prefix(repo + '/'), File.binread(p)] }
  $test_calls = []
  $test_mutated = false
  if ENV['BG_TEST_RACE'] == '1'
    class << File
      alias_method :test_original_exist?, :exist?
      def exist?(path)
        present = test_original_exist?(path)
        if path.to_s == ENV.fetch('BG_TEST_OUTPUT') && !@test_output_checked
          @test_output_checked = true
          File.write(File.join(ENV.fetch('BG_TEST_BARRIER'), Process.pid.to_s), '')
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3
          until Dir.children(ENV.fetch('BG_TEST_BARRIER')).length == 2
            raise 'Race barrier timed out' if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
            sleep 0.01
          end
        end
        present
      end
    end
  end
  module Kernel
    def system(*arguments)
      allowed = arguments.first == '/usr/bin/codesign' ||
        (arguments.first == '/usr/bin/xcrun' && %w[clang swiftc].include?(arguments[1]))
      raise "Unexpected command: #{arguments.inspect}" unless allowed
      inputs = arguments.select { |arg| arg.end_with?('.m', '.swift') }.to_h { |p| [p, File.binread(p)] }
      $test_calls << { 'arguments' => arguments, 'inputs' => inputs }
      if ENV['BG_TEST_MUTATE'] == '1' && !$test_mutated && arguments[1] == 'clang'
        $test_mutated = true
        %w[Receiver.m Sender.swift FixtureTypes.swift run.zsh report.rb].each do |name|
          File.write(File.join(ENV.fetch('BG_TEST_REPO'), 'Support/FocusAcceptance', name), "// changed during compile: #{name}\n")
        end
        File.write(File.join(ENV.fetch('BG_TEST_REPO'), 'Sources/GestureCore/Example.swift'), "// changed core\n")
      end
      File.write(ENV.fetch('BG_TEST_TRACE'), JSON.generate($test_calls))
      return false if ENV['BG_TEST_FAIL'] == '1' && arguments[1] == 'clang'
      File.write(arguments.fetch(arguments.index('-o') + 1), 'inert compiler output') if arguments.include?('-o')
      true
    end
  end
  status = Object.new
  def status.success? = true
  Open3.define_singleton_method(:capture2) do |*arguments|
    raise "Unexpected capture: #{arguments.inspect}" unless arguments.first == 'git'
    case arguments[3]
    when 'show'
      [originals.fetch(arguments[4].split(':', 2).last), status]
    when 'ls-tree'
      [originals.keys.grep(%r{\ASources/GestureCore/.*\.swift\z}).sort.join("\n") + "\n", status]
    else
      raise "Unexpected git command: #{arguments.inspect}"
    end
  end
  ARGV.replace([ENV.fetch('BG_TEST_OUTPUT')])
  $PROGRAM_NAME = File.join(repo, 'Support/FocusAcceptance/build.rb')
  load $PROGRAM_NAME
RUBY

def assert(condition, message)
  raise message unless condition
end

def fixture(root, builder)
  repo = File.join(root, 'repo')
  support = File.join(repo, 'Support/FocusAcceptance')
  FileUtils.mkdir_p([support, File.join(repo, 'Sources/GestureCore'), File.join(repo, 'Sources/BetterGestures')])
  FileUtils.cp(builder, File.join(support, 'build.rb'))
  FileUtils.mkdir_p(File.join(repo, 'Support/Acceptance'))
  FileUtils.cp(File.expand_path('../Acceptance/routing_source.rb', File.dirname(builder)), File.join(repo, 'Support/Acceptance'))
  %w[Receiver.m Sender.swift FixtureTypes.swift run.zsh report.rb README.md].each do |name|
    File.write(File.join(support, name), "// original #{name}\n")
  end
  File.write(File.join(repo, 'Sources/GestureCore/Example.swift'), "// original core\n")
  %w[GestureOutcome WindowFocus].each do |name|
    File.write(File.join(repo, 'Sources/BetterGestures', name + '.swift'), "// original #{name}\n")
  end
  File.write(File.join(repo, 'Sources/BetterGestures/PointerWindow.swift'), "attribute(app, kAXWindowsAttribute)\n")
  File.write(File.join(repo, 'Sources/BetterGestures/ShortcutSender.swift'), <<~'SWIFT')
    let point = CGEvent(source: nil)?.location
    case .success(let target):
    $0.postToPid(target.pid)
    $0.post(tap: .cghidEventTap)
  SWIFT
  repo
end

def invoke(loader, repo, output, trace, extra = {})
  env = { 'SIGN_IDENTITY' => 'inert-test-identity', 'BG_TEST_REPO' => repo,
          'BG_TEST_OUTPUT' => output, 'BG_TEST_TRACE' => trace }.merge(extra)
  Open3.capture3(env, RbConfig.ruby, '-e', loader)
end

failures = 0
{
  'compiler inputs and manifest use one immutable snapshot' => lambda do
    Dir.mktmpdir('focus-build-inputs-') do |root|
      repo = fixture(root, builder)
      output = File.join(root, 'output')
      trace = File.join(root, 'trace.json')
      out, err, status = invoke(loader, repo, output, trace, 'BG_TEST_MUTATE' => '1')
      assert(status.success?, "Builder failed: #{out}\n#{err}")
      calls = JSON.parse(File.read(trace))
      fixture_inputs = calls.flat_map { |call| call.fetch('inputs').to_a }.select { |path, _| %w[Receiver.m Sender.swift FixtureTypes.swift].include?(File.basename(path)) }
      assert(fixture_inputs.all? { |_, bytes| bytes.start_with?('// original ') }, 'A compiler consumed a live fixture edit')
      assert(File.binread(File.join(output, 'candidate/GestureCore/Example.swift')) == "// original core\n", 'Candidate sources were captured after compilation started')
      manifest = JSON.parse(File.read(File.join(output, 'inputs.json')))
      assert(manifest['baseline'] == '3053c5e558426f3c77938ebdbce635ffb74ff8f9', 'Fixture no longer pins the build 30 baseline')
      assert(manifest.fetch('executables').size == 4, 'Missing helper hashes')
      manifest.fetch('executables').each { |path, sha| assert(sha == Digest::SHA256.file(File.join(output, path)).hexdigest, "Wrong helper hash: #{path}") }
      %w[baseline candidate].each do |variant|
        assert(manifest.fetch('variants').fetch(variant).key?('Sources/BetterGestures/WindowFocus.swift'), "Missing #{variant} focus implementation")
        assert(File.file?(File.join(output, variant, 'WindowFocus.swift')), "Missing compiled #{variant} focus source")
        sender = File.read(File.join(output, variant, 'ShortcutSender.swift'))
        assert(sender.include?('guard Probe.permits(target)') && sender.include?('Probe.post(') && sender.include?('Probe.rejectGlobal('),
               "Missing target restriction or event sink in #{variant}")
        assert(File.read(File.join(output, variant, 'PointerWindow.swift')).include?('Probe.readWindowList({ attribute(app, kAXWindowsAttribute) })'),
               "Missing window-list observation in #{variant}")
      end
      manifest.fetch('fixture').each do |name, digest|
        snapshot = File.join(output, 'fixture', name)
        assert(File.file?(snapshot) && Digest::SHA256.file(snapshot).hexdigest == digest, "Missing or mismatched fixture snapshot: #{name}")
      end
      fixture_inputs.each do |path, bytes|
        assert(path.start_with?(File.join(output, 'fixture') + '/'), "Compiler used a live input: #{path}")
        assert(Digest::SHA256.hexdigest(bytes) == manifest.fetch('fixture').fetch(File.basename(path)), 'Compiled bytes differ from manifest')
      end
      assert(File.binread(File.join(output, 'fixture/run.zsh')) == "// original run.zsh\n", 'Matching replay runner was not retained')
      assert(File.binread(File.join(output, 'fixture/report.rb')) == "// original report.rb\n", 'Matching report validator was not retained')
    end
  end,
  'concurrent builders cannot share an output directory' => lambda do
    Dir.mktmpdir('focus-build-owner-') do |root|
      repo = fixture(root, builder)
      output = File.join(root, 'output')
      barrier = File.join(root, 'barrier')
      Dir.mkdir(barrier)
      results = 2.times.map do |index|
        Thread.new do
          invoke(loader, repo, output, File.join(root, "trace-#{index}.json"),
                 'BG_TEST_RACE' => '1', 'BG_TEST_BARRIER' => barrier)
        end
      end.map(&:value)
      assert(results.count { |_, _, status| status.success? } == 1, 'More than one builder claimed the output')
      assert(File.file?(File.join(output, 'inputs.json')), 'The winning builder did not complete')
    end
  end,
  'failed builds retain diagnostics without publishing or reusing the output' => lambda do
    Dir.mktmpdir('focus-build-failure-') do |root|
      repo = fixture(root, builder)
      output = File.join(root, 'output')
      _, _, status = invoke(loader, repo, output, File.join(root, 'trace.json'), 'BG_TEST_FAIL' => '1')
      assert(!status.success?, 'A failed compiler was reported as successful')
      assert(!File.exist?(File.join(output, 'inputs.json')), 'A failed build published a completion manifest')
      error_path = File.join(output, 'build-error.txt')
      assert(File.file?(error_path), 'The owner did not retain failure diagnostics')
      before = File.binread(error_path)
      _, _, retried = invoke(loader, repo, output, File.join(root, 'retry.json'))
      assert(!retried.success?, 'A second build reused a failed output directory')
      assert(File.binread(error_path) == before, 'A losing builder overwrote the existing diagnostics')
    end
  end
}.each do |name, test|
  begin
    test.call
    puts "OK: #{name}"
  rescue StandardError => error
    failures += 1
    warn "FAIL: #{name}: #{error.message}"
  end
end
exit(failures.zero? ? 0 : 1)
