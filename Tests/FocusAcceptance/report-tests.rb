#!/usr/bin/env ruby
require 'tmpdir'
require 'json'
require_relative '../../Support/FocusAcceptance/report'

FROZEN_BUILDS = %w[53 56 57 58 59].freeze

def assert(condition, message)
  raise message unless condition
end

def artifacts(directory, delta: 0.0, receipt_delta: 0.0, mode: 'full', baseline: '31', staged: false, ambient: 0, after: ambient, edge_base: ambient)
  File.write(File.join(directory, 'run-mode.json'), JSON.generate('mode' => mode))
  revision = FocusAcceptanceProtocol::BASELINES.fetch(baseline)
  inputs = { 'baseline' => revision }
  inputs['productionArchiveSHA256'] = revision if FROZEN_BUILDS.include?(baseline)
  inputs['benchmarkTimingVersion'] = 2 if staged
  File.write(File.join(directory, 'inputs.json'), JSON.generate(inputs))
  File.write(File.join(directory, 'original-foreground.json'), JSON.generate('pid' => 5, 'bundleURL' => '/Original.app'))
  { 'host' => 9, 'receiver' => 7 }.each do |name, pid|
    File.write(File.join(directory, name + '.json'), JSON.generate('pid' => pid))
  end
  File.write(File.join(directory, 'cleanup.json'), JSON.generate('remainingPIDs' => [],
    'foregroundBefore' => 7, 'foregroundAfter' => 5, 'originalForegroundAvailable' => true))
  ledger = []
  FocusAcceptanceProtocol.blocks(revision, mode).each do |version, first, repeats, phase|
    scenarios = phase == 'matrix' ? FocusAcceptanceReport::MATRIX : FocusAcceptanceReport::BENCHMARK
    rows = repeats.times.flat_map do |iteration|
      scenarios.map do |scenario|
        blocked = %w[noValue-blocked noValue-sheet-parent noValue-panel-sibling].include?(scenario)
        new_case = %w[noValue-panel noValue-panel-t noValue-modal noValue-sheet].include?(scenario)
        delivered = !blocked && (!new_case || version == 'candidate' || FROZEN_BUILDS.include?(baseline))
        panel = %w[panel noValue-panel noValue-panel-t].include?(scenario)
        key_panel = panel || scenario == 'noValue-panel-sibling'
        sheet = %w[noValue-sheet noValue-sheet-parent].include?(scenario)
        modal = scenario == 'noValue-modal'
        key_window = blocked || %w[sibling noValue-sibling].include?(scenario) ? 124 : 123
        active_pid = panel ? 9 : 7
        key_code = scenario == 'noValue-panel-t' ? 17 : 13
        elapsed = iteration == 0 ? (version == 'baseline' ? 900.0 : 20.0) : 10.0 + (version == 'candidate' ? delta : 0.0)
        receipt = elapsed + (version == 'candidate' ? receipt_delta : 0.0)
        outcome = delivered ? 'sent' : 'timedOut'
        if FROZEN_BUILDS.include?(baseline) && scenario != 'noValue-panel-t'
          outcome = if blocked
            'notSent.focusFailed.restored'
          elsif %w[sibling noValue-sibling].include?(scenario)
            'close.targetStillVisible'
          else
            'close.alreadyFocused'
          end
        end
        trial = first + iteration * scenarios.length + scenarios.index(scenario)
        sender = version == 'baseline' ? 98 : 99
        row = { 'version' => version, 'phase' => phase, 'firstTrial' => first, 'iteration' => iteration, 'scenario' => scenario,
          'trial' => trial, 'passed' => true, 'deniedPosts' => 0, 'rejectedTargets' => 0,
          'posts' => delivered ? 4 : 0, 'windowListReads' => delivered ? 0 : 1,
          'initialKeyWindow' => key_window, 'expectedKeyWindow' => key_window,
          'hostReceipts' => [], 'modifiersBalanced' => true, 'ambientFlags' => ambient, 'ambientAfter' => after,
          'expectedDelivery' => delivered, 'outcome' => outcome, 'correctKeyPair' => delivered,
          'completeChord' => delivered, 'receipts' => delivered ? [12, 10, 11, 12].each_with_index.map { |type, index|
            { 'trial' => trial, 'type' => type, 'flags' => [edge_base | 0x100000, 0x100000, 0x100000, edge_base][index], 'keyCode' => [0, 3].include?(index) ? 55 : key_code,
              'sourcePID' => sender, 'receiverPID' => 7, 'window' => 123, 'keyWindow' => 123, 'foregroundPID' => active_pid }
          } : [],
          'elapsedMS' => elapsed, 'firstKeyReceiptMS' => receipt + 0.1, 'targetWindow' => 123, 'targetPID' => 7, 'senderPID' => sender,
          'receiverStateBefore' => { 'pid' => 7, 'keyWindow' => key_window, 'blocksTargetFocus' => blocked,
            'panelIsKey' => key_panel, 'panelWindow' => key_panel ? key_window : 0, 'modalWindow' => modal ? key_window : 0 },
          'receiverStateAfter' => { 'modalWindow' => modal ? key_window : 0 },
          'hostStateBefore' => { 'pid' => 9, 'keyWindow' => 321, 'panelWindow' => 321, 'panelIsKey' => scenario == 'noValue-host-panel' },
          'foregroundBefore' => active_pid, 'foregroundAfter' => active_pid,
          'axBefore' => { 'reproducedNoValue' => true, 'validFocusMetadata' => !sheet,
            'validWindowIdentity' => true,
            'systemElement' => { 'status' => -25212, 'hasValue' => false }, 'appElement' => { 'status' => -25212, 'hasValue' => false },
            'appWindow' => { 'status' => 0, 'hasValue' => true }, 'appWindowPID' => 7,
            'appWindows' => { 'status' => -25212, 'hasValue' => false },
            'appWindowNumber' => key_window, 'frontmostValue' => true, 'roleValue' => sheet ? 'AXSheet' : 'AXWindow',
            'subroleValue' => key_panel ? 'AXSystemDialog' : 'AXStandardWindow', 'modalValue' => modal, 'minimizedValue' => false } }
        if staged && phase == 'benchmark'
          row['stagesMS'] = { 'captureCall' => 0.3, 'targetResolved' => 0.5, 'targetToFirstPost' => 0.4,
            'firstPostToMainPost' => 0.1, 'mainPostToReceiver' => receipt, 'startToReceiver' => receipt + 1.0 }
        end
        row
      end
    end
    File.write(File.join(directory, "#{version}-#{phase}-#{first}-results.json"), JSON.generate('results' => rows))
    ledger.concat(rows.flat_map { |row| row.fetch('receipts') })
  end
  File.write(File.join(directory, 'host-receipts.jsonl'), '')
  File.write(File.join(directory, 'receipts.jsonl'), ledger.map { |event| JSON.generate(event) + "\n" }.join)
end

def change_row(directory, scenario: 'noValue', version: 'candidate')
  path = File.join(directory, version == 'candidate' ? 'candidate-matrix-100-results.json' : 'baseline-matrix-1-results.json')
  data = JSON.parse(File.read(path))
  yield data.fetch('results').find { |row| row['scenario'] == scenario }
  File.write(path, JSON.generate(data))
  # Keep the independent ledger in sync so a malformed receipt must fail its actual recipient/chord check.
  File.open(File.join(directory, 'receipts.jsonl'), 'w') do |file|
    revision = JSON.parse(File.read(File.join(directory, 'inputs.json'))).fetch('baseline')
    FocusAcceptanceProtocol.blocks(revision, 'full').each do |variant, first, _, phase|
      rows = JSON.parse(File.read(File.join(directory, "#{variant}-#{phase}-#{first}-results.json"))).fetch('results')
      rows.each { |row| row.fetch('receipts').each { |event| file.puts(JSON.generate(event)) } }
    end
  end
end

def rejects
  yield
  false
rescue RuntimeError, KeyError
  true
end

Dir.mktmpdir('focus-report-tests-') do |directory|
  artifacts(directory)
  report = FocusAcceptanceReport.build(directory)
  assert(report['trials'] == 234, 'Full matrix/benchmark trial count differs')
  assert(report['comparisons'].map { |row| row['scenario'] } == %w[ordinary panel noValue], 'Both builds need all three paired performance comparisons')
  assert(report['meetsThreshold'] && !report['needsRepeat'], 'Unchanged warm timings failed thresholds')
  report['paths'].each do |path|
    assert(path['dispatch']['n'] == 20 && path['dispatch']['medianMS'] == 10.0, 'Cold samples polluted the 20 warm samples')
    assert(path['firstIterationSamples'].length == 2, 'First iterations not retained separately')
  end
  cleanup_path = File.join(directory, 'cleanup.json')
  valid_cleanup = JSON.parse(File.read(cleanup_path))
  [
    [{ 'remainingPIDs' => [7] }, false],
    [{ 'foregroundAfter' => 23 }, false],
    [{ 'foregroundBefore' => 23, 'foregroundAfter' => 23 }, true], # User took over before retirement.
    [{ 'originalForegroundAvailable' => false, 'foregroundAfter' => 23 }, true]
  ].each do |changes, should_pass|
    File.write(cleanup_path, JSON.generate(valid_cleanup.merge(changes)))
    accepted = !rejects { FocusAcceptanceReport.verify_cleanup(directory) }
    assert(accepted == should_pass, "Unexpected cleanup result: #{changes}")
  end

  artifacts(directory, delta: 3.0)
  report = FocusAcceptanceReport.build(directory)
  assert(!report['meetsThreshold'] && report['needsRepeat'], 'A material regression must request a repeat')
  artifacts(directory, delta: 2.0)
  assert(FocusAcceptanceReport.build(directory)['meetsThreshold'], 'The exact allowed increase should pass')

  artifacts(directory, baseline: '53', staged: true, ambient: 0x20000000)
  assert(FocusAcceptanceReport.build(directory)['meetsThreshold'], 'Non-key session bits must balance exactly')
  [{ambient: 0x20000000, after: 0}, {ambient: 0x20000000, edge_base: 0}, {ambient: 0x20000}].each do |flags|
    artifacts(directory, baseline: '53', staged: true, **flags)
    assert(rejects { FocusAcceptanceReport.build(directory) }, 'Ambient change or physical modifier escaped detection')
  end

  FROZEN_BUILDS.each do |build|
    { 'full' => ['ABBA', 234], 'benchmark' => ['ABBA', 132], 'benchmark-reverse' => ['BAAB', 132] }.each do |mode, expected|
      artifacts(directory, baseline: build, mode: mode, staged: true)
      paired = FocusAcceptanceReport.build(directory)
      assert(paired.values_at('order', 'trials') == expected && paired['meetsThreshold'], "Incorrect build #{build} ordering or matrix")
      assert(paired['gatedMetrics'] == %w[dispatch firstKeyReceipt startToReceiver], 'All three timings must be gated')
    end
    artifacts(directory, baseline: build)
    assert(rejects { FocusAcceptanceReport.build(directory) }, "Build #{build} cannot silently omit entry timings")
  end
  artifacts(directory, baseline: '53', staged: true)
  path = File.join(directory, 'candidate-benchmark-2000-results.json')
  data = JSON.parse(File.read(path))
  # Only two ordinary samples change. This moves p95 while leaving the median and
  # both other metrics stable, and keeps the independently checked stage sums valid.
  data['results'].select { |row| row['scenario'] == 'ordinary' }.last(2).each do |row|
    row['stagesMS']['mainPostToReceiver'] += 3
    row['stagesMS']['startToReceiver'] += 3
  end
  File.write(path, JSON.generate(data))
  paired = FocusAcceptanceReport.build(directory)
  ordinary = paired.fetch('comparisons').find { |c| c['scenario'] == 'ordinary' }
  assert(paired['needsRepeat'] && !paired['meetsThreshold'] && !ordinary['meetsThreshold'] &&
         ordinary['startToReceiver']['medianMS']['meetsThreshold'] && !ordinary['startToReceiver']['p95MS']['meetsThreshold'] &&
         %w[statistics firstKeyReceipt].all? { |metric| ordinary.fetch(metric).values.all? { |s| s['meetsThreshold'] } },
         'An isolated regression at the key-down monitor entry must trigger a repeat')
  artifacts(directory, baseline: '53', staged: true, receipt_delta: 3.0)
  paired = FocusAcceptanceReport.build(directory)
  assert(paired['needsRepeat'] && !paired['meetsThreshold'] && paired['comparisons'].all? { |c|
    c['statistics'].values.all? { |s| s['meetsThreshold'] } && c['firstKeyReceipt'].values.none? { |s| s['meetsThreshold'] }
  }, 'A receipt-only regression must trigger a repeat')
  artifacts(directory, receipt_delta: 3.0)
  assert(FocusAcceptanceReport.build(directory)['meetsThreshold'], 'Historical dispatch gate must remain unchanged')
  %w[baseline candidate].each do |version|
    [
      ['noValue-panel', ->(row) { row['expectedDelivery'] = false }],
      ['sibling', ->(row) { row['receiverStateBefore']['keyWindow'] = row['targetWindow'] }],
      ['sibling', ->(row) { row['axBefore']['appWindowNumber'] = row['targetWindow'] }],
      ['sibling', ->(row) { row['axBefore']['appWindowPID'] += 1 }],
      ['noValue-sibling', ->(row) { row['initialKeyWindow'] += 1 }],
      ['noValue-sibling', ->(row) { row['expectedKeyWindow'] += 1 }],
      ['noValue-sibling', ->(row) { row['outcome'] = 'close.alreadyFocused' }],
      ['noValue-panel-t', ->(row) { row['outcome'] = 'close.alreadyFocused' }],
      ['noValue-sheet', ->(row) { row['outcome'] = 'sent' }],
      ['noValue-blocked', ->(row) { row['outcome'] = 'notSent.permissionDenied.restored' }],
      ['noValue-modal', ->(row) { row['receipts'][1]['window'] += 1 }]
    ].each do |scenario, mutate|
      artifacts(directory, baseline: '53', staged: true)
      change_row(directory, version: version, scenario: scenario, &mutate)
      assert(rejects { FocusAcceptanceReport.build(directory) }, "Same-generation #{version} accepted invalid #{scenario}")
    end
  end

  [
    ['success plus nil cannot reproduce noValue', ->(row) { row['axBefore']['systemElement']['status'] = 0 }],
    ['invalid focus metadata cannot become an expected rejection', ->(row) { row['axBefore']['validFocusMetadata'] = false }],
    ['host input leakage must fail', ->(row) { row['hostReceipts'] = [{ 'type' => 12 }] }],
    ['fixture interception cannot masquerade as a legitimate production outcome', ->(row) { row['rejectedTargets'] = 1 }],
    ['extra Shift cannot masquerade as Command-W', ->(row) { row['receipts'][1]['flags'] |= 0x20000 }],
    ['main key-up must use the same exact modifier chord', ->(row) { row['receipts'][2]['flags'] = 0 }],
    ['modifiers sent to another process must fail', ->(row) { row['receipts'][0]['receiverPID'] = 8 }],
    ['a receipt cannot carry another trial tag', ->(row) { row['receipts'][0]['trial'] += 1 }],
    ['candidate output cannot choose its own expected delivery', ->(row) { row['expectedDelivery'] = false }],
    ['duplicate or mismatched trial must fail', ->(row) { row['trial'] = 1 }]
  ].each do |name, mutation|
    artifacts(directory)
    change_row(directory, &mutation)
    assert(rejects { FocusAcceptanceReport.build(directory) }, name)
  end
  [
    ['baseline', 'noValue-unlisted', 'both versions must bypass AXWindows', ->(row) { row['windowListReads'] = 1 }],
    ['baseline', 'noValue-panel-t', 'the baseline must decline the new chord', ->(row) { row['expectedDelivery'] = true }],
    ['candidate', 'noValue-sheet', 'a sheet must have its own surface identity', ->(row) { row['axBefore']['roleValue'] = 'AXWindow' }],
    ['candidate', 'noValue-sheet', 'noValue must be reported by both APIs', ->(row) { row['axBefore']['appElement']['status'] = -25205 }],
    ['candidate', 'noValue-sheet', 'an unrelated sheet cannot satisfy the same target', ->(row) { row['axBefore']['appWindowNumber'] += 1 }],
    ['candidate', 'noValue-modal', 'a modal-looking window needs an active modal session', ->(row) { row['receiverStateBefore']['modalWindow'] = 0 }],
    ['candidate', 'noValue-modal', 'the modal session window must report AXModal', ->(row) { row['axBefore']['modalValue'] = false }],
    ['candidate', 'noValue-modal', 'the modal session must persist through shortcut delivery', ->(row) { row['receiverStateAfter']['modalWindow'] = 0 }],
    ['baseline', 'noValue-modal', 'a baseline refusal must also preserve the modal session', ->(row) { row['receiverStateAfter']['modalWindow'] = 0 }],
    ['candidate', 'noValue-panel', 'the key panel must retain Host foreground', ->(row) { row['foregroundAfter'] = row['targetPID'] }],
    ['baseline', 'panel', 'existing focused panel must preserve Host foreground too', ->(row) { row['receipts'][1]['foregroundPID'] = row['targetPID'] }],
    ['candidate', 'noValue-panel-t', 'Command-W cannot pass as Command-T', ->(row) { row['receipts'][1]['keyCode'] = 13 }],
    ['candidate', 'noValue-panel-t', 'a transient foreground change must be detected', ->(row) { row['receipts'][3]['foregroundPID'] = row['targetPID'] }],
    ['candidate', 'noValue-panel-sibling', 'a normal sibling cannot stand in for the key panel', ->(row) {
      row['receiverStateBefore']['panelIsKey'] = false
      row['receiverStateBefore']['panelWindow'] = 0
      row['axBefore']['subroleValue'] = 'AXStandardWindow'
    }],
    ['candidate', 'noValue-blocked', 'a changed capture cannot prove a focus refusal', ->(row) { row['outcome'] = 'targetChanged' }],
    ['baseline', 'noValue-panel', 'an unavailable capture cannot reproduce the old focus refusal', ->(row) { row['outcome'] = 'targetUnavailable' }],
    ['baseline', 'noValue-modal', 'a pre-focus timeout cannot reproduce the old focus refusal', ->(row) { row['windowListReads'] = 0 }],
    ['candidate', 'noValue-panel-sibling', 'sibling refusal cannot use an already-key target', ->(row) {
      row['receiverStateBefore']['keyWindow'] = row['axBefore']['appWindowNumber'] = row['targetWindow']
    }]
  ].each do |version, scenario, name, mutation|
    artifacts(directory)
    change_row(directory, scenario: scenario, version: version, &mutation)
    assert(rejects { FocusAcceptanceReport.build(directory) }, name)
  end

  artifacts(directory)
  change_row(directory, scenario: 'noValue-blocked') { |row| row['receipts'] = [{ 'type' => 10 }] }
  assert(rejects { FocusAcceptanceReport.build(directory) }, 'A negative case cannot contain a main key')
  artifacts(directory)
  change_row(directory, scenario: 'noValue-blocked') { |row| row['receipts'] = [{ 'type' => 12 }, { 'type' => 12 }] }
  assert(rejects { FocusAcceptanceReport.build(directory) }, 'A rejected focus cannot send Command down/up')
  [
    ['AXWindows must genuinely be unavailable', ->(row) { row['axBefore']['appWindows']['status'] = 0 }],
    ['an AXFocusedWindow must exist', ->(row) { row['axBefore']['appWindow']['hasValue'] = false }],
    ['the key window must be the target', ->(row) { row['receiverStateBefore']['keyWindow'] += 1 }],
    ['the candidate must bypass AXWindows', ->(row) { row['windowListReads'] = 1 }]
  ].each do |name, mutation|
    artifacts(directory)
    change_row(directory, scenario: 'noValue-unlisted', &mutation)
    assert(rejects { FocusAcceptanceReport.build(directory) }, name)
  end
  artifacts(directory)
  File.open(File.join(directory, 'receipts.jsonl'), 'a') { |f| f.puts(JSON.generate('type' => 12)) }
  assert(rejects { FocusAcceptanceReport.build(directory) }, 'Late unclassified input cannot pass')

  artifacts(directory)
  change_row(directory, scenario: 'noValue-sheet-parent') { |row| row['axBefore']['validWindowIdentity'] = false }
  assert(rejects { FocusAcceptanceReport.build(directory) }, 'A focused sheet still needs a valid identity')
  artifacts(directory)
  change_row(directory, scenario: 'noValue-sheet-parent') { |row| row['axBefore']['roleValue'] = 'AXWindow' }
  assert(rejects { FocusAcceptanceReport.build(directory) }, 'The sheet rejection case must establish an actual sheet')

  artifacts(directory)
  path = File.join(directory, 'baseline-matrix-1-results.json')
  data = JSON.parse(File.read(path))
  data['results'].find { |row| row['scenario'] == 'noValue' }['outcome'] = 'permissionDenied'
  File.write(path, JSON.generate(data))
  assert(rejects { FocusAcceptanceReport.build(directory) }, 'Build 31 must deliver ordinary noValue, like the candidate')
  artifacts(directory)
  change_row(directory, scenario: 'noValue-blocked') { |row| row['outcome'] = 'permissionDenied' }
  assert(rejects { FocusAcceptanceReport.build(directory) }, 'Permission denial cannot masquerade as a rejected wrong target')

  artifacts(directory, mode: 'benchmark')
  assert(FocusAcceptanceReport.build(directory)['trials'] == 132, 'Benchmark-only repeat should retain 20 warm samples per shared path without claiming matrix coverage')
  artifacts(directory, mode: 'benchmark-reverse', baseline: '34', staged: true)
  report = FocusAcceptanceReport.build(directory)
  assert(report['order'] == 'BAAB' && report['trials'] == 132 && report['paths'].all? { |row| row['dispatch']['n'] == 20 },
         'Reverse comparison must verify the BAAB ledger and 20 warm samples')
  assert(report['paths'].all? { |row| row.fetch('stagesMS').fetch('startToReceiver').fetch('p95MS') == 11.0 },
         'Stage statistics must exclude the same warm-ups as the total')
  path = File.join(directory, 'candidate-benchmark-1000-results.json')
  original = File.read(path)
  [
    ->(row) { row.delete('stagesMS') },
    ->(row) { row['stagesMS'].delete('mainPostToReceiver') },
    ->(row) { row['stagesMS']['captureCall'] = 2.5 },
    ->(row) { row['stagesMS']['firstPostToMainPost'] = -0.1 },
    ->(row) { row['stagesMS']['startToReceiver'] = 2.5 }
  ].each do |damage|
    data = JSON.parse(original)
    damage.call(data.fetch('results').first)
    File.write(path, JSON.generate(data))
    assert(rejects { FocusAcceptanceReport.build(directory) }, 'A damaged stage record cannot be skipped, including during warm-up')
  end
  File.write(path, original)
  File.write(File.join(directory, 'run-mode.json'), JSON.generate('mode' => 'benchmark'))
  assert(rejects { FocusAcceptanceReport.build(directory) }, 'A BAAB ledger cannot be reported as ABBA')
  File.write(File.join(directory, 'run-mode.json'), JSON.generate('mode' => 'full'))
  assert(rejects { FocusAcceptanceReport.build(directory) }, 'The full historical functional matrix must still require build 31')
end
Dir.mktmpdir('focus-pair-tests-') do |root|
  forward, reverse = %w[forward reverse].map { |name| File.join(root, name) }
  [forward, reverse].each do |dir|
    Dir.mkdir(dir)
    artifacts(dir, baseline: '56', staged: true, mode: dir == forward ? 'full' : 'benchmark-reverse',
              receipt_delta: dir == forward ? 0.0 : 3.0)
    path = File.join(dir, 'inputs.json')
    inputs = JSON.parse(File.read(path))
    inputs['fixture'] = %w[report.rb protocol.rb].to_h do |file|
      [file, Digest::SHA256.file(File.expand_path("../../Support/FocusAcceptance/#{file}", __dir__)).hexdigest]
    end
    File.write(File.join(dir, 'done'), '')
    inputs['variants'] = { 'baseline' => { 'Example.swift' => 'b' * 64 }, 'candidate' => { 'Example.swift' => 'c' * 64 } }
    File.write(path, JSON.generate(inputs))
    File.write(File.join(dir, dir == forward ? 'PASS' : 'BENCHMARK-PASS'), "PASS\n")
  end
  pair = FocusAcceptanceReport.pair(forward, reverse)
  assert(pair['baselineBuild'] == '56' && pair['repeatOrders'] == ['BAAB'], 'A failed order must remain visible')
  [forward, reverse].each do |dir|
    path = File.join(dir, 'inputs.json')
    inputs = JSON.parse(File.read(path))
    inputs['baseline'] = inputs['productionArchiveSHA256'] = FocusAcceptanceProtocol::BASELINES.fetch('59')
    File.write(path, JSON.generate(inputs))
    if dir == forward
      assert(rejects { FocusAcceptanceReport.pair(forward, reverse) }, 'Accepted two different archived builds')
    end
  end
  pair = FocusAcceptanceReport.pair(forward, reverse)
  assert(pair['baselineBuild'] == '59' && pair['repeatOrders'] == ['BAAB'], 'The current daily baseline lost its repeat gate')
  assert(rejects { FocusAcceptanceReport.pair(forward, forward) }, 'Two forward runs are not a pair')
  path = File.join(reverse, 'inputs.json')
  original = File.read(path)
  [
    ->(inputs) { inputs['productionArchiveSHA256'] = '0' * 64 },
    ->(inputs) { inputs['fixture']['Sender.swift'] = 'd' * 64 },
    ->(inputs) { inputs['variants']['candidate']['Example.swift'] = 'd' * 64 },
    ->(inputs) { inputs['variants'].delete('baseline') },
    ->(inputs) { inputs['benchmarkTimingVersion'] = 1 }
  ].each do |change|
    inputs = JSON.parse(original)
    change.call(inputs)
    File.write(path, JSON.generate(inputs))
    assert(rejects { FocusAcceptanceReport.pair(forward, reverse) }, 'Different inputs must not be paired')
  end
  File.write(path, original)
  File.unlink(File.join(reverse, 'done'))
  assert(rejects { FocusAcceptanceReport.pair(forward, reverse) }, 'Missing cleanup marker accepted')
  File.write(File.join(reverse, 'done'), '')
  File.write(File.join(reverse, 'BENCHMARK-PASS'), '')
  assert(rejects { FocusAcceptanceReport.pair(forward, reverse) }, 'Empty pass marker accepted')
  File.unlink(File.join(reverse, 'BENCHMARK-PASS'))
  assert(rejects { FocusAcceptanceReport.pair(forward, reverse) }, 'Unfinished pair accepted')
end
puts 'Passed focus report tests (strict AX premises, recipient leakage, expected outcomes, warm samples, thresholds, repeat scope).'

Dir.mktmpdir('focus-pipeline-tests-') do |directory|
  artifacts(directory, baseline: '56', mode: 'benchmark', staged: true)
  path = File.join(directory, 'inputs.json')
  inputs = JSON.parse(File.read(path))
  File.write(path, JSON.generate(inputs.merge('productionArchiveSHA256' => '0' * 64)))
  assert(rejects { FocusAcceptanceReport.build(directory) }, 'A mismatched archive digest passed a single report')
  File.write(path, JSON.generate(inputs.merge('pipeline' => true)))
  assert(rejects { FocusAcceptanceReport.build(directory) }, 'A direct trial passed as a pipeline trial')
  files = Dir[File.join(directory, '*-results.json')]
  files.each do |file|
    data = JSON.parse(File.read(file))
    data.fetch('results').each do |r|
      r['pipelineMS'] = { 'recognition' => 0.005, 'capture' => 0.2, 'queue' => 0.1,
                          'dispatch' => 1, 'frameToReceiver' => r['stagesMS']['startToReceiver'] + 0.01 }
    end
    File.write(file, JSON.generate(data))
  end
  summary = FocusAcceptanceReport.build(directory)
  assert(summary['paths'].all? { |r| r['pipelineMS']['queue']['n'] == 20 }, 'Missing pipeline samples')
  data = JSON.parse(File.read(files.first))
  data['results'][0]['pipelineMS']['frameToReceiver'] = 0
  File.write(files.first, JSON.generate(data))
  assert(rejects { FocusAcceptanceReport.build(directory) }, 'Accepted receipt before recognition')
  File.write(path, JSON.generate(inputs))
  assert(rejects { FocusAcceptanceReport.build(directory) }, 'Accepted pipeline output as direct data')
end

# The interaction series carries a real Receiver ledger even for a Command-click.
Dir.mktmpdir('focus-interactions-') do |directory|
  revision = FocusAcceptanceProtocol::BASELINES.fetch('57')
  artifacts(directory, baseline: '57', mode: 'benchmark', staged: true)
  inputs = { 'baseline' => revision, 'productionArchiveSHA256' => revision, 'pipeline' => true, 'benchmarkTimingVersion' => 2 }
  File.write(File.join(directory, 'inputs.json'), JSON.generate(inputs))
  File.write(File.join(directory, 'run-mode.json'), JSON.generate('mode' => 'interactions'))
  keys = { 'close' => 13, 'new' => 17, 'back' => 33, 'forward' => 30, 'click' => -1, 'activate' => 30 }
  blocks = FocusAcceptanceProtocol.blocks(revision, 'interactions')
  assert(blocks.map(&:first) == %w[baseline candidate candidate baseline], 'Wrong interaction order')
  assert(FocusAcceptanceProtocol.blocks(revision, 'interactions-reverse').map(&:first) == %w[candidate baseline baseline candidate], 'Wrong reverse order')
  scenarios = %w[close close-repeat new new-repeat back back-repeat forward forward-repeat click click-repeat activate]
  all = blocks.map do |version, first, repeats, phase|
    seed = JSON.parse(File.read(File.join(directory, "#{version}-benchmark-#{first}-results.json")))['results'].first
    rows = repeats.times.flat_map do |iteration|
      scenarios.each_with_index.map do |scenario, index|
        trial = first + scenarios.length * iteration + index
        key = keys.fetch(scenario.split('-').first)
        row = Marshal.load(Marshal.dump(seed))
        row.merge!('phase' => phase, 'scenario' => scenario, 'trial' => trial, 'iteration' => iteration,
          'outcome' => key == 13 ? 'close.alreadyFocused' : 'sent',
          'initialKeyWindow' => scenario == 'activate' ? 124 : 123, 'windowListReads' => scenario == 'activate' ? 1 : 0,
          'pipelineMS' => { 'recognition' => 0.003, 'capture' => 0.1, 'queue' => 0.05, 'dispatch' => 0.5,
                            'frameToReceiver' => row['stagesMS']['startToReceiver'] + 0.01 })
        row['receipts'].each do |event|
          event['trial'] = trial
          event['keyCode'] = key unless event['type'] == 12
        end
        if key == -1
          row['receipts'] = row['receipts'][1, 2]
          row['receipts'].each_with_index { |e, i| e['type'] = i + 1; e['clickCount'] = 1 }
          row['posts'] = 2
        end
        row['onsetNS'] = 1_000_000_000 * (iteration * 6 + index.div(2)) + (index.odd? ? 160_000_000 : 0) + 1
        row['firstKeyReceiptMS'] = row['pipelineMS']['frameToReceiver']
        row['receipts'].each { |e| e['monitorEntryNS'] = row['onsetNS'] + (1e6 * row['firstKeyReceiptMS']).round }
        row
      end
    end
    [File.join(directory, "#{version}-#{phase}-#{first}-results.json"), rows]
  end
  save = lambda do
    all.each { |path, rows| File.write(path, JSON.generate('results' => rows)) }
    File.open(File.join(directory, 'receipts.jsonl'), 'w') { |file| all.each { |_, rows| rows.each { |r| r['receipts'].each { |e| file.puts JSON.generate(e) } } } }
  end
  save.call
  summary = FocusAcceptanceReport.build(directory)
  assert(summary['trials'] == 484 && summary['paths'].length == 22 && summary['order'] == 'ABBA', 'Incomplete interaction data')
  assert(summary['paths'].all? { |p| p['pipelineMS']['recognition']['n'] == 20 }, 'Missing warm samples')
  rows = all[0][1]
  [
    [4, ->(r) { r['receipts'][1]['keyCode'] = 30 }],
    [7, ->(r) { r['onsetNS'] += 510_000_000; r['receipts'].each { |e| e['monitorEntryNS'] += 510_000_000 } }],
    [8, ->(r) { r['receipts'].last['type'] = 1 }],
    [9, ->(r) { r['receipts'].first['clickCount'] = 2 }],
    [8, ->(r) { r['receipts'].first['window'] = 124 }],
    [8, ->(r) { r['receipts'].last['flags'] = 0 }],
    [8, ->(r) { r['receipts'].first['monitorEntryNS'] += 2_000_000 }],
    [8, ->(r) { r['receipts'].last['receiverPID'] = 9 }],
    [10, ->(r) { r['initialKeyWindow'] = r['targetWindow'] }],
    [1, ->(r) { r['outcome'] = 'close.restored' }]
  ].each do |index, mutate|
    original = Marshal.dump(rows[index])
    mutate.call(rows[index])
    save.call
    assert(rejects { FocusAcceptanceReport.build(directory) }, "Accepted invalid interaction at #{index}")
    rows[index] = Marshal.load(original)
  end
end
