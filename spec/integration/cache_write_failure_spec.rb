# frozen_string_literal: true

# A cache volume that can't take a write (full disk, read-only mount) must not fail the request:
# the feed is built, served, and the failed write logged.  The cache directory here is read-only,
# so every write fails for real (EACCES), as ENOSPC did in production.
RSpec.describe 'Cache write failures', type: :request do
    include Rack::Test::Methods

    def app
        Server
    end

    let(:cache_dir) { Dir.mktmpdir('webcaltides_readonly_cache') }
    let(:now)       { Time.utc(2025, 6, 15, 12, 0, 0) }

    let(:tide_station)    { build_station(id: 'NOAA123', provider: 'noaa') }
    let(:current_station) { build_station(id: 'CURR456', bid: 'CURR456_1', provider: 'noaa') }

    let(:tide_data) do
        [build_tide_data(type: 'High', prediction: 5.5, time: DateTime.new(2025, 6, 15, 18, 0, 0)),
         build_tide_data(type: 'Low', prediction: 0.5, time: DateTime.new(2025, 6, 16, 0, 15, 0))]
    end

    let(:current_data) do
        [build_current_data(type: 'flood', velocity_major: 2.5, time: DateTime.new(2025, 6, 15, 18, 0, 0)),
         build_current_data(type: 'ebb', velocity_major: -1.5, time: DateTime.new(2025, 6, 16, 0, 15, 0))]
    end

    let(:tide_client)    { double('tide client', tide_data_for: tide_data) }
    let(:current_client) { double('current client', current_data_for: current_data) }

    before do
        freeze_time(now)

        allow(Server.settings).to receive(:cache_dir).and_return(cache_dir)
        allow(WebCalTides).to receive(:station_ids).and_return(%w[NOAA123 CURR456_1])
        allow(WebCalTides).to receive(:tide_station_for).and_return(tide_station)
        allow(WebCalTides).to receive(:current_station_for).and_return(current_station)
        allow(WebCalTides).to receive(:tide_clients).and_return(tide_client)
        allow(WebCalTides).to receive(:current_clients).and_return(current_client)
        allow(WebCalTides).to receive(:solar_calendar_for)
        allow(WebCalTides).to receive(:cleanup_if_month_changed)

        FileUtils.chmod(0o555, cache_dir)
        allow(WebCalTides.logger).to receive(:error).and_call_original
    end

    after do
        FileUtils.chmod(0o755, cache_dir)
        FileUtils.rm_rf(cache_dir)
    end

    it 'cannot write to the cache directory' do
        expect { File.write("#{cache_dir}/probe", "x") }.to raise_error(SystemCallError)
    end

    it 'serves a tide feed whose data and calendar could not be cached' do
        get '/tides/NOAA123.ics'

        expect(last_response.status).to eq(200)
        expect(last_response.content_type).to include('text/calendar')
        expect(last_response.body.scan('BEGIN:VEVENT').length).to eq(2)
        expect(WebCalTides.logger).to have_received(:error).with(/failed to write cache file .*tides_v\d+_NOAA123_202506\.json: Errno::/)
        expect(WebCalTides.logger).to have_received(:error).with(/failed to write cache file .*tides_v\d+_NOAA123_202506_.*\.ics: Errno::/)
        expect(Dir.children(cache_dir)).to be_empty
    end

    it 'serves a current feed whose data and calendar could not be cached' do
        get '/currents/CURR456_1.ics'

        expect(last_response.status).to eq(200)
        expect(last_response.content_type).to include('text/calendar')
        expect(last_response.body.scan('BEGIN:VEVENT').length).to eq(2)
        expect(WebCalTides.logger).to have_received(:error).with(/failed to write cache file .*currents_v\d+_CURR456_1_202506\.json: Errno::/)
        expect(WebCalTides.logger).to have_received(:error).with(/failed to write cache file .*currents_v\d+_CURR456_1_202506_.*\.ics: Errno::/)
        expect(Dir.children(cache_dir)).to be_empty
    end

    it 'returns uncached data in the same form as data read back from the cache' do
        uncached = WebCalTides.tide_data_for(tide_station, around: now)

        FileUtils.chmod(0o755, cache_dir)
        cached = WebCalTides.tide_data_for(tide_station, around: now) # writes, then reads back

        expect(uncached).to eq(cached)
        expect(uncached.first.time).to be_a(DateTime)
    end

    it 'returns uncached current data in the same form as data read back from the cache' do
        uncached = WebCalTides.current_data_for(current_station, around: now)

        FileUtils.chmod(0o755, cache_dir)
        cached = WebCalTides.current_data_for(current_station, around: now)

        expect(uncached).to eq(cached)
    end

    it 'raises a cache write error that is not a filesystem error' do
        FileUtils.chmod(0o755, cache_dir)
        allow(File).to receive(:binwrite).and_raise(NoMethodError, 'bug in the writer')

        expect { WebCalTides.cache_write("#{cache_dir}/bug.json", '{}') }.to raise_error(NoMethodError, /bug in the writer/)
        expect(WebCalTides.logger).not_to have_received(:error)
    end

    it 'returns lunar phases it could not cache' do
        year = Time.utc(2099, 1, 1)
        phases = [{ 'datetime' => '2099-01-05T12:00:00+00:00', 'type' => 'full_moon' }]
        allow(WebCalTides).to receive(:lunar_client).and_return(double('lunar client', phases_for_year: phases))

        result = WebCalTides.lunar_phases(year, year + 10 * 86_400)

        expect(result.map { |p| p[:type] }).to eq([:full_moon])
        expect(WebCalTides.logger).to have_received(:error).with(/failed to write cache file .*lunar_phases_2099\.json: Errno::/)
    ensure
        WebCalTides.class_variable_get(:@@lunar_phases)&.delete(2099)
    end
end
