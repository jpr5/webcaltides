# frozen_string_literal: true

# The cache volume is finite, and crawlers can request every station's feed.  Once the cache holds
# CACHE_MAX_GB, per-feed cache writes are skipped (the feed is still served) until the monthly
# cleanup frees space.  Station lists are always written, and nothing is ever deleted to make room.
RSpec.describe WebCalTides, 'cache size cap' do
    let(:cache_dir) { Dir.mktmpdir('webcaltides_cap_cache') }
    let(:logger)    { described_class.logger }

    before do
        freeze_time(Time.utc(2025, 6, 15, 12, 0, 0))
        allow(Server.settings).to receive(:cache_dir).and_return(cache_dir)
        described_class.class_variable_set(:@@cache_size, nil)
        allow(logger).to receive(:warn).and_call_original
        stub_const('ENV', ENV.to_h.merge('CACHE_MAX_GB' => (4096.0 / 1024**3).to_s)) # a 4 KB cap
    end

    after do
        described_class.class_variable_set(:@@cache_size, nil)
        FileUtils.rm_rf(cache_dir)
    end

    it 'defaults to 20 GB' do
        stub_const('ENV', ENV.to_h.except('CACHE_MAX_GB'))
        expect(described_class.cache_max_bytes).to eq(20 * 1024**3)
    end

    it 'writes feed data while the cache is under the cap' do
        expect(described_class.cache_write("#{cache_dir}/tides_v2_A_202506.json", 'x' * 1000)).to be(true)
        expect(File.size("#{cache_dir}/tides_v2_A_202506.json")).to eq(1000)
    end

    it 'skips feed writes once the cache reaches the cap, and deletes nothing' do
        File.write("#{cache_dir}/tide_stations_v6_2025Q2.json", 's' * 5000)

        expect(described_class.cache_write("#{cache_dir}/tides_v2_A_202506.json", 'x' * 10)).to be(false)
        expect(Dir.children(cache_dir)).to eq(['tide_stations_v6_2025Q2.json'])
        expect(logger).to have_received(:warn).with(/cache size: .* over the cap .*, not caching new feeds/).once
    end

    it 'counts what it writes between scans, so a burst of writes stops at the cap' do
        results = 6.times.map { |i| described_class.cache_write("#{cache_dir}/tides_v2_#{i}_202506.json", 'x' * 1000) }

        # The check is before each write, so the write that crosses the cap is the last one
        expect(results).to eq([true, true, true, true, true, false])
    end

    it 'still writes station lists when the cache is over the cap' do
        File.write("#{cache_dir}/tides_v2_A_202506.json", 'x' * 5000)
        stations = [Models::Station.new(id: 'T1', name: 'Somewhere', lat: 1.0, lon: 2.0, provider: 'noaa', region: 'X')]

        described_class.cache_tide_stations(at: "#{cache_dir}/tide_stations_test.json", stations: stations)

        expect(File).to exist("#{cache_dir}/tide_stations_test.json")
    end

    it 'scans the cache directory at most once per interval' do
        allow(described_class).to receive(:measure_cache_bytes).and_call_original

        3.times { |i| described_class.cache_write("#{cache_dir}/f#{i}.json", 'x') }
        expect(described_class).to have_received(:measure_cache_bytes).once

        Timecop.travel(Time.current + WebCalTides::CACHE_SIZE_CHECK_INTERVAL + 1)
        described_class.cache_write("#{cache_dir}/f3.json", 'x')
        expect(described_class).to have_received(:measure_cache_bytes).twice
    end

    it 'measures space freed outside the app at the next scan' do
        File.write("#{cache_dir}/tides_v2_A_202506.json", 'x' * 5000)
        expect(described_class.cache_write("#{cache_dir}/b.json", 'x')).to be(false)

        File.unlink("#{cache_dir}/tides_v2_A_202506.json") # e.g. the monthly cleanup
        Timecop.travel(Time.current + WebCalTides::CACHE_SIZE_CHECK_INTERVAL + 1)

        expect(described_class.cache_write("#{cache_dir}/b.json", 'x')).to be(true)
    end
end
