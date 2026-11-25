#!/usr/bin/env ruby
require 'tmpdir'
require 'json'
require_relative '../../Support/FocusAcceptance/report'

def assert(condition, message)
  raise message unless condition
end

def artifacts(directory, delta: 0.0, mode: 'full')
  File.write(File.join(directory, 'run-mode.json'), JSON.generate('mode' => mode))
  File.write(File.join(directory, 'inputs.json'), JSON.generate('baseline' => '3053c5e558426f3c77938ebdbce635ffb74ff8f9'))
  ledger = []
  FocusAcceptanceReport::BLOCKS.each do |version, first, repeats, phase|
    next if mode == 'benchmark' && phase == 'matrix'
    scenarios = phase == 'matrix' ? FocusAcceptanceReport::MATRIX : FocusAcceptanceReport::BENCHMARK
    rows = repeats.times.flat_map do |iteration|
      scenarios.map do |scenario|
        should_deliver = !%w[noValue-blocked noValue-sheet-parent noValue-panel-sibling noValue-panel].include?(scenario)
        unlisted_baseline = scenario == 'noValue-unlisted' && version == 'baseline'
        delivered = should_deliver && !unlisted_baseline
        elapsed = iteration == 0 ? (version == 'baseline' ? 900.0 : 20.0) : 10.0 + (version == 'candidate' ? delta : 0.0)
        { 'version' => version, 'phase' => phase, 'firstTrial' => first, 'iteration' => iteration, 'scenario' => scenario,
          'trial' => first + iteration * scenarios.length + scenarios.index(scenario), 'passed' => true, 'deniedPosts' => 0, 'rejectedTargets' => 0,
          'posts' => delivered ? 4 : 0, 'windowListReads' => unlisted_baseline ? 1 : 0,
          'hostReceipts' => [], 'modifiersBalanced' => true,
          'expectedDelivery' => delivered, 'outcome' => delivered ? 'sent' : 'focusFailed', 'correctKeyPair' => delivered,
          'completeChord' => delivered, 'receipts' => delivered ? [12, 10, 11, 12].each_with_index.map { |type, index|
            { 'type' => type, 'flags' => index == 3 ? 0 : 0x100000, 'keyCode' => [0, 3].include?(index) ? 55 : 13,
              'sourcePID' => 99, 'receiverPID' => 7, 'window' => 123, 'keyWindow' => 123 }
          } : [],
          'elapsedMS' => elapsed, 'firstKeyReceiptMS' => elapsed + 0.1, 'targetWindow' => 123, 'targetPID' => 7, 'senderPID' => 99,
          'receiverStateBefore' => { 'keyWindow' => 123 },
          'axBefore' => { 'reproducedNoValue' => true, 'validFocusMetadata' => scenario != 'noValue-sheet-parent',
            'validWindowIdentity' => true,
            'systemElement' => { 'status' => -25212 }, 'appElement' => { 'status' => -25212 },
            'appWindow' => { 'status' => 0, 'hasValue' => true }, 'appWindowPID' => 7,
            'appWindows' => { 'status' => -25212, 'hasValue' => false },
            'appWindowNumber' => 123, 'frontmostValue' => true, 'roleValue' => scenario == 'noValue-sheet-parent' ? 'AXSheet' : 'AXWindow',
            'subroleValue' => 'AXStandardWindow', 'modalValue' => false, 'minimizedValue' => false } }
      end
    end
    File.write(File.join(directory, "#{version}-#{phase}-#{first}-results.json"), JSON.generate('results' => rows))
    ledger.concat(rows.flat_map { |row| row.fetch('receipts') })
  end
  File.write(File.join(directory, 'host-receipts.jsonl'), '')
  File.write(File.join(directory, 'receipts.jsonl'), ledger.map { |event| JSON.generate(event) + "\n" }.join)
end

def change_row(directory, scenario: 'noValue')
  path = File.join(directory, 'candidate-matrix-100-results.json')
  data = JSON.parse(File.read(path))
  yield data.fetch('results').find { |row| row['scenario'] == scenario }
  File.write(path, JSON.generate(data))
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
  assert(report['trials'] == 216, 'Full matrix/benchmark trial count differs')
  assert(report['comparisons'].map { |row| row['scenario'] } == %w[ordinary panel noValue], 'Both builds need all three paired performance comparisons')
  assert(report['meetsThreshold'] && !report['needsRepeat'], 'Unchanged warm timings failed thresholds')
  report['paths'].each do |path|
    assert(path['dispatch']['n'] == 20 && path['dispatch']['medianMS'] == 10.0, 'Cold samples polluted the 20 warm samples')
    assert(path['firstIterationSamples'].length == 2, 'First iterations not retained separately')
  end

  artifacts(directory, delta: 3.0)
  report = FocusAcceptanceReport.build(directory)
  assert(!report['meetsThreshold'] && report['needsRepeat'], 'A material regression must request a repeat')
  artifacts(directory, delta: 2.0)
  assert(FocusAcceptanceReport.build(directory)['meetsThreshold'], 'The exact allowed increase should pass')

  [
    ['success plus nil cannot reproduce noValue', ->(row) { row['axBefore']['systemElement']['status'] = 0 }],
    ['invalid focus metadata cannot become an expected rejection', ->(row) { row['axBefore']['validFocusMetadata'] = false }],
    ['host input leakage must fail', ->(row) { row['hostReceipts'] = [{ 'type' => 12 }] }],
    ['fixture interception cannot masquerade as a legitimate production outcome', ->(row) { row['rejectedTargets'] = 1 }],
    ['extra Shift cannot masquerade as Command-W', ->(row) { row['receipts'][1]['flags'] |= 0x20000 }],
    ['main key-up must use the same exact modifier chord', ->(row) { row['receipts'][2]['flags'] = 0 }],
    ['modifiers sent to another process must fail', ->(row) { row['receipts'][0]['receiverPID'] = 8 }],
    ['candidate output cannot choose its own expected delivery', ->(row) { row['expectedDelivery'] = false }],
    ['duplicate or mismatched trial must fail', ->(row) { row['trial'] = 1 }]
  ].each do |name, mutation|
    artifacts(directory)
    change_row(directory, &mutation)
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
  assert(rejects { FocusAcceptanceReport.build(directory) }, 'Build 30 must deliver ordinary noValue, like the candidate')
  artifacts(directory)
  change_row(directory, scenario: 'noValue-blocked') { |row| row['outcome'] = 'permissionDenied' }
  assert(rejects { FocusAcceptanceReport.build(directory) }, 'Permission denial cannot masquerade as a rejected wrong target')

  artifacts(directory, mode: 'benchmark')
  assert(FocusAcceptanceReport.build(directory)['trials'] == 132, 'Benchmark-only repeat should retain 20 warm samples per shared path without claiming matrix coverage')
end
puts 'Passed focus report tests (strict AX premises, recipient leakage, expected outcomes, warm samples, thresholds, repeat scope).'
