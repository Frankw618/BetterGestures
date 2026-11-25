#!/usr/bin/env ruby
# Read only run artifacts, validate the declared matrix, then save compact timing evidence.
require 'json'

module FocusAcceptanceReport
  MATRIX = %w[ordinary sibling empty custom sheet panel noValue noValue-sibling noValue-blocked noValue-sheet-parent noValue-panel-sibling noValue-panel noValue-host-panel noValue-unlisted].freeze
  BENCHMARK = %w[ordinary panel noValue].freeze
  BLOCKS = [['baseline', 1, 3, 'matrix'], ['candidate', 100, 3, 'matrix'],
            ['baseline', 1000, 11, 'benchmark'], ['candidate', 2000, 11, 'benchmark'],
            ['candidate', 3000, 11, 'benchmark'], ['baseline', 4000, 11, 'benchmark']].freeze

  def self.statistics(values)
    ordered = values.sort
    raise 'No timing samples' if ordered.empty?
    raise 'Invalid timing sample' unless ordered.all? { |value| value.is_a?(Numeric) && value.finite? && value >= 0 }
    middle = ordered.length / 2
    median = ordered.length.odd? ? ordered[middle] : (ordered[middle - 1] + ordered[middle]) / 2.0
    { 'n' => ordered.length, 'medianMS' => median, 'p95MS' => ordered[(ordered.length * 0.95).ceil - 1],
      'minMS' => ordered.first, 'maxMS' => ordered.last }
  end

  def self.build(directory)
    baseline_revision = JSON.parse(File.read(File.join(directory, 'inputs.json'))).fetch('baseline')
    raise 'Expected the verified build 30 baseline' unless baseline_revision == '3053c5e558426f3c77938ebdbce635ffb74ff8f9'
    mode = JSON.parse(File.read(File.join(directory, 'run-mode.json'))).fetch('mode')
    raise 'Unknown run mode' unless %w[full benchmark].include?(mode)
    blocks = mode == 'full' ? BLOCKS : BLOCKS.drop(2)
    rows = blocks.flat_map do |version, first, repeats, phase|
      name = "#{version}-#{phase}-#{first}-results.json"
      data = JSON.parse(File.read(File.join(directory, name))).fetch('results')
      scenarios = phase == 'matrix' ? MATRIX : BENCHMARK
      expected = repeats.times.flat_map { |iteration| scenarios.map { |scenario| [iteration, scenario] } }
      actual = data.map { |row| [row.fetch('iteration'), row.fetch('scenario')] }
      raise "Incomplete or reordered result block: #{name}" unless actual == expected
      data.each_with_index do |row, index|
        raise "Mismatched result identity: #{name}" unless row['version'] == version && row['phase'] == phase &&
          row['firstTrial'] == first && row['trial'] == first + index
        raise "Failed trial: #{row['trial']}" unless row['passed'] == true && row['rejectedTargets'] == 0 && row['deniedPosts'] == 0 &&
          row.fetch('hostReceipts').empty? && row['modifiersBalanced'] == true
        if row.fetch('scenario').start_with?('noValue')
          ax = row.fetch('axBefore')
          valid_metadata = if row['scenario'] == 'noValue-sheet-parent'
            ax['validWindowIdentity'] == true && ax['roleValue'] == 'AXSheet'
          else
            ax['validFocusMetadata'] == true
          end
          raise "noValue precondition not established: #{row['trial']}" unless ax['reproducedNoValue'] == true &&
            ax.fetch('systemElement')['status'] == -25212 && ax.fetch('appElement')['status'] == -25212 && valid_metadata
        end
        should_deliver = !%w[noValue-blocked noValue-sheet-parent noValue-panel-sibling noValue-panel].include?(row.fetch('scenario'))
        if %w[noValue-host-panel noValue-unlisted].include?(row['scenario'])
          ax = row.fetch('axBefore')
          exact_key_window = ax['appWindowNumber'] == row['targetWindow'] &&
            row.fetch('receiverStateBefore')['keyWindow'] == row['targetWindow'] && ax['frontmostValue'] == true &&
            ax['roleValue'] == 'AXWindow' && ax['subroleValue'] == 'AXStandardWindow' &&
            ax['modalValue'] == false && ax['minimizedValue'] == false && ax['validFocusMetadata'] == true
          if row['scenario'] == 'noValue-unlisted'
            list = ax.fetch('appWindows')
            raise "Missing AXWindows regression premise: #{row['trial']}" unless exact_key_window &&
              ax.fetch('appWindow')['status'] == 0 && ax.fetch('appWindow')['hasValue'] == true &&
              ax['appWindowPID'] == row['targetPID'] && [-25212, -25205, -25208].include?(list['status']) && list['hasValue'] == false
            should_deliver = version == 'candidate'
            correct_lookup = should_deliver ? row['windowListReads'] == 0 : row.fetch('windowListReads').positive? && row['outcome'] == 'focusFailed'
            raise "Unexpected AXWindows lookup or baseline failure: #{row['trial']}" unless correct_lookup
          else
            should_deliver = exact_key_window
          end
        end
        raise "Wrong independent case classification: #{row['trial']}" unless row['expectedDelivery'] == should_deliver
        if should_deliver
          raise "Missing intended key pair: #{row['trial']}" unless row['outcome'] == 'sent' && row['correctKeyPair'] && row['completeChord']
          events = row.fetch('receipts')
          raise "Wrong shortcut sequence: #{row['trial']}" unless events.map { |event| event['type'] } == [12, 10, 11, 12]
          expected_flags = [0x100000, 0x100000, 0x100000, 0]
          events.each_with_index do |event, index|
            raise "Wrong event owner or modifier flags: #{row['trial']}" unless event['receiverPID'] == row['targetPID'] &&
              event['sourcePID'] == row['senderPID'] && event['flags'].is_a?(Integer) &&
              event['flags'] & 0xffff0000 == expected_flags[index] && event['keyCode'] == ([0, 3].include?(index) ? 55 : 13)
            if [1, 2].include?(index)
              raise "Wrong key recipient: #{row['trial']}" unless event['window'] == row['targetWindow'] && event['keyWindow'] == row['targetWindow']
            end
          end
        else
          raise "Unrelated failure in focus rejection case: #{row['trial']}" unless %w[focusFailed targetChanged targetUnavailable timedOut].include?(row['outcome'])
          raise "Unexpected event in focus rejection case: #{row['trial']}" unless row.fetch('receipts').empty? && row['posts'] == 0
        end
      end
      data
    end
    raise 'Duplicate trial identities' unless rows.map { |row| row.fetch('trial') }.uniq.length == rows.length
    raise 'Host received input' unless File.zero?(File.join(directory, 'host-receipts.jsonl'))
    ledger = File.readlines(File.join(directory, 'receipts.jsonl')).map { |line| JSON.parse(line) }
    raise 'Receiver event ledger differs from trial receipts' unless ledger == rows.flat_map { |row| row.fetch('receipts') }
    summaries = rows.select { |row| row['phase'] == 'benchmark' }.group_by { |row| [row['version'], row['scenario']] }.map do |(version, scenario), samples|
      warm = samples.reject { |row| row['iteration'] == 0 }
      raise 'Benchmark must contain 20 warm samples and two excluded first iterations per path' unless samples.length == 22 && warm.length == 20
      { 'version' => version, 'scenario' => scenario,
        'dispatch' => statistics(warm.map { |row| row.fetch('elapsedMS') }),
        'firstKeyReceipt' => statistics(warm.map { |row| row.fetch('firstKeyReceiptMS') }),
        'firstIterationSamples' => samples.select { |row| row['iteration'] == 0 }.map { |row| row.slice('trial', 'elapsedMS', 'firstKeyReceiptMS') },
        'allDispatch' => statistics(samples.map { |row| row.fetch('elapsedMS') }) }
    end
    comparisons = BENCHMARK.map do |scenario|
      baseline = summaries.find { |row| row['version'] == 'baseline' && row['scenario'] == scenario }.fetch('dispatch')
      candidate = summaries.find { |row| row['version'] == 'candidate' && row['scenario'] == scenario }.fetch('dispatch')
      stats = %w[medianMS p95MS].to_h do |stat|
        delta = candidate.fetch(stat) - baseline.fetch(stat)
        threshold = [2.0, baseline.fetch(stat) * 0.2].max
        [stat, { 'baselineMS' => baseline.fetch(stat), 'candidateMS' => candidate.fetch(stat),
                 'deltaMS' => delta, 'allowedIncreaseMS' => threshold, 'meetsThreshold' => delta <= threshold }]
      end
      { 'scenario' => scenario, 'statistics' => stats, 'meetsThreshold' => stats.values.all? { |stat| stat['meetsThreshold'] } }
    end
    meets_threshold = comparisons.all? { |comparison| comparison['meetsThreshold'] }
    { 'baseline' => baseline_revision, 'mode' => mode, 'order' => 'ABBA', 'trials' => rows.length,
      'meetsThreshold' => meets_threshold, 'needsRepeat' => !meets_threshold,
      'timingScope' => 'Production capture through dispatch; first-key receipt uses monotonic receiver time. Setup and artifact writes are excluded.',
      'interpretation' => 'Twenty warm samples per path exclude the first iteration in each block. The comparison threshold applies to dispatch median and p95. A dispatch increase above max(2 ms, 20% of baseline) requires a fresh benchmark run. A confirmed regression blocks delivery. The report also lists time to first key receipt. PASS covers functional checks and sample completeness.',
      'paths' => summaries, 'comparisons' => comparisons }
  end
end

if $PROGRAM_NAME == __FILE__
  abort 'usage: ruby report.rb OUTPUT_DIRECTORY' unless ARGV.length == 1
  report = FocusAcceptanceReport.build(ARGV.fetch(0))
  File.write(File.join(ARGV.fetch(0), 'performance.json'), JSON.pretty_generate(report) + "\n")
  puts "Validated #{report.fetch('trials')} trials and 20 warm timing samples per benchmark path. meetsThreshold=#{report.fetch('meetsThreshold')} needsRepeat=#{report.fetch('needsRepeat')}"
end
