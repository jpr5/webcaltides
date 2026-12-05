# frozen_string_literal: true

# The station lists, the NOAA current region map and the harmonics caches are written on a request
# path too (the first request of a quarter, or after a restart).  A volume that can't take the write
# (full disk, read-only mount) must not fail that request: the list is served from memory and the
# failed write logged.  The cache directory here is read-only, so every write fails for real.
RSpec.describe 'Station list cache write failures' do
    let(:cache_dir) { Dir.mktmpdir('webcaltides_readonly_cache') }
    let(:logger)    { WebCalTides.logger }

    let(:tide_stations) do
        [Models::Station.new(id: 'TIDE_CA1', name: 'San Francisco', lat: 37.8, lon: -122.4, provider: 'noaa', region: 'California')]
    end
    let(:current_stations) do
        [Models::Station.new(id: 'CURR_CA1', bid: 'CURR_CA1_1', name: 'SF Bay Current', lat: 37.9, lon: -122.5, provider: 'noaa', region: 'United States')]
    end

    before do
        allow(Server.settings).to receive(:cache_dir).and_return(cache_dir)
        allow(WebCalTides).to receive(:tide_stations).and_return(tide_stations)
        allow(logger).to receive(:error).and_call_original
        FileUtils.chmod(0o555, cache_dir)
    end

    after do
        FileUtils.chmod(0o755, cache_dir)
        FileUtils.rm_rf(cache_dir)
    end

    it 'cannot write to the cache directory' do
        expect { File.write("#{cache_dir}/probe", 'x') }.to raise_error(SystemCallError)
    end

    it 'builds the NOAA current region map it could not cache' do
        region_map = WebCalTides.send(:build_noaa_current_regions, current_stations)

        expect(region_map).to eq('CURR_CA1' => 'California')
        expect(logger).to have_received(:error).with(/failed to write cache file .*noaa_current_regions_.*\.json: Errno::/)
    end

    %w[tide current].each do |kind|
        context "for the #{kind} station list" do
            around do |example|
                example.run
            ensure
                WebCalTides.instance_variable_set(:"@#{kind}_stations", nil)
                WebCalTides.instance_variable_set(:"@#{kind}_stations_retry_at", nil)
            end

            it 'serves the list it could not cache, fetched once, and tries to cache it again later' do
                WebCalTides.instance_variable_set(:"@#{kind}_stations", nil)
                WebCalTides.instance_variable_set(:"@#{kind}_stations_retry_at", nil)
                stations = kind == 'tide' ? tide_stations : current_stations
                allow(WebCalTides).to receive(:"#{kind}_stations").and_call_original
                allow(WebCalTides).to receive(:"fetch_#{kind}_stations").and_return([stations, true])
                allow(WebCalTides).to receive(:tide_stations).and_return(tide_stations) if kind == 'current' # for the region map

                expect(WebCalTides.send(:"#{kind}_stations")).to eq(stations)
                expect(WebCalTides).to have_received(:"fetch_#{kind}_stations").once
                expect(WebCalTides.instance_variable_get(:"@#{kind}_stations_retry_at")).to be > Time.current.utc
                expect(logger).to have_received(:error).with(/failed to write cache file .*#{kind}_stations_v.*\.json: Errno::/)
                expect(logger).not_to have_received(:error).with(/unreadable/)
                expect(current_stations.first.region).to eq('California') if kind == 'current' # enriched, though not cached
            end
        end
    end

    it 'keeps the retired CHS station list it could not cache, without retrying the fetch' do
        WebCalTides.instance_variable_set(:@retired_tide_stations, nil)
        WebCalTides.instance_variable_set(:@retired_tide_stations_retry_at, nil)
        chs = double('chs client', retired_stations: { 'a' * 24 => 'Retired Station' })
        allow(WebCalTides).to receive(:tide_clients).with(:chs).and_return(chs)

        expect(WebCalTides.retired_tide_stations).to eq('a' * 24 => 'Retired Station')
        expect(WebCalTides.instance_variable_get(:@retired_tide_stations_retry_at)).to be_nil
        expect(logger).to have_received(:error).with(/failed to write cache file .*retired_tide_stations_.*\.json: Errno::/)
    ensure
        WebCalTides.instance_variable_set(:@retired_tide_stations, nil)
        WebCalTides.instance_variable_set(:@retired_tide_stations_file, nil)
        WebCalTides.instance_variable_set(:@retired_tide_stations_retry_at, nil)
    end

    describe Harmonics::Engine do
        let(:engine_logger) { instance_double(Logger, debug: nil, info: nil, warn: nil, error: nil) }
        let(:engine)        { described_class.new(engine_logger, cache_dir) }

        it 'does not raise when the station cache cannot be written' do
            allow(engine).to receive(:stations_cache_file).and_return("#{cache_dir}/xtide_stations_test.json")

            expect { engine.send(:save_stations_to_cache, []) }.not_to raise_error
            expect(engine_logger).to have_received(:error).with(/failed to write cache file .*xtide_stations_test\.json: Errno::/)
        end

        it 'does not raise when a nodal cache cannot be written' do
            file = "#{cache_dir}/nodal_test.json"

            expect { engine.send(:save_nodal_cache, file, { 'M2' => { 'f' => 1.0, 'u' => 0.0, 'V0' => 0.0 } }) }.not_to raise_error
            expect(engine_logger).to have_received(:error).with(/failed to write cache file #{Regexp.escape(file)}: Errno::/)
        end

        it 'still raises an error that is not a filesystem error' do
            FileUtils.chmod(0o755, cache_dir)
            allow(File).to receive(:binwrite).and_raise(NoMethodError, 'bug in the writer')

            expect { engine.send(:save_nodal_cache, "#{cache_dir}/nodal_bug.json", {}) }.to raise_error(NoMethodError, /bug in the writer/)
        end
    end
end
