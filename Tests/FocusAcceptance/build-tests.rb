#!/usr/bin/env ruby
# Exercise the real builder with isolated inputs and inert compiler/signing substitutes.
require 'tmpdir'
require 'fileutils'
require 'json'
require 'digest'
require 'open3'
require 'rbconfig'
require_relative '../../Support/Acceptance/routing_source'
require_relative '../../Support/FocusAcceptance/protocol'

builder = File.expand_path('../../Support/FocusAcceptance/build.rb', __dir__)

loader = <<~'RUBY'
  require 'json'
  require 'digest'
  require 'open3'
  repo = ENV.fetch('BG_TEST_REPO')
  real_repo = ENV.fetch('BG_TEST_REAL_REPO')
  original_capture = Open3.method(:capture2)
  $test_calls = []
  $test_mutated = false
  if ENV['BG_TEST_CHANGE_PROTOCOL'] == '1'
    class << Dir
      alias_method :test_original_mkdir, :mkdir
      def mkdir(path, *args)
        result = test_original_mkdir(path, *args)
        if File.identical?(path, ENV.fetch('BG_TEST_OUTPUT'))
          protocol = File.join(ENV.fetch('BG_TEST_REPO'), 'Support/FocusAcceptance/protocol.rb')
          # Both revisions have modern bindings, so either one is usable if selected and saved together.
          File.write(protocol, "module FocusAcceptanceProtocol\n  BASELINES = {'35' => '666ec25f16d6b4a400124ef8f01208ec52e573b3'}.freeze\nend\n")
        end
        result
      end
    end
  end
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
        %w[Receiver.m Sender.swift run.zsh report.rb].each do |name|
          File.write(File.join(ENV.fetch('BG_TEST_REPO'), 'Support/FocusAcceptance', name), "// changed during compile: #{name}\n")
        end
        File.write(File.join(ENV.fetch('BG_TEST_REPO'), '.build/checkouts/WindowFocusKit/Sources/WindowFocusKit/Focus.swift'), '// changed kit')
        File.write(File.join(ENV.fetch('BG_TEST_REPO'), 'Sources/GestureCore/Example.swift'), "// changed core\n")
        File.write(File.join(ENV.fetch('BG_TEST_REPO'), 'Support/Acceptance/FixtureRoutingPlatform.swift'), "// changed bindings\n")
      end
      File.write(ENV.fetch('BG_TEST_TRACE'), JSON.generate($test_calls))
      return false if ENV['BG_TEST_FAIL'] == '1' && arguments[1] == 'clang'
      File.write(arguments.fetch(arguments.index('-o') + 1), 'inert compiler output') if arguments.include?('-o')
      true
    end
  end
  Open3.define_singleton_method(:capture2) do |*arguments|
    if arguments.take(3) == %w[swift package --package-path] && File.identical?(arguments[3], repo) &&
       arguments.drop(4) == %w[--force-resolved-versions show-dependencies --format json]
      kit = {identity: 'windowfocuskit', path: File.join(repo, '.build/checkouts/WindowFocusKit')}
      next [JSON.generate(dependencies: [kit]), Struct.new(:success?).new(true)]
    end
    if arguments.first == '/usr/bin/unzip' && %w[-Z1 -p].include?(arguments[1])
      next original_capture.call(*arguments)
    end
    unless arguments.take(2) == ['git', '-C'] && File.identical?(arguments[2], repo) && %w[show ls-tree].include?(arguments[3])
      raise "Unexpected capture: #{arguments.inspect}"
    end
    original_capture.call('git', '-C', real_repo, *arguments.drop(3))
  end
  ARGV.replace([ENV.fetch('BG_TEST_OUTPUT'), ENV['BG_TEST_BASELINE']].compact)
  ARGV << '--pipeline' if ENV['BG_TEST_PIPELINE'] == '1'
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
  FileUtils.cp(File.join(File.dirname(builder), 'protocol.rb'), support)
  FileUtils.mkdir_p(File.join(repo, 'Support/Acceptance'))
  %w[routing_source.rb FixtureRoutingPlatform.swift].each do |name|
    FileUtils.cp(File.expand_path("../Acceptance/#{name}", File.dirname(builder)), File.join(repo, 'Support/Acceptance'))
  end
  %w[Receiver.m Sender.swift PipelineTrial.swift run.zsh report.rb README.md].each do |name|
    File.write(File.join(support, name), "// original #{name}\n")
  end
  kit = File.join(repo, '.build/checkouts/WindowFocusKit')
  FileUtils.mkdir_p(File.join(kit, 'Sources/WindowFocusKit'))
  %w[Package.swift LICENSE Sources/WindowFocusKit/Focus.swift].each { |file| File.write(File.join(kit, file), "// original #{file}") }
  File.write(File.join(repo, 'Sources/GestureCore/Example.swift'), "// original core\n")
  (RoutingSource::CURRENT + ['ShortcutRoutingPlatform']).each do |name|
    File.write(File.join(repo, 'Sources/BetterGestures', name + '.swift'), "// original #{name}\n")
  end
  repo
end

def invoke(loader, repo, output, trace, extra = {})
  env = { 'SIGN_IDENTITY' => 'inert-test-identity', 'BG_TEST_REPO' => repo, 'BG_TEST_REAL_REPO' => File.expand_path('../..', __dir__),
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
      fixture_inputs = calls.flat_map { |call| call.fetch('inputs').to_a }.select { |path, _| %w[Receiver.m Sender.swift FixtureRoutingPlatform.swift].include?(File.basename(path)) }
      assert(File.binread(File.join(output, 'candidate/GestureCore/Example.swift')) == "// original core\n", 'Candidate sources were captured after compilation started')
      manifest = JSON.parse(File.read(File.join(output, 'inputs.json')))
      assert(manifest['baseline'] == '81af6f9677eec061e9a7d8a78a90bdef77f52f2c', 'Fixture no longer pins the build 31 baseline')
      assert(manifest.fetch('executables').size == 4, 'Missing helper hashes')
      manifest.fetch('executables').each { |path, sha| assert(sha == Digest::SHA256.file(File.join(output, path)).hexdigest, "Wrong helper hash: #{path}") }
      %w[baseline candidate].each do |variant|
        assert(manifest.fetch('variants').fetch(variant).key?('Sources/BetterGestures/WindowFocus.swift'), "Missing #{variant} focus implementation")
        assert(File.file?(File.join(output, variant, 'WindowFocus.swift')), "Missing compiled #{variant} focus source")
      end
      baseline_sender = File.read(File.join(output, 'baseline/ShortcutSender.swift'))
      assert(baseline_sender.include?('guard Probe.permits(target)') && baseline_sender.include?('Probe.post(') &&
             baseline_sender.include?('Probe.rejectGlobal('), 'Missing historical event restrictions')
      assert(File.read(File.join(output, 'baseline/PointerWindow.swift')).include?('Probe.recordWindowListRead()'),
             'Missing historical window-list observation')
      candidate_build = calls.find { |call| call.fetch('arguments').include?(File.join(output, 'CandidateSender.app/Contents/MacOS/sender')) }
      shared = 'WindowFocusKit/Sources/WindowFocusKit/Focus.swift'
      kit_build = calls.find { |call| call['arguments'].include?(File.join(output, 'candidate/libWindowFocusKit.a')) }
      bytes = kit_build.fetch('inputs').fetch(File.join(output, 'candidate', shared))
      assert(bytes.start_with?('// original') && manifest['variants']['candidate'][shared] == Digest::SHA256.hexdigest(bytes),
             'Missing or modified shared focus library')
      assert(candidate_build['arguments'].include?('-lWindowFocusKit'), 'Candidate did not link WindowFocusKit')
      compiler_inputs = candidate_build.fetch('inputs')
      assert(compiler_inputs.key?(File.join(output, 'fixture/FixtureRoutingPlatform.swift')), 'Candidate does not use restricted bindings')
      assert(compiler_inputs.keys.none? { |p| %w[ShortcutRoutingPlatform.swift FixtureTypes.swift].include?(File.basename(p)) },
             'Candidate compiled the live bindings or the historical shim')
      (RoutingSource::CURRENT + ['ShortcutRoutingPlatform']).each do |name|
        snapshot = File.join(output, 'candidate', name + '.swift')
        bytes = File.binread(File.join(repo, 'Sources/BetterGestures', name + '.swift'))
        assert(File.binread(snapshot) == bytes, "Candidate source differs from production: #{name}")
        assert(manifest['variants']['candidate']["Sources/BetterGestures/#{name}.swift"] == Digest::SHA256.hexdigest(bytes),
               "Candidate source digest differs: #{name}")
      end
      baseline_shim = File.join(output, 'baseline/FixtureTypes.swift')
      assert(calls.any? { |call| call.fetch('inputs').key?(baseline_shim) } &&
             Digest::SHA256.file(baseline_shim).hexdigest == manifest['variants']['baseline']['Support/FocusAcceptance/FixtureTypes.swift'],
             'Historical shim not compiled from the baseline')
      manifest.fetch('fixture').each do |name, digest|
        snapshot = File.join(output, 'fixture', name)
        assert(File.file?(snapshot) && Digest::SHA256.file(snapshot).hexdigest == digest, "Missing or mismatched fixture snapshot: #{name}")
      end
      fixture_inputs.each do |path, bytes|
        assert(path.start_with?(File.join(output, 'fixture') + '/'), "Compiler used a live input: #{path}")
        assert(Digest::SHA256.hexdigest(bytes) == manifest.fetch('fixture').fetch(File.basename(path)), 'Compiled bytes differ from manifest')
        assert(!bytes.include?('// changed'), 'A compiler consumed a live fixture edit')
      end
      assert(File.binread(File.join(output, 'fixture/run.zsh')) == "// original run.zsh\n", 'Matching replay runner was not retained')
      assert(File.binread(File.join(output, 'fixture/report.rb')) == "// original report.rb\n", 'Matching report validator was not retained')
    end
  end,
  'frozen baselines pin all archives, select modern outcomes and isolate source lists' => lambda do
    expected = %w[53 56 57 58 59]
    assert(FocusAcceptanceProtocol::ARCHIVES.keys.sort == expected && RoutingSource::ARCHIVED.keys.sort == expected,
           'Frozen archive pins and source lists must cover the same builds')
    assert(FocusAcceptanceProtocol::ARCHIVES['59'] == '7c334df67cf15106030445dd6525c327aed8ad7ab9f99df3035fed1ec58f0c1e',
           'Build 59 must use the verified installation inputs')
    expected.each do |build|
      archive_names = build == '53' ? RoutingSource::BUILD_53 : RoutingSource::BUILD_56
      Dir.mktmpdir("focus-build-#{build}-") do |root|
        repo = fixture(root, builder)
        archive = File.join(repo, "build.noindex/validation/build-#{build}/source-inputs.zip")
        missing_trace = File.join(root, 'missing-trace')
        _, _, status = invoke(loader, repo, File.join(root, 'missing'), missing_trace, 'BG_TEST_BASELINE' => build)
        assert(!status.success? && !File.exist?(missing_trace), 'Missing archive must not fall back to working sources')
        FileUtils.mkdir_p(File.dirname(archive))
        File.write(File.join(repo, 'Sources/GestureCore/Archived.swift'), '// archived gesture source')
        archived = ['Sources/GestureCore/Archived.swift'] +
          (archive_names + ['ShortcutRoutingPlatform']).map { |name| "Sources/BetterGestures/#{name}.swift" }
        system('/usr/bin/zip', '-q', archive, *archived, chdir: repo) or raise 'Cannot prepare frozen test archive'
        File.unlink(File.join(repo, 'Sources/GestureCore/Archived.swift'))
        File.write(File.join(repo, 'Sources/BetterGestures/ShortcutSender.swift'), '// candidate only')
        digest = Digest::SHA256.file(archive).hexdigest
        protocol = File.join(repo, 'Support/FocusAcceptance/protocol.rb')
        File.write(protocol, File.read(protocol).sub(FocusAcceptanceProtocol::BASELINES.fetch(build), digest))
        output = File.join(root, 'output')
        trace = File.join(root, 'trace')
        _, err, status = invoke(loader, repo, output, trace, 'BG_TEST_BASELINE' => build)
        assert(status.success?, "Builder failed: #{err}")
        manifest = JSON.parse(File.read(File.join(output, 'inputs.json')))
        assert(manifest.fetch('baseline') == digest && manifest.fetch('productionArchiveSHA256') == digest &&
               manifest.fetch('variants').fetch('baseline').keys.sort == archived.sort, 'Wrong frozen source identities')
        calls = JSON.parse(File.read(trace))
        %w[baseline candidate].each do |variant|
          call = calls.find { |c| c.fetch('arguments').include?(File.join(output, "#{variant.capitalize}Sender.app/Contents/MacOS/sender")) }
          assert(call.fetch('arguments').include?('CLOSE_FOCUS_CANDIDATE'), 'Both variants need the modern outcome parser')
          compiled = call.fetch('inputs')
          names = variant == 'baseline' ? archive_names : RoutingSource::CURRENT
          assert(compiled.keys.map { |p| File.basename(p, '.swift') }.sort == (names + %w[Sender FixtureRoutingPlatform]).sort,
                 "Incorrect #{variant} compiler inputs")
          original = compiled.fetch(File.join(output, variant, 'ShortcutSender.swift'))
          assert(original.include?('candidate only') == (variant == 'candidate'), 'Live source leaked into frozen baseline')
        end
        if build != '53'
          extra = %w[TouchPipeline TouchPipeline+Live GestureHistory GestureActionDispatcher DebugLogger
                     NativeDragReleaseTracker StationaryThreeAnchorPress TrackpadFrameSample InputFilter]
          extra_files = extra.map { |n| "Sources/BetterGestures/#{n}.swift" }
          extra_files.each { |f| File.write(File.join(repo, f), "// archived #{f}") }
          File.write(File.join(repo, extra_files.last), "struct TrackpadPress: Sendable {}\n/// Captures a trackpad button press\nevent.post(tap: .cghidEventTap)")
          system('/usr/bin/zip', '-q', archive, *extra_files, chdir: repo) or raise 'Could not add input files'
          File.write(protocol, File.read(protocol).sub(digest, Digest::SHA256.file(archive).hexdigest))
          File.write(File.join(repo, extra_files.first), '// candidate TouchPipeline')
          candidate_only = %w[OverviewSwipe CallbackSlot]
          candidate_only.each do |name|
            File.write(File.join(repo, "Sources/BetterGestures/#{name}.swift"), "// candidate #{name}")
          end
          dir = File.join(root, 'pipeline')
          _, error, result = invoke(loader, repo, dir, trace, 'BG_TEST_BASELINE' => build, 'BG_TEST_PIPELINE' => '1')
          assert(result.success?, "Failed to build both pipeline variants: #{error}")
          pipeline = JSON.parse(File.read(File.join(dir, 'inputs.json')))
          assert(pipeline['pipeline'] && pipeline['baseline'] == Digest::SHA256.file(archive).hexdigest &&
                 pipeline['baseline'] == pipeline['productionArchiveSHA256'] &&
                 pipeline.dig('variants', 'baseline').keys.sort == (archived + extra_files).sort,
                 'Pipeline must retain all frozen source identities')
          %w[baseline candidate].each do |variant|
            args = JSON.parse(File.read(trace)).find { |c| c['arguments'].include?(File.join(dir, "#{variant.capitalize}Sender.app/Contents/MacOS/sender")) }
            assert(args['arguments'].include?('PIPELINE_ACCEPTANCE'), 'Missing pipeline condition')
            assert(args['inputs'].fetch(File.join(dir, variant, 'TouchPipeline.swift')).include?('candidate') == (variant == 'candidate'), 'Wrong input snapshot')
            candidate_only.each do |name|
              assert(args['inputs'].key?(File.join(dir, variant, "#{name}.swift")) == (variant == 'candidate'), "Wrong #{name} inputs")
            end
            assert(!args['inputs'].fetch(File.join(dir, variant, 'InputFilter.swift')).include?('post(tap:'), 'Real event filter linked')
          end
        else
          unsupported = File.join(root, 'unsupported-pipeline')
          _, error, result = invoke(loader, repo, unsupported, trace, 'BG_TEST_BASELINE' => build, 'BG_TEST_PIPELINE' => '1')
          assert(!result.success? && error.include?('usage:') && !File.exist?(unsupported), 'Build 53 does not have pipeline inputs')
        end
        File.open(archive, 'ab') { |f| f.write('modified') }
        bad_trace = File.join(root, 'bad-trace')
        _, err, status = invoke(loader, repo, File.join(root, 'changed'), bad_trace, 'BG_TEST_BASELINE' => build)
        assert(!status.success? && err.include?('checksum mismatch') && !File.exist?(bad_trace),
               'Changed archive was not rejected before compilation')
      end
    end
  end,
  'performance baselines compile the pinned sources with restricted fixture bindings' => lambda do
    Dir.mktmpdir('focus-build-baselines-') do |root|
      repo = fixture(root, builder)
      { '33' => 'b0a1bcf82573f899cc0319b45b9bb42e48d6e734', '34' => '666ec25f16d6b4a400124ef8f01208ec52e573b3',
        '35' => '92c4188938c35e067eadf870288197380e5b865d', '36' => 'e63872f39be9764912864390306ea85ac8a83d11' }.each do |build, revision|
        output = File.join(root, build)
        trace = File.join(root, build + '.json')
        _, err, status = invoke(loader, repo, output, trace, 'BG_TEST_BASELINE' => build)
        assert(status.success?, "Cannot compile baseline #{build}: #{err}")
        manifest = JSON.parse(File.read(File.join(output, 'inputs.json')))
        assert(manifest.fetch('baseline') == revision, 'Wrong historical revision')
        calls = JSON.parse(File.read(trace))
        call = calls.find { |c| c.fetch('arguments').include?(File.join(output, 'BaselineSender.app/Contents/MacOS/sender')) }
        compiled = call.fetch('inputs')
        sender = compiled.fetch(File.join(output, 'baseline/ShortcutSender.swift'))
        if build == '33'
          assert(sender.include?('Probe.post(') && sender.include?('Probe.permits(target)') &&
                 compiled.key?(File.join(output, 'baseline/FixtureTypes.swift')), 'Build 33 lost its historical restrictions')
        else
          assert(Digest::SHA256.hexdigest(sender) == manifest.fetch('variants').fetch('baseline').fetch('Sources/BetterGestures/ShortcutSender.swift') &&
                 compiled.key?(File.join(output, 'fixture/FixtureRoutingPlatform.swift')) &&
                 compiled.keys.none? { |p| File.basename(p) == 'ShortcutRoutingPlatform.swift' }, 'Modern baselines need the original source with restricted bindings')
        end
      end
    end
  end,
  'a protocol edit during setup cannot separate the selected baseline from its saved protocol' => lambda do
    Dir.mktmpdir('focus-build-protocol-') do |root|
      repo = fixture(root, builder)
      output = File.join(root, 'output')
      _, err, status = invoke(loader, repo, output, File.join(root, 'trace.json'),
                             'BG_TEST_BASELINE' => '35', 'BG_TEST_CHANGE_PROTOCOL' => '1')
      assert(status.success?, "Builder failed: #{err}")
      saved = File.join(output, 'fixture/protocol.rb')
      selected, read_status = Open3.capture2(RbConfig.ruby, '-r', saved, '-e', 'print FocusAcceptanceProtocol::BASELINES.fetch("35")')
      manifest = JSON.parse(File.read(File.join(output, 'inputs.json')))
      assert(read_status.success? && manifest.fetch('baseline') == selected &&
             manifest.fetch('fixture').fetch('protocol.rb') == Digest::SHA256.file(saved).hexdigest,
             'The archived protocol selects a different baseline from the compiled sender')
    end
  end,
  'an unsupported baseline does not claim the requested output directory' => lambda do
    Dir.mktmpdir('focus-build-arguments-') do |root|
      repo = fixture(root, builder)
      output = File.join(root, 'output')
      trace = File.join(root, 'trace.json')
      _, err, status = invoke(loader, repo, output, trace, 'BG_TEST_BASELINE' => '999')
      assert(!status.success? && err.include?('usage:') && !File.exist?(output) && !File.exist?(trace),
             'Invalid arguments created build output or invoked a compiler')
    end
  end,
  'an unbound posting endpoint is rejected before compilation' => lambda do
    Dir.mktmpdir('focus-build-sinks-') do |root|
      repo = fixture(root, builder)
      File.open(File.join(repo, 'Sources/BetterGestures/WindowFocus.swift'), 'a') { |file| file.puts('event.postToPid(123)') }
      trace = File.join(root, 'trace.json')
      _, err, status = invoke(loader, repo, File.join(root, 'output'), trace)
      assert(!status.success? && err.include?('Unrestricted event-post endpoint') && !File.exist?(trace),
             'Builder accepted an unrestricted candidate sink')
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
      assert(results.count { |_, _, status| status.success? } == 1, 'Expected exactly one successful builder')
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
