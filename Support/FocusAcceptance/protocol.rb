require 'json'

module FocusAcceptanceProtocol
  EXECUTABLES = %w[Receiver.app/Contents/MacOS/receiver Host.app/Contents/MacOS/receiver
                   BaselineSender.app/Contents/MacOS/sender CandidateSender.app/Contents/MacOS/sender].freeze

  # Original source ZIPs, independent of subsequent changes to the working tree.
  ARCHIVES = {
    '53' => '343fa2fe6595df7b59583d1dc3c385442d829ed9263f25fa8e014c3347f933d1',
    '56' => '427b4f641d3adc390d56d70a8b52f29f7680f6f000007702b6eb756a3df3a76f',
    '57' => '994a085757a6bfab335ac7849fb33402350b3395c65e42a64d4ef08c21883054',
    '58' => '315505a1745cf205cfa68ac3ef5b31368aeff27e48e54adfa6c528f2cd5a7202'
  }.freeze
  PIPELINE_ARCHIVES = ARCHIVES.values_at('56', '57', '58').freeze
  BASELINES = {
    '31' => '81af6f9677eec061e9a7d8a78a90bdef77f52f2c',
    '33' => 'b0a1bcf82573f899cc0319b45b9bb42e48d6e734',
    '34' => '666ec25f16d6b4a400124ef8f01208ec52e573b3',
    '35' => '92c4188938c35e067eadf870288197380e5b865d',
    '36' => 'e63872f39be9764912864390306ea85ac8a83d11'
  }.merge(ARCHIVES).freeze

  # Trial IDs increase with actual execution order, independent of which version runs first.
  def self.blocks(revision, mode)
    raise 'Unknown benchmark baseline' unless BASELINES.value?(revision)
    raise "Unknown run mode: #{mode}" unless %w[full benchmark benchmark-reverse interactions interactions-reverse].include?(mode)
    interactions = mode.start_with?('interactions')
    raise 'Interaction runs require the pipeline' if interactions && !PIPELINE_ARCHIVES.include?(revision)
    if mode == 'full' && revision != BASELINES.fetch('31') && !ARCHIVES.value?(revision)
      raise 'The full functional matrix requires build 31 or a frozen archive. Use benchmark or benchmark-reverse.'
    end
    plan = mode == 'full' ? [['baseline', 1, 3, 'matrix', 'baseline'], ['candidate', 100, 3, 'matrix', 'candidate']] : []
    order = mode.end_with?('-reverse') ? %w[b1 a1 a2 b2] : %w[a1 b1 b2 a2]
    phase = interactions ? 'interactions' : 'benchmark'
    order.each_with_index do |name, index|
      variant = name.start_with?('a') ? 'baseline' : 'candidate'
      plan << [variant, (index + 1) * 1000, 11, phase, "#{phase}-#{name}"]
    end
    plan
  end
end

if $PROGRAM_NAME == __FILE__
  abort 'usage: ruby protocol.rb INPUT_MANIFEST MODE' unless ARGV.length == 2
  revision = JSON.parse(File.read(ARGV.fetch(0))).fetch('baseline')
  FocusAcceptanceProtocol.blocks(revision, ARGV.fetch(1)).each { |block| puts block.join(' ') }
end
