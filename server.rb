##
## Copyright (C) 2026 Jordan Ritter <jpr5@darkridge.com>
##
## WebCal server for Tides, Currents, Sunset and Lunar information.  Meant to
## replace sailwx.info/tides.mobilegeographics.com, which as of 2021 appears no
## longer to work.
##

require 'logger'
$LOG = Logger.new(STDOUT).tap do |log|
    log.formatter = proc { |s, d, _, m| "#{d.strftime("%Y-%m-%d %H:%M:%S")} #{s} #{m}\n" }
end

require_relative 'webcaltides'

class Server < ::Sinatra::Base

    set :app_file,      File.expand_path(__FILE__)
    set :root,          File.expand_path(File.dirname(__FILE__))
    set :cache_dir,     settings.root + '/cache'
    set :public_folder, settings.root + '/public'
    set :views,         settings.root + '/views'
    set :static,        true

    # The cache file for a feed: per month, dataset and engine (harmonics stations), demotion
    # warning (demoted stations), units and solar/lunar options
    def self.ics_cache_file(type:, id:, station:, date:, units:, no_solar:, add_lunar:,
                            warning: WebCalTides.demotion_warning(station))
        stamp   = date.utc.strftime("%Y%m")
        version = type == "currents" ? Models::CurrentData.version : Models::TideData.version
        hkey    = WebCalTides.harmonics_cache_key(station) # "" unless harmonics-served
        # A demoted station's feed carries its warning, so a feed cached without it is not served
        dkey    = WebCalTides.demotion_cache_key(station, warning) # "" unless demoted
        "#{settings.cache_dir}/#{type}_v#{version}_#{id}_#{stamp}#{hkey}#{dkey}_#{units}_#{no_solar ?"0":"1"}_#{add_lunar ?"1":"0"}.ics"
    end

    # Warm caches in background thread to prevent blocking server startup
    # Loads harmonics engine cache, tide stations cache, and current stations cache
    def self.warm_caches
        Thread.new do
            begin
                total_start = Time.now
                $LOG.info "warming caches on bootup"

                # Step 1: Harmonics engine cache (loads XTide + TICON data, deduplicates stations)
                $LOG.info "warming harmonics engine cache"
                start = Time.now
                harmonics = WebCalTides.get_harmonics_client
                harmonics.engine.stations # Force load
                elapsed = (Time.now - start).round(2)
                $LOG.info "harmonics engine cache warmed in #{elapsed}s"

                # Step 1b: OpenTideConstants release (downloaded into cache/otc on first boot)
                if WebCalTides.otc_enabled?
                    $LOG.info "warming OpenTideConstants release"
                    start = Time.now
                    WebCalTides.otc_client.datestamp
                    elapsed = (Time.now - start).round(2)
                    $LOG.info "OpenTideConstants release warmed in #{elapsed}s"
                end

                # Step 2: Tide stations cache (loads NOAA, CHS, merges with harmonics)
                $LOG.info "warming tide stations cache"
                start = Time.now
                WebCalTides.tide_stations # Force load and cache
                elapsed = (Time.now - start).round(2)
                $LOG.info "tide stations cache warmed in #{elapsed}s"

                # Step 3: Current stations cache (loads NOAA currents, merges with harmonics)
                $LOG.info "warming current stations cache"
                start = Time.now
                WebCalTides.current_stations # Force load and cache
                elapsed = (Time.now - start).round(2)
                $LOG.info "current stations cache warmed in #{elapsed}s"

                # A demoted or better station that is not in the lists (e.g. its id changed with the
                # data).  A failure here doesn't stop the cache cleanup below.
                begin
                    WebCalTides.check_demoted_stations
                rescue => e
                    $LOG.error "demoted station check failed: #{e.class} - #{e.message}"
                    $LOG.error e.backtrace.first(5).join("\n") if e.backtrace
                end

                # Step 4: Clean old cache files
                $LOG.info "cleaning old cache files"
                start = Time.now
                WebCalTides.cleanup_old_cache_files
                elapsed = (Time.now - start).round(2)
                $LOG.info "cache cleanup completed in #{elapsed}s"

                total_elapsed = (Time.now - total_start).round(2)
                $LOG.info "all caches warmed in #{total_elapsed}s"
            rescue => e
                $LOG.error "cache warming failed: #{e.class} - #{e.message}"
                $LOG.error e.backtrace.first(5).join("\n") if e.backtrace
            end
        end
    end

    configure do
        enable :show_exceptions
        disable :sessions, :logging

        helpers ::Rack::Utils

        # Configure timezone lookup provider (prefer Google, fallback to Geonames)
        if ENV['GOOGLE_API_KEY']
            $LOG.info "configuring Google Maps Time Zone API for timezone lookups"
            Timezone::Lookup.config(:google) do |c|
                c.api_key = ENV['GOOGLE_API_KEY']
            end
        elsif ENV['GEONAMES_USERNAME']
            $LOG.info "configuring Geonames for timezone lookups (fallback)"
            Timezone::Lookup.config(:geonames) do |c|
                c.username = ENV['GEONAMES_USERNAME'] || ENV['USER']
            end
        else
            $LOG.warn "no timezone API configured (GOOGLE_API_KEY or GEONAMES_USERNAME missing)"
            $LOG.warn "timezone lookups will rely on region metadata and longitude approximation"
        end

        FileUtils.mkdir_p settings.cache_dir

        # Warm caches on bootup in production/staging to prevent 45-60s first request delay
        warm_caches if ENV['RACK_ENV'].to_s.in?(%w[production staging])
    end

    configure :development do
        set :logging, $LOG
        register Sinatra::Reloader
        also_reload File.expand_path("./webcaltides.rb")
        also_reload File.expand_path("./lib/gps.rb")
        also_reload File.expand_path("./lib/harmonics_engine.rb")
        after_reload { $LOG.debug 'reloaded' }
    end

    helpers do
        # Generate static map URL with fallback chain:
        # 1. Google Maps Static API (if GOOGLE_API_KEY is set)
        # 2. Geoapify Static Maps (if GEOAPIFY_API_KEY is set)
        # 3. nil (placeholder icon shown)
        def static_map_url(lat:, lon:, accent_color:)
            if ENV['GOOGLE_API_KEY'].to_s.strip.length > 0
                # Google Maps Static API (preferred)
                styles = [
                    "feature:water|color:#{accent_color}",
                    "feature:landscape|color:0x1e293b",
                    "feature:road|visibility:off",
                    "feature:poi|visibility:off",
                    "feature:transit|visibility:off",
                    "element:labels|visibility:off"
                ].map { |s| "style=#{s}" }.join("&")
                "https://maps.googleapis.com/maps/api/staticmap?center=#{lat},#{lon}&zoom=11&size=200x200&scale=2&maptype=terrain&#{styles}&markers=color:#{accent_color}|#{lat},#{lon}&key=#{ENV['GOOGLE_API_KEY']}"
            elsif ENV['GEOAPIFY_API_KEY'].to_s.strip.length > 0
                # Geoapify fallback (free tier: 3,000 requests/day)
                color = accent_color.sub('0x', '%23')
                "https://maps.geoapify.com/v1/staticmap?style=dark-matter&width=400&height=400&center=lonlat:#{lon},#{lat}&zoom=11&marker=lonlat:#{lon},#{lat};color:#{color};size:large&apiKey=#{ENV['GEOAPIFY_API_KEY']}"
            else
                nil  # No map service configured - will show placeholder
            end
        end

        # Parse an .ics ?date= value: YYYYMMDD only, as a UTC-midnight Time (downstream calls
        # date.utc and the data loaders call around.utc).  Returns nil when malformed or outside
        # [start of the month a year back, end of the month two years ahead] -- the bound keeps
        # arbitrary years from reaching upstream fetches or leaving per-month cache files that
        # cleanup (which only reclaims past 20xx month stamps) never removes.  Shift by years
        # before snapping to the month edge, so a Feb 10 now reaches Feb 29 two years out.
        def ics_date(raw)
            return nil unless raw.is_a?(String) && raw.match?(/\A\d{8}\z/)

            date = Date.strptime(raw, '%Y%m%d').to_time(:utc)
            now  = Time.current.utc

            date if date.between?((now - 1.year).beginning_of_month, (now + 2.years).end_of_month)
        rescue Date::Error
            nil
        end

        # The retired-station feed is the same for every units/solar/lunar/date choice, so it is
        # cached once per station and current month, with its notice spanning that month.
        # The _YYYYMM stamp keeps it in the monthly cleanup.
        def retired_tide_ics(id)
            month      = Time.current.utc
            cached_ics = "#{settings.cache_dir}/tides_retired_#{id}_#{month.strftime("%Y%m")}.ics"

            File.read cached_ics rescue begin
                calendar = WebCalTides.retired_tide_calendar_for(id, month: month) or halt 404
                calendar.publish

                ical = calendar.to_ical
                $LOG.debug "caching to #{cached_ics}"
                WebCalTides.cache_write(cached_ics, ical)
                ical
            end
        end

        # Log at most a short prefix of the raw value: it is caller-controlled and may be a long
        # string or a nested hash/array (date[]=, date[k]=v).
        def reject_ics_date(raw)
            shown = raw.inspect
            shown = "#{shown[0, 64]}... (#{shown.length} chars)" if shown.length > 64
            $LOG.warn "rejecting .ics date #{shown} for #{params[:type]}/#{params[:station]} (not YYYYMMDD or outside the window)"
            content_type :text
            halt 422, "date must be YYYYMMDD, from the start of the month a year ago to the end of the month two years ahead\n"
        end
    end

    ##
    ## URL entry points
    ##

    get "/" do
        erb :index, locals: { searchtext: nil, units: nil }
    end

    # Autocomplete endpoint for station search
    get "/api/stations/autocomplete" do
        query = (params['q'] || '').strip.downcase
        return { results: [] }.to_json if query.length < 2

        # Search both tide and current stations.  The type comes from the list a station is in
        # (a station's depth does not say: an XTide current can have no depth).
        current_ids = WebCalTides.current_stations.map(&:object_id).to_set
        all_stations = WebCalTides.tide_stations + WebCalTides.current_stations

        # Filter and dedupe by name.  Alternate names (e.g. "Tromso" for Tromsø) come after name and
        # region matches, so they only add suggestions and never push one out of the first 10.
        by_name, rest = all_stations.partition { |s| s.name.downcase.include?(query) || s.region&.downcase&.include?(query) }
        by_alternate  = rest.select { |s| Array(s.alternate_names).any? { |n| n&.downcase&.include?(query) } }

        matches = (by_name + by_alternate)
            .uniq { |s| [s.name, s.region] }
            .first(10)
            .map { |s| { name: s.name, region: s.region, type: current_ids.include?(s.object_id) ? 'current' : 'tide' } }

        content_type :json
        { results: matches }.to_json
    end

    # API endpoint to compare predictions between multiple stations
    # GET /api/stations/compare?type=tides&ids[]=noaa:123&ids[]=xtide:456
    # GET /api/stations/compare?type=currents&ids[]=noaa:123&ids[]=xtide:456
    get "/api/stations/compare" do
        content_type :json

        station_type = params['type'] || 'tides'
        return { error: 'Invalid type' }.to_json unless station_type.in?(%w[tides currents])

        station_ids = Array(params['ids'])
        return { error: 'No station IDs provided' }.to_json if station_ids.empty?
        return { error: 'Maximum 5 stations allowed' }.to_json if station_ids.length > 5

        results = station_ids.map do |id|
            station = case station_type
                      when 'tides'    then WebCalTides.tide_station_for(id)
                      when 'currents' then WebCalTides.current_station_for(id)
                      end
            next nil unless station

            events = case station_type
                     when 'tides'    then WebCalTides.next_tide_events(id)
                     when 'currents' then WebCalTides.next_current_events(id)
                     end

            result = {
                id: id,
                name: station.name,
                provider: station.provider,
                events: (events || []).map { |e| e.merge(time: e[:time].iso8601) }
            }
            result[:depth] = station.depth if station.respond_to?(:depth) && station.depth
            result
        end.compact

        return { error: 'No valid stations found' }.to_json if results.empty?

        # Compute per-event deltas relative to first station (primary)
        # Match events by type (High/Low for tides, Flood/Ebb/Slack for currents)
        primary = results.first
        primary_events = primary[:events]

        results[1..].each do |alt|
            alt_events = alt[:events]
            event_deltas = []

            # For each primary event, find matching type in alternative and compute delta
            primary_events.each_with_index do |p_event, idx|
                # Find matching event type in alternative (same index or same type)
                a_event = alt_events[idx] if alt_events[idx] && alt_events[idx][:type] == p_event[:type]
                a_event ||= alt_events.find { |e| e[:type] == p_event[:type] }

                if a_event
                    time_diff = (Time.parse(a_event[:time]) - Time.parse(p_event[:time])).to_i

                    if station_type == 'currents'
                        # Skip velocity comparison for Slack events (no velocity)
                        if p_event[:type] != 'Slack' && p_event[:velocity] && a_event[:velocity]
                            velocity_diff = (a_event[:velocity].to_f - p_event[:velocity].to_f).round(2)
                            event_deltas << {
                                type: p_event[:type],
                                time: WebCalTides.format_time_delta(time_diff),
                                raw_value: velocity_diff,
                                units: 'kn'
                            }
                        else
                            event_deltas << {
                                type: p_event[:type],
                                time: WebCalTides.format_time_delta(time_diff),
                                raw_value: nil,
                                units: nil
                            }
                        end
                    elsif p_event[:height].nil? || a_event[:height].nil? || p_event[:datum] != a_event[:datum]
                        # Some sources publish times only (e.g. many BSH gauges).  There is
                        # nothing to compare, so emit no height delta (nil.to_f would be 0.0 and
                        # show the other side's full height as a fake difference).  Nor between
                        # heights above different datums (Rijkswaterstaat's NAP vs chart datum).
                        event_deltas << {
                            type: p_event[:type],
                            time: WebCalTides.format_time_delta(time_diff),
                            raw_value: nil,
                            units: nil
                        }
                    else
                        # Sources report in their own units (NOAA in feet, TICON in metres), so
                        # bring the alternative into the primary's units before subtracting.
                        units       = p_event[:units] || 'ft'
                        a_height    = WebCalTides.convert_depth_to_correct_units(a_event[:height].to_f, a_event[:units] || 'ft', units)
                        height_diff = (a_height.to_f - p_event[:height].to_f).round(2)
                        event_deltas << {
                            type: p_event[:type],
                            time: WebCalTides.format_time_delta(time_diff),
                            raw_value: height_diff,
                            units: units
                        }
                    end
                end
            end

            alt[:event_deltas] = event_deltas

            # Also compute a summary delta from first comparable events (for dropdown display)
            first_delta = event_deltas.find { |d| d[:raw_value] } || event_deltas.first
            if first_delta
                alt[:delta] = {
                    time: first_delta[:time],
                    raw_value: first_delta[:raw_value],
                    units: first_delta[:units]
                }
            end
        end

        { stations: results }.to_json
    end

    # API endpoint to get next tide/current event for a station
    get "/api/stations/:type/:id/next" do
        content_type :json

        events = case params[:type]
                 when 'tides'    then WebCalTides.next_tide_events(params[:id])
                 when 'currents' then WebCalTides.next_current_events(params[:id])
                 end

        if events.nil?
            $LOG.warn "No station data for #{params[:type]}/#{params[:id]}"
            return { error: 'Station not found' }.to_json
        end

        if events.empty?
            $LOG.debug "No future events for #{params[:type]}/#{params[:id]}"
        end

        # Return ISO 8601 timestamps - client will format based on user's timezone preference
        formatted = events.map do |e|
            e.merge(time: e[:time].iso8601)
        end

        { events: formatted }.to_json
    end

    post "/" do
        radius       = params['within'].to_i
        radius_units = params['units'] == 'metric' ? 'km' : 'mi'
        searchparam  = (params['searchtext'] || '').strip
        searchtext   = searchparam.dup.downcase.tr('“”', '""')
        # ^^^ Depending on your font these quotes may look the same -- but they're not

        return erb :index, locals: { searchtext: nil, units: nil } unless searchtext.length > 0

        # If we see anything like "42.1234, 1234.0132" or "42.1234° N" then treat it like a GPS search
        # Match degree/apostrophe/period symbols followed by digits OR hemisphere indicators
        if searchtext.match(/\d[°'.]\s*[\d\-nsew]/)
            how = "near"

            unless tokens = WebCalTides.parse_gps(searchtext)
                $LOG.warn "unable to parse '#{searchtext}' as GPS"
                return erb :index, locals: { searchtext: nil, units: nil }
            end

            (lat, long) = *tokens
            radius      = 10 # default

            tide_results    = WebCalTides.find_tide_stations_by_gps(lat, long, within:radius, units: radius_units)
            current_results = WebCalTides.find_current_stations_by_gps(lat, long, within:radius, units: radius_units)
        else
            how = "by"

            # Parse search terms.  Matched quotes are taken as-is (still
            # lowercased), while everything else is tokenized via [ ,°'"]+.
            # Strip degree/minute/second symbols and quotes as they're not useful for text search.
            tokens = searchtext.scan(/["]([^"]+)["]/).flatten
            searchtext.gsub!(/["]([^"]+)["]/, '')
            tokens += searchtext.split(/[, °′'″"]+/).reject(&:empty?)

            unless tokens.empty?
                tide_results    = WebCalTides.find_tide_stations(by:tokens, within:radius, units: radius_units)
                current_results = WebCalTides.find_current_stations(by:tokens, within:radius, units: radius_units)
            end
        end

        tide_results    ||= []
        current_results ||= []

        # Group stations by proximity to deduplicate results from different providers
        # Current stations are grouped by location only; depth selection happens in UI
        tide_groups = WebCalTides.group_search_results(tide_results, compute_deltas: false)
        current_groups = WebCalTides.group_search_results(current_results, compute_deltas: false, match_depth: false)

        for_what  = "#{tokens}"
        for_what += " within #{radius}#{radius_units}" if radius

        $LOG.info "search #{how} #{for_what} yields #{tide_groups.count + current_groups.count} grouped results (from #{tide_results.count + current_results.count} raw)"

        # HTML-escape every request-derived string BEFORE it reaches the view.
        # These are the XSS sanitizers for the reflected search input; keep them
        # as explicit named locals (not inline in the erb hash) so the intent is
        # obvious and static analysis can follow the sanitized dataflow.
        safe_tokens      = tokens.map { |token| Rack::Utils.escape_html(token) }
        safe_units       = params['units'] == 'metric' ? 'metric' : 'imperial'
        safe_placeholder = Rack::Utils.escape_html(searchparam.empty? ? 'Station...' : searchparam)

        erb :index, locals: { tide_results: tide_groups, current_results: current_groups,
                              tokens: safe_tokens, how: how, radius: radius,
                              units: safe_units, placeholder: safe_placeholder
                            }
    end

    # For currents, station can be either an ID (we'll use the first bin) or a BID (specific bin)
    get "/:type/:station.ics" do
        type       = params[:type].tap { |type| type.in?(%w[tides currents]) or halt 404 }
        id         = params[:station]
        # A CHS station DFO no longer publishes predictions for is out of the station list, but its
        # subscribers get a feed saying so (see WebCalTides.retired_tide_stations).  Checked first:
        # the station list isn't needed for it, and may still hold it when the CHS listing is degraded.
        retired    = type == "tides" && WebCalTides.retired_tide_station?(id)
        retired or WebCalTides.known_station_id?(id, type) or halt 404
        # ?date=YYYYMMDD, for utility but unsupported in UI.  Absent or empty means now; anything
        # else that is malformed (including whitespace) or out of the window is rejected with 422.
        # The window moves with now, so a subscription URL with a fixed date= starts getting 422.
        date       = params[:date].in?([nil, '']) ? Time.current.utc : ics_date(params[:date]) || reject_ics_date(params[:date])
        units      = params.fetch(:units, 'imperial').tap { |units| units.in?(%w[imperial metric]) or halt 422 }
        no_solar   = params[:solar].in?(%w[0 false]) # on by default
        add_lunar  = params[:lunar].in?(%w[1 true])  # off by default

        if retired
            WebCalTides.cleanup_if_month_changed
            ics = retired_tide_ics(id) # may halt 404, so the content type is set after it
            content_type 'text/calendar', charset: 'utf-8'
            halt ics
        end

        station    = type == "currents" ? WebCalTides.current_station_for(id) : WebCalTides.tide_station_for(id)
        # Once per request, so the cache name and the calendar carry the same warning
        warning    = WebCalTides.demotion_warning(station) # nil unless demoted
        cached_ics = Server.ics_cache_file(type: type, id: id, station: station, date: date, units: units,
                                           no_solar: no_solar, add_lunar: add_lunar, warning: warning)

        # Cleanup old cache files if month has changed (thread-safe)
        WebCalTides.cleanup_if_month_changed

        # NOTE: Changed my mind on retval's.  In the shit-fucked-up case, we end up sending out a
        # full stack trace + 500, so really if we muck something up internally we should let the
        # exception float up.  Then we can assume that if we arrive without a calendar, then it's
        # simply not there -> 404.

        ics = File.read cached_ics rescue begin
            calendar = case type
                       when "tides"    then WebCalTides.tide_calendar_for(id, around: date, units: units) or halt 404
                       when "currents" then WebCalTides.current_calendar_for(id, around: date)            or halt 404
                       else halt 404
                       end

            # Before solar and lunar events, which are not the station's
            WebCalTides.add_demotion_warning(calendar, station, warning)

            # Add solar events if requested
            WebCalTides.solar_calendar_for(calendar, around:date) unless no_solar

            # Add lunar phase events if requested
            WebCalTides.lunar_calendar_for(calendar, around:date) if add_lunar

            calendar.publish

            ical = calendar.to_ical

            # A feed built from a window the source hasn't published in full is not cached for the
            # month (see WebCalTides.cache_tide_data_for)
            if calendar.respond_to?(:partial?) && calendar.partial?
                $LOG.info "not caching #{cached_ics}: partial tide data"
            else
                $LOG.debug "caching to #{cached_ics}"
                WebCalTides.cache_write(cached_ics, ical)
            end

            ical
        end

        $LOG.info "serving demoted station #{id}: #{warning}" if warning

        content_type 'text/calendar', charset: 'utf-8'
        body ics
    end

end
