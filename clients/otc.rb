require 'opentideconstants'

require_relative 'base'
require_relative '../models/station'
require_relative '../models/tide_data'
require_relative '../models/current_data'

module Clients
    # Tides and currents predicted from OpenTideConstants (https://opentideconstants.org), with
    # the opentideconstants gem.  It replaces XTide and TICON for search and new stations; the
    # Harmonics client stays only for old XTide/TICON ids that have no confident OTC match (see
    # data/otc_legacy_map.json and WebCalTides.legacy_otc_id).
    #
    # The release is read in stream mode: only the station index is held in memory, and station
    # records are read from the cached bundle when a query needs them.  The bundle is downloaded
    # once into cache/otc (the Railway volume) and checked against its SHA-256.  If the OTC site
    # is down, the newest cached release is used.  A running process checks for a newer release
    # once a day; the release datestamp is in every cache key (cache_key_component), so station
    # lists and feeds are rebuilt for a new release.
    class Otc < Base
        include TimeWindow

        # The same window as the Harmonics client
        self.window_size = 13.months

        # Bump when the output changes for the same release
        VERSION = 1

        # OTC country codes (ISO 3166-1 alpha-3) to the names search shows as the region
        COUNTRIES = JSON.parse(File.read(File.expand_path('../data/iso3_countries.json', __dir__))).freeze

        URL = "#otc".freeze

        HOME_URL     = "https://opentideconstants.org".freeze
        LICENSE_URL  = "https://creativecommons.org/licenses/by/4.0/".freeze
        CONCEPT_DOI  = "10.5281/zenodo.24665685".freeze
        DOI_URL      = "https://doi.org/#{CONCEPT_DOI}".freeze

        # OTC_DISABLE=1 serves XTide/TICON as before (and the test suite uses it, see spec_helper)
        def self.enabled?
            !ENV['OTC_DISABLE'].to_s.match?(/\A(1|true|yes|on)\z/i)
        end

        def initialize(logger, cache_dir:)
            super(logger)
            @cache_dir = cache_dir
            @open_mutex = Mutex.new
        end

        # The open gem client.  OTC_FILE opens a local bundle; OTC_RELEASE pins a release
        # (default: the latest, checked daily).
        def otc
            return @otc if @otc
            @open_mutex.synchronize do
                @otc ||= begin
                    options = { cache_dir: @cache_dir, mode: :stream, logger: logger, user_agent: "webcaltides",
                                on_network_error: :use_cache }
                    if ENV['OTC_FILE'].present?
                        options[:file] = ENV['OTC_FILE']
                    elsif ENV['OTC_RELEASE'].present?
                        options[:release] = ENV['OTC_RELEASE']
                    else
                        options.merge!(auto_update: true, update_interval: 86_400)
                    end
                    logger.info "opening OpenTideConstants (#{options.except(:logger).inspect})"
                    OpenTideConstants.new(**options).tap do |c|
                        logger.info "OpenTideConstants release #{c.release.datestamp} loaded from #{c.loaded_from}"
                        # Older cached releases are not used again: keep the cache volume small
                        begin
                            c.prune(keep: 2)
                        rescue OpenTideConstants::Error => e
                            logger.warn "OpenTideConstants prune failed: #{e.class} - #{e.message}"
                        end
                    end
                end
            end
        end

        # How long after a failed open the release is not tried again
        RETRY_OPEN_AFTER = 600

        # True when the release is open or opens now.  A failed open is logged and not tried again
        # for RETRY_OPEN_AFTER seconds, so requests don't each wait on the OTC site.
        def available?
            return true if @otc
            return false if @failed_at && Time.now - @failed_at < RETRY_OPEN_AFTER

            otc
            @failed_at = nil
            true
        rescue StandardError => e
            @failed_at = Time.now
            logger.error "!! OpenTideConstants unavailable, serving XTide/TICON: #{e.class} - #{e.message}"
            false
        end

        def datestamp
            otc.release.datestamp
        end

        # Release + client version, for cache names
        def cache_key_component
            "otc#{datestamp}v#{VERSION}"
        end

        def tide_stations
            list_stations(:tide)
        end

        def current_stations
            list_stations(:current)
        end

        # The station with this OTC id (a merged id is followed to the station that holds it now),
        # or nil
        def station(id)
            otc.station(id)
        end

        # Predictions take the station's id, not its Station: a daily update can switch the release
        # between the lookup and the prediction, and a Station belongs to the release it came from
        def tide_data_for(station, around)
            st = require_station(station).station_id
            start_time, end_time = window(around)

            # Heights above the station's chart datum where its constants declare one, else above
            # mean sea level, which the feed says ("MSL" in the notes, after every height)
            notes = nil
            result = begin
                otc.extremes(st, start: start_time, stop: end_time, datum: "chart")
            rescue OpenTideConstants::DatumUnavailableError
                notes = "MSL"
                otc.extremes(st, start: start_time, stop: end_time)
            end

            result.items.map do |e|
                Models::TideData.new(
                    type: e.type == :high ? 'High' : 'Low',
                    units: 'm',
                    prediction: e.height_m.round(3),
                    time: e.time.utc.to_datetime,
                    url: URL,
                    notes: notes
                )
            end
        end

        CURRENT_TYPES = {
            max_flood: 'flood', max_ebb: 'ebb', slack_before_flood: 'slack', slack_before_ebb: 'slack'
        }.freeze

        def current_data_for(station, around)
            st = require_station(station).station_id
            start_time, end_time = window(around)

            otc.current_events(st, start: start_time, stop: end_time, units: "knots").items.filter_map do |e|
                type = CURRENT_TYPES[e.type] or next
                dir  = e.direction_deg&.round
                Models::CurrentData.new(
                    type: type,
                    time: e.time.utc.to_datetime,
                    velocity_major: type == 'slack' ? 0.0 : e.velocity.round(2),
                    mean_flood_dir: type == 'flood' ? dir : nil,
                    mean_ebb_dir: type == 'ebb' ? dir : nil,
                    depth: station.depth,
                    url: URL
                )
            end
        end

        # The attribution text OTC asks for wherever its data is shown (dataset, DOI and the
        # licences of this station's constants)
        def attribution_for(station)
            otc.attribution([require_station(station)])
        end

        private

        def window(around)
            [beginning_of_window(around).utc, end_of_window(around).utc]
        end

        # The OTC id is the bid of a current and the public_id of a tide (for an old XTide/TICON id
        # that maps to OTC, the id is the old one)
        def require_station(station)
            id = station.bid || station.public_id || station.id
            otc.station(id) or raise OpenTideConstants::StationNotFoundError, "no OTC station #{id}"
        end

        # The release's index entries of this kind that have usable constants, read from the
        # station index only.  The gem's discovery (each_station / stations) reads each station's
        # record from the bundle to check eligibility, which took over 20 minutes for the 14k
        # stations here; the index summaries hold what a station list needs.  The rule is the
        # gem's default discovery without its record-only checks: a set with qc_status ok that is
        # not a fallback, or subordinate offsets.  Release's entries are internal, so this falls
        # back to each_station if a gem version lacks them.
        def self.index_entries(otc, kind)
            entries = otc.release.instance_variable_get(:@entries)
            return nil unless entries.is_a?(Array)

            entries.select { |e| e.kind.to_s == kind.to_s && discoverable?(e) }
        end

        def self.discoverable?(entry)
            Array(entry.sets).any? { |cs| cs['qc_status'] == 'ok' && cs['fallback'].nil? } ||
                entry.offsets.is_a?(Hash) || Array(entry.current_offsets).any?
        end

        def list_stations(kind)
            entries = self.class.index_entries(otc, kind) || otc.each_station(kind: kind.to_s).to_a
            stations = []
            entries.each do |st|
                next unless st.lat && st.lon

                stations << Models::Station.new(
                    name: st.name,
                    alternate_names: [],
                    id: st.station_id,
                    public_id: st.station_id,
                    region: COUNTRIES[st.country] || st.country || "Unknown",
                    location: st.name,
                    lat: st.lat,
                    lon: st.lon,
                    url: URL,
                    provider: 'otc',
                    bid: kind == :current ? st.station_id : nil,
                    depth: nil
                )
            end
            logger.info "listed #{stations.size} OTC #{kind} stations from release #{datestamp}"
            stations
        end
    end
end
