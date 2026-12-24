require 'mechanize'

module Clients

    class Base

        attr_accessor :logger

        def initialize(logger)
            @logger = logger
        end

        MAX_RETRIES = 5

        # Station list fetches (list: true) give up sooner: requests can be waiting for the list, and
        # WebCalTides leaves a failed provider out and tries it again later.  A server that doesn't
        # answer costs about 12 s, one that accepts and then says nothing about 32 s.
        LIST_MAX_RETRIES  = 1
        LIST_OPEN_TIMEOUT = 5  # seconds
        LIST_READ_TIMEOUT = 15 # seconds

        def new_agent(list: false)
            agent = Mechanize.new
            if list
                agent.open_timeout = LIST_OPEN_TIMEOUT
                agent.read_timeout = LIST_READ_TIMEOUT
                agent.agent.http.max_retries = 0 # Net::HTTP would repeat a timed out GET by itself
            end
            agent
        end

        def get_url(url, list: false)
            agent       = new_agent(list: list)
            max_retries = list ? LIST_MAX_RETRIES : MAX_RETRIES
            json        = nil
            retries     = 0

            begin
                json = agent.get(url).body
                logger.debug "json.length = #{json.length}"
            rescue Mechanize::ResponseCodeError => e
                # Retry on gateway errors with exponential backoff
                if (e.response_code == "502" || e.response_code == "504") && retries < max_retries
                    retries += 1
                    delay = rand(0.5..(2.0 ** retries))
                    logger.warn "#{e.response_code} from #{url.split('?').first}, retry #{retries}/#{max_retries} in #{delay.round(1)}s"
                    sleep delay
                    retry
                end

                logger.error "GET failed after #{retries} retries: #{e.detailed_message}"
                raise e
            rescue Net::OpenTimeout, Net::ReadTimeout => e
                # Retry on network timeouts
                if retries < max_retries
                    retries += 1
                    delay = rand(0.5..(2.0 ** retries))
                    logger.warn "timeout for #{url.split('?').first}, retry #{retries}/#{max_retries} in #{delay.round(1)}s"
                    sleep delay
                    retry
                end

                logger.error "timeout after #{retries} retries: #{e.message}"
                raise e
            end

            return json
        end

    end

    module TimeWindow

        # around: base date, with a sliding window around the date -- PRIOR_MONTHS months before,
        # and current month + window_size - (PRIOR_MONTHS + 1.month) after.
        #
        # More processing per year, but this at least solves the EOY data starvation problem, data
        # is cached to disk and the 12x processing (monthly vs. yearly) is still super cheap. 🤷‍♂️

        def self.included(klass)
            klass.class_eval do
                cattr_accessor :window_size
                self.window_size = 12.months # default
            end
        end

        # Always do 1 month prior - so beginning of range is this month + last month.
        PRIOR_MONTHS = 1.month

        def beginning_of_window(around)
            return around.utc.beginning_of_month - PRIOR_MONTHS
        end

        def end_of_window(around)
            # subtract prior + current month
            return around.utc.end_of_month + self.window_size - (PRIOR_MONTHS + 1.month)
        end

    end

end
