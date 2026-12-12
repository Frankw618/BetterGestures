#!/usr/bin/env ruby
# Read only run artifacts, validate the declared matrix, then save compact timing evidence.
require 'json'
require 'digest'
require_relative 'protocol'

module FocusAcceptanceReport
  MATRIX = %w[ordinary sibling empty custom sheet panel noValue noValue-sibling noValue-blocked noValue-sheet-parent
              noValue-panel-sibling noValue-panel noValue-host-panel noValue-unlisted noValue-panel-t noValue-modal noValue-sheet].freeze
  BENCHMARK = %w[ordinary panel noValue].freeze
  INTERACTIONS = %w[close close-repeat new new-repeat back back-repeat forward forward-repeat click click-repeat activate].freeze
  ACTION_KEYS = { 'close' => 13, 'new' => 17, 'back' => 33, 'forward' => 30, 'activate' => 30 }.freeze
  STAGES = %w[captureCall targetResolved targetToFirstPost firstPostToMainPost mainPostToReceiver startToReceiver].freeze
  PIPELINE = %w[recognition capture queue dispatch frameToReceiver].freeze
  CLOSE_RESULTS = %w[restored alreadyFocused targetStillVisible originUnavailable prompt userChanged originalUnavailable unconfirmed restoreFailed].freeze

  def self.verify_stages(row)
    stages = row['stagesMS']
    unless stages.is_a?(Hash) && STAGES.all? { |key| (v = stages[key]).is_a?(Numeric) && v.finite? && v >= 0 }
      raise "Missing or invalid stage duration in trial #{row.fetch('trial')}"
    end
    # captureCall is a part of targetResolved. The four other non-overlapping spans add to startToReceiver.
    total = stages.values_at('targetResolved', 'targetToFirstPost', 'firstPostToMainPost', 'mainPostToReceiver').sum
    unless stages['captureCall'] <= stages['targetResolved'] && (stages['startToReceiver'] - total).abs <= 0.000001
      raise "Unordered or inconsistent stage timings in trial #{row.fetch('trial')}"
    end
  end

  def self.statistics(values)
    ordered = values.sort
    raise 'No timing samples' if ordered.empty?
    raise 'Invalid timing sample' unless ordered.all? { |value| value.is_a?(Numeric) && value.finite? && value >= 0 }
    middle = ordered.length / 2
    median = ordered.length.odd? ? ordered[middle] : (ordered[middle - 1] + ordered[middle]) / 2.0
    { 'n' => ordered.length, 'medianMS' => median, 'p95MS' => ordered[(ordered.length * 0.95).ceil - 1],
      'p99MS' => ordered[(ordered.length * 0.99).ceil - 1], 'minMS' => ordered.first, 'maxMS' => ordered.last }
  end

  def self.expected_delivery(row, modern)
    scenario = row.fetch('scenario')
    if %w[sibling noValue-sibling].include?(scenario)
      initial = row.fetch('initialKeyWindow')
      receiver = row.fetch('receiverStateBefore')
      ax = row.fetch('axBefore')
      pid = row.fetch('targetPID')
      raise "Sibling was not independently confirmed: #{row['trial']}" unless
        initial.positive? && initial != row.fetch('targetWindow') && initial == row.fetch('expectedKeyWindow') &&
        receiver['keyWindow'] == initial && receiver['pid'] == pid && row['foregroundBefore'] == pid &&
        ax['appWindowNumber'] == initial && ax['appWindowPID'] == pid && ax['validWindowIdentity'] == true &&
        ax['frontmostValue'] == true && row['outcome'] != 'close.alreadyFocused'
    end
    return true unless scenario.start_with?('noValue')

    ax = row.fetch('axBefore')
    receiver = row.fetch('receiverStateBefore')
    trial = row.fetch('trial')
    window = row.fetch('targetWindow')
    pid = row.fetch('targetPID')
    no_values = %w[systemElement appElement].all? do |field|
      read = ax.fetch(field)
      read['status'] == -25212 && read['hasValue'] == false
    end
    raise "noValue precondition not established: #{trial}" unless no_values && ax['reproducedNoValue'] == true
    sheet = %w[noValue-sheet noValue-sheet-parent].include?(scenario)
    metadata = sheet ? ax['roleValue'] == 'AXSheet' : ax['validFocusMetadata'] == true
    identity = ax.fetch('appWindow')
    raise "Missing focused-window identity: #{trial}" unless ax['validWindowIdentity'] == true && metadata &&
      identity['status'] == 0 && identity['hasValue'] == true && receiver['pid'] == pid && pid.positive? &&
      ax['appWindowPID'] == pid && ax.fetch('appWindowNumber').positive? && window.positive?

    key = receiver.fetch('keyWindow')
    exact = key == window && ax['appWindowNumber'] == window && ax['frontmostValue'] == true
    ordinary = exact && ax['roleValue'] == 'AXWindow' && ax['subroleValue'] == 'AXStandardWindow' &&
      ax['modalValue'] == false && ax['minimizedValue'] == false
    if scenario == 'noValue-host-panel'
      host = row.fetch('hostStateBefore')
      raise "Competing Host panel not established: #{trial}" unless host['panelIsKey'] == true &&
        host.fetch('keyWindow').positive? && host['keyWindow'] == host['panelWindow'] && row['foregroundBefore'] == pid
      return ordinary
    end
    raise "AX focused window differs from receiver key window: #{trial}" unless ax['appWindowNumber'] == key

    case scenario
    when 'noValue-unlisted'
      list = ax.fetch('appWindows')
      raise "Missing AXWindows regression premise: #{trial}" unless ordinary && [-25212, -25205, -25208].include?(list['status']) && list['hasValue'] == false
      raise "Unexpected AXWindows lookup: #{trial}" unless row['windowListReads'] == 0
    when 'noValue-blocked', 'noValue-sheet-parent', 'noValue-panel-sibling'
      raise "Wrong-window refusal setup missing: #{trial}" unless key != window && receiver['blocksTargetFocus'] == true
      if scenario == 'noValue-panel-sibling'
        raise "Competing Receiver panel was not key: #{trial}" unless receiver['panelIsKey'] == true &&
          receiver['panelWindow'] == key && ax['roleValue'] == 'AXWindow' && ax['subroleValue'] == 'AXSystemDialog'
      end
      return false
    when 'noValue-sibling'
      return true # The independent sibling check above also covers numbered system focus.
    when 'noValue-panel', 'noValue-panel-t', 'noValue-modal', 'noValue-sheet'
      raise "Expected exact focused target: #{trial}" unless exact
      case scenario
      when 'noValue-panel', 'noValue-panel-t'
        raise "Expected nonactivating system-dialog panel: #{trial}" unless ax['roleValue'] == 'AXWindow' &&
          ax['subroleValue'] == 'AXSystemDialog' && receiver['panelIsKey'] == true && receiver['panelWindow'] == window
      when 'noValue-modal'
        raise "AppKit modal session and AX modal target disagree: #{trial}" unless receiver['modalWindow'] == window &&
          ax['roleValue'] == 'AXWindow' && ax['modalValue'] == true
        raise "Modal session ended during trial: #{trial}" unless row.fetch('receiverStateAfter')['modalWindow'] == window
      end
      return modern
    else
      raise "Ordinary key window was not established: #{trial}" unless ordinary
    end
    true
  end

  def self.compare(baseline, candidate)
    %w[medianMS p95MS].to_h do |stat|
      delta = candidate.fetch(stat) - baseline.fetch(stat)
      threshold = [2.0, baseline.fetch(stat) * 0.2].max
      [stat, { 'baselineMS' => baseline.fetch(stat), 'candidateMS' => candidate.fetch(stat),
               'deltaMS' => delta, 'allowedIncreaseMS' => threshold, 'meetsThreshold' => delta <= threshold }]
    end
  end

  def self.verify_interaction(row, previous, receiver)
    scenario = row.fetch('scenario')
    trial = row.fetch('trial')
    window = row.fetch('targetWindow')
    initial = row.fetch('initialKeyWindow')
    activate = scenario == 'activate'
    raise "Wrong initial focus: #{trial}" unless window.positive? && initial.positive? && (initial != window) == activate &&
      (!activate || row['windowListReads'].positive?) && row['targetPID'] == receiver &&
      row['foregroundBefore'] == receiver && row['foregroundAfter'] == receiver &&
      row.fetch('receipts').all? { |event| event['foregroundPID'] == receiver }
    onset = row.fetch('onsetNS')
    raise "Missing onset: #{trial}" unless onset.is_a?(Integer) && onset.positive?
    primary = row.fetch('receipts')[scenario.start_with?('click') ? 0 : 1]
    time = primary && primary['monitorEntryNS']
    unless time.is_a?(Integer) && time >= onset && [row['firstKeyReceiptMS'], row.dig('pipelineMS', 'frameToReceiver')].all? { |t|
      t.is_a?(Numeric) && (t - (time - onset) / 1e6).abs < 0.000001
    }
      raise "Interaction timing disagrees with receiver ledger: #{trial}"
    end
    if previous
      gap = (onset - previous.fetch('onsetNS')) / 1e6
      if scenario.end_with?('-repeat')
        raise "Wrong repeat interval: #{trial}" unless (120..300).cover?(gap) && previous['targetWindow'] == window
      elsif !activate
        raise "Missing pause before #{trial}" unless gap >= 300
      end
    end
    expected = scenario.start_with?('close') ? 'close.alreadyFocused' : 'sent'
    raise "Unexpected interaction outcome: #{trial}" unless row['outcome'] == expected
  end

  def self.verify_click(row)
    events = row.fetch('receipts')
    raise 'Unpaired Command-click' unless events.map { |e| e['type'] } == [1, 2]
    events.each do |event|
      raise 'Incorrect Command-click receipt' unless event['trial'] == row['trial'] && event['receiverPID'] == row['targetPID'] &&
        event['sourcePID'] == row['senderPID'] && event['flags'].is_a?(Integer) && event['flags'] & 0xffff0000 == 0x100000 &&
        event['clickCount'] == 1 && event['window'] == row['targetWindow'] && event['keyWindow'] == row['targetWindow']
    end
  end

  def self.verify_cleanup(directory)
    read = ->(name) { JSON.parse(File.read(File.join(directory, name))) }
    cleanup = read.call('cleanup.json')
    raise 'A ledger writer is still running' unless cleanup.fetch('remainingPIDs') == []
    original_app = read.call('original-foreground.json')
    raise 'Missing original foreground bundle path' unless original_app.fetch('bundleURL').start_with?('/')
    original = original_app.fetch('pid')
    helpers = %w[host.json receiver.json].map { |name| read.call(name).fetch('pid') }
    before = cleanup.fetch('foregroundBefore')
    after = cleanup.fetch('foregroundAfter')
    available = cleanup.fetch('originalForegroundAvailable')
    raise 'Incomplete cleanup foreground observation' unless [original, before, after, *helpers].all? { |pid| pid.is_a?(Integer) && pid.positive? } &&
      helpers.uniq.length == 2 && !helpers.include?(original) && !helpers.include?(after) && [true, false].include?(available)
    if helpers.include?(before) && available && after != original
      raise 'Original foreground was available but was not restored after fixture use'
    end
  end

  def self.build(directory)
    verify_cleanup(directory)
    inputs = JSON.parse(File.read(File.join(directory, 'inputs.json')))
    baseline_revision = inputs.fetch('baseline')
    same_generation = FocusAcceptanceProtocol::ARCHIVES.value?(baseline_revision)
    timing_version = inputs.fetch('benchmarkTimingVersion', 1)
    raise "Unknown benchmark timing version: #{timing_version}" unless [1, 2].include?(timing_version)
    mode = JSON.parse(File.read(File.join(directory, 'run-mode.json'))).fetch('mode')
    blocks = FocusAcceptanceProtocol.blocks(baseline_revision, mode)
    interactions = mode.start_with?('interactions')
    pipeline = inputs.fetch('pipeline', false)
    raise 'Missing pipeline in interaction run' if interactions && pipeline != true
    raise 'Invalid pipeline mode' unless [true, false].include?(pipeline)
    if pipeline && (!FocusAcceptanceProtocol::PIPELINE_ARCHIVES.include?(baseline_revision) || mode == 'full')
      raise 'Unsupported pipeline test configuration'
    end
    paths = interactions ? INTERACTIONS : BENCHMARK
    receiver = JSON.parse(File.read(File.join(directory, 'receiver.json'))).fetch('pid')
    rows = blocks.flat_map do |version, first, repeats, phase|
      name = "#{version}-#{phase}-#{first}-results.json"
      data = JSON.parse(File.read(File.join(directory, name))).fetch('results')
      scenarios = phase == 'matrix' ? MATRIX : paths
      expected = repeats.times.flat_map { |iteration| scenarios.map { |scenario| [iteration, scenario] } }
      actual = data.map { |row| [row.fetch('iteration'), row.fetch('scenario')] }
      raise "Incomplete or reordered result block: #{name}" unless actual == expected
      data.each_with_index do |row, index|
        raise "Mismatched result identity: #{name}" unless row['version'] == version && row['phase'] == phase &&
          row['firstTrial'] == first && row['trial'] == first + index
        raise "Failed trial: #{row['trial']}" unless row['passed'] == true && row['rejectedTargets'] == 0 && row['deniedPosts'] == 0 &&
          row.fetch('hostReceipts').empty? && row['modifiersBalanced'] == true
        scenario = row.fetch('scenario')
        modern = version == 'candidate' || same_generation
        should_deliver = expected_delivery(row, modern)
        # A receiver keeps the existing non-key session state on Command's edges.
        # Older archived reports did not record that state and required zero.
        ambient = same_generation ? row.fetch('ambientFlags') : row.fetch('ambientFlags', 0)
        after = same_generation ? row.fetch('ambientAfter') : row.fetch('ambientAfter', 0)
        raise "Invalid ambient flags: #{row['trial']}" unless ambient.is_a?(Integer) &&
          (ambient & 0xff000000) == ambient && after == ambient
        events = row.fetch('receipts')
        raise "Event-post count differs from receipts: #{row['trial']}" unless row['posts'] == events.length
        verify_interaction(row, index.zero? ? nil : data[index - 1], receiver) if interactions
        if %w[panel noValue-panel noValue-panel-t].include?(scenario)
          host_pid = row.fetch('hostStateBefore').fetch('pid')
          raise "Nonactivating panel lacks a foreground Host: #{row['trial']}" unless host_pid.positive? &&
            row['targetPID'] != host_pid && row['foregroundBefore'] == host_pid
          if should_deliver
            raise "Nonactivating panel changed foreground: #{row['trial']}" unless row['foregroundAfter'] == host_pid &&
              events.all? { |event| event['foregroundPID'] == host_pid }
          end
        end
        raise "Wrong independent case classification: #{row['trial']}" unless row['expectedDelivery'] == should_deliver
        if should_deliver
          if interactions && scenario.start_with?('click')
            verify_click(row)
            next
          end
          close = modern && CLOSE_RESULTS.any? { |r| row['outcome'] == "close.#{r}" }
          sent = if interactions
            row['outcome'] == 'sent' || close
          elsif same_generation
            scenario == 'noValue-panel-t' ? row['outcome'] == 'sent' : close
          else
            row['outcome'] == 'sent' || close
          end
          raise "Missing intended key pair: #{row['trial']}" unless sent && row['correctKeyPair'] && row['completeChord']
          raise "Wrong shortcut sequence: #{row['trial']}" unless events.map { |event| event['type'] } == [12, 10, 11, 12]
          expected_flags = [ambient | 0x100000, 0x100000, 0x100000, ambient]
          key_code = interactions ? ACTION_KEYS.fetch(scenario.split('-').first) : (scenario == 'noValue-panel-t' ? 17 : 13)
          events.each_with_index do |event, index|
            raise "Receipt belongs to a different trial: #{row['trial']}" unless event['trial'] == row['trial']
            raise "Wrong event owner or modifier flags: #{row['trial']}" unless event['receiverPID'] == row['targetPID'] &&
              event['sourcePID'] == row['senderPID'] && event['flags'].is_a?(Integer) &&
              event['flags'] & 0xffff0000 == expected_flags[index] && event['keyCode'] == ([0, 3].include?(index) ? 55 : key_code)
            if [1, 2].include?(index)
              raise "Wrong key recipient: #{row['trial']}" unless event['window'] == row['targetWindow'] && event['keyWindow'] == row['targetWindow']
            end
          end
        else
          # A timeout before target capture says nothing about rejection at the focus gate.
          failure = row.fetch('outcome')
          fields = failure.split('.')
          if modern && fields.length == 3 && fields.first == 'notSent' && CLOSE_RESULTS.include?(fields.last)
            failure = fields[1]
          end
          focus_refused = failure == 'focusFailed' || (failure == 'timedOut' && row.fetch('windowListReads').positive?)
          raise "Unrelated failure in focus rejection case: #{row['trial']}" unless focus_refused
          raise "Unexpected event in focus rejection case: #{row['trial']}" unless row.fetch('receipts').empty? && row['posts'] == 0
        end
      end
      data
    end
    raise 'Duplicate trial identities' unless rows.map { |row| row.fetch('trial') }.uniq.length == rows.length
    raise 'Host received input' unless File.zero?(File.join(directory, 'host-receipts.jsonl'))
    ledger = File.readlines(File.join(directory, 'receipts.jsonl')).map { |line| JSON.parse(line) }
    raise 'Receiver event ledger differs from trial receipts' unless ledger == rows.flat_map { |row| row.fetch('receipts') }
    measured = rows.reject { |row| row['phase'] == 'matrix' }
    raise 'Unexpected pipeline sample' if !pipeline && measured.any? { |row| row.key?('pipelineMS') }
    staged = same_generation || timing_version == 2 || measured.any? { |row| row.key?('stagesMS') }
    measured.each { |row| verify_stages(row) } if staged
    if pipeline
      measured.each do |row|
        times = row.fetch('pipelineMS')
        unless times.is_a?(Hash) && PIPELINE.all? { |k| (v = times[k]).is_a?(Numeric) && v.finite? && v >= 0 } &&
               times['frameToReceiver'] + 0.001 >= times['recognition'] + row.fetch('stagesMS').fetch('startToReceiver')
          raise "Incomplete or inconsistent pipeline timings: #{row.fetch('trial')}"
        end
      end
    end
    summaries = measured.group_by { |row| [row['version'], row['scenario']] }.map do |(version, scenario), samples|
      warm = samples.reject { |row| row['iteration'] == 0 }
      raise 'Benchmark must contain 20 warm samples and two excluded first iterations per path' unless samples.length == 22 && warm.length == 20
      summary = { 'version' => version, 'scenario' => scenario,
        'dispatch' => statistics(warm.map { |row| row.fetch('elapsedMS') }),
        'firstKeyReceipt' => statistics(warm.map { |row| row.fetch('firstKeyReceiptMS') }),
        'firstIterationSamples' => samples.select { |row| row['iteration'] == 0 }.map { |row| row.slice('trial', 'elapsedMS', 'firstKeyReceiptMS') },
        'allDispatch' => statistics(samples.map { |row| row.fetch('elapsedMS') }) }
      summary['stagesMS'] = STAGES.to_h { |key| [key, statistics(warm.map { |row| row.fetch('stagesMS').fetch(key) })] } if staged
      summary['pipelineMS'] = PIPELINE.to_h { |key| [key, statistics(warm.map { |row| row.fetch('pipelineMS').fetch(key) })] } if pipeline
      summary
    end
    comparisons = paths.map do |scenario|
      baseline = summaries.find { |row| row['version'] == 'baseline' && row['scenario'] == scenario }
      candidate = summaries.find { |row| row['version'] == 'candidate' && row['scenario'] == scenario }
      # Keep the existing dispatch statistics field for consumers of archived reports.
      stats = compare(baseline.fetch('dispatch'), candidate.fetch('dispatch'))
      receipt = compare(baseline.fetch('firstKeyReceipt'), candidate.fetch('firstKeyReceipt'))
      comparison = { 'scenario' => scenario, 'statistics' => stats, 'firstKeyReceipt' => receipt }
      gated = stats.values
      if same_generation
        entry = compare(baseline.fetch('stagesMS').fetch('startToReceiver'), candidate.fetch('stagesMS').fetch('startToReceiver'))
        comparison['startToReceiver'] = entry
        gated.concat(receipt.values).concat(entry.values)
      end
      comparison.merge('meetsThreshold' => gated.all? { |stat| stat['meetsThreshold'] })
    end
    meets_threshold = comparisons.all? { |comparison| comparison['meetsThreshold'] }
    order = blocks.reject { |_, _, _, phase| phase == 'matrix' }.map { |version, *| version == 'baseline' ? 'A' : 'B' }.join
    { 'baseline' => baseline_revision, 'mode' => mode, 'order' => order, 'trials' => rows.length,
      'meetsThreshold' => meets_threshold, 'needsRepeat' => !meets_threshold,
      'timingScope' => interactions ? 'Synthetic lift to terminal history. Receipt is the primary key or directed mouse down. Setup excluded.' :
        pipeline ? 'Synthetic lift to terminal history callback. startToReceiver begins at recognition.' :
        'Production capture through dispatch; first-key receipt uses monotonic receiver time. Setup and artifact writes are excluded.',
      'gatedMetrics' => same_generation ? %w[dispatch firstKeyReceipt startToReceiver] : %w[dispatch],
      'interpretation' => 'Twenty warm samples per path exclude the first iteration in each block. For each gated metric, an increase in median or p95 above max(2 ms, 20% of baseline) requires a fresh benchmark run. A confirmed regression blocks delivery. PASS covers functional checks and sample completeness.',
      'paths' => summaries, 'comparisons' => comparisons }
  end

  # Recompute from the ledgers. Never pool the two orders or trust a stale performance.json.
  def self.pair(forward, reverse)
    reference = nil
    reports = [forward, reverse].zip(%w[ABBA BAAB]).map do |directory, order|
      inputs = JSON.parse(File.read(File.join(directory, 'inputs.json')))
      revision = inputs.fetch('baseline')
      unless FocusAcceptanceProtocol::ARCHIVES.value?(revision) && inputs.fetch('productionArchiveSHA256') == revision
        raise 'Pair comparison requires a pinned source archive'
      end
      variants = inputs.fetch('variants')
      [inputs.fetch('fixture'), variants.fetch('baseline'), variants.fetch('candidate')].each do |hashes|
        unless hashes.is_a?(Hash) && !hashes.empty? && hashes.values.all? { |h| h.is_a?(String) && h.match?(/\A[0-9a-f]{64}\z/) }
          raise 'Missing or invalid fixture or source hashes'
        end
      end
      %w[report.rb protocol.rb].each do |file|
        unless Digest::SHA256.file(File.join(__dir__, file)).hexdigest == inputs.fetch('fixture').fetch(file)
          raise "Use the matching archived #{file} for this pair"
        end
      end
      identity = inputs.slice('baseline', 'variants', 'fixture', 'pipeline').merge('benchmarkTimingVersion' => inputs.fetch('benchmarkTimingVersion'))
      report = build(directory)
      identity['interactions'] = true if report.fetch('mode').start_with?('interactions')
      reference ||= identity
      raise 'Different baseline, timing protocol, sources or fixture' unless identity == reference
      raise "Expected #{order} in #{directory}" unless report.fetch('order') == order
      marker = report.fetch('mode') == 'full' ? 'PASS' : 'BENCHMARK-PASS'
      passed = File.join(directory, marker)
      raise "Unfinished run in #{directory}" unless File.file?(passed) && File.read(passed).strip == 'PASS' &&
        File.file?(File.join(directory, 'done')) && !File.exist?(File.join(directory, 'active'))
      report
    end
    { 'baselineBuild' => FocusAcceptanceProtocol::ARCHIVES.key(reference.fetch('baseline')), 'inputs' => reference,
      'repeatOrders' => reports.select { |report| report.fetch('needsRepeat') }.map { |report| report.fetch('order') },
      'runs' => reports }
  end
end

if $PROGRAM_NAME == __FILE__
  if ARGV.length == 3 && ARGV.first == '--pair'
    pair = FocusAcceptanceReport.pair(*ARGV.drop(1))
    puts JSON.pretty_generate(pair)
    exit(pair.fetch('repeatOrders').empty? ? 0 : 2)
  end
  abort 'usage: ruby report.rb OUTPUT_DIRECTORY | --pair FORWARD REVERSE' unless ARGV.length == 1
  report = FocusAcceptanceReport.build(ARGV.fetch(0))
  File.write(File.join(ARGV.fetch(0), 'performance.json'), JSON.pretty_generate(report) + "\n")
  puts "Validated #{report.fetch('trials')} trials and 20 warm timing samples per benchmark path. meetsThreshold=#{report.fetch('meetsThreshold')} needsRepeat=#{report.fetch('needsRepeat')}"
end
