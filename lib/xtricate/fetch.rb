require "faraday"
require "json"
require "time"

require "set"
require "uri"

require_relative "models"
require_relative "entities"
require_relative "http"
require_relative "pool"

module Xtricate
  # Pulls recent tweets for each followed account from Xquik and normalizes
  # them into Tweet structs. Stateless: a rolling window keyed off each tweet's
  # timestamp, so there's nothing to persist between runs.
  #
  # API: GET https://xquik.com/api/v1/x/users/{username}/tweets
  #   auth header: x-api-key
  #   params: cursor, includeReplies, sinceTime, untilTime, pageSize
  #   docs: https://docs.xquik.com/api-reference/x/user-tweets
  # Billed per tweet returned, so the window goes to the server: only in-window
  # posts are paid for. Optional fields are omitted when X doesn't send them.
  class Fetch
    BASE_URL = "https://xquik.com".freeze
    ENDPOINT = "/api/v1/x/users/%s/tweets".freeze
    MAX_PAGES = 20 # hard safety stop on pagination
    RT_PREFIX = /\ART @([A-Za-z0-9_]{1,15}):\s*/.freeze
    CARD_IMAGE_KEYS = %w[
      photo_image_full_size_large summary_photo_image_large thumbnail_image_large
      photo_image_full_size summary_photo_image thumbnail_image
    ].freeze

    include Http

    attr_reader :failures

    def initialize(api_key:, since:, until_at: nil, max_per_account: 100, reply_handles: [], qps: 4,
                   max_retries: 3, conn: nil, throttle: nil, sleeper: nil, logger: nil)
      @api_key = api_key
      @since = since
      @until_at = until_at
      @max_per_account = max_per_account
      @reply_handles = reply_handles.map { |h| h.to_s.downcase }.to_set
      @max_retries = max_retries
      @logger = logger
      @conn = conn || build_conn
      @throttle = throttle || Throttle.new(qps: qps)
      @sleeper = sleeper || ->(seconds) { sleep(seconds) }
      @threads = [(qps * 2).ceil, 1].max
      @failures = []
      @failures_lock = Mutex.new
    end

    # Returns Array<AccountActivity>, one per handle (empty ones included so
    # the summary can note who was quiet).
    def fetch_all(handles)
      Pool.map(handles, threads: @threads) do |handle|
        AccountActivity.new(handle: handle, tweets: fetch_account(handle), source: :twitter)
      end
    end

    def replies_for?(handle)
      @reply_handles.include?(handle.to_s.downcase)
    end

    # Returns Array<Tweet> for one handle, within the lookback window.
    def fetch_account(handle)
      tweets = []
      cursor = nil
      pages = 0

      loop do
        body = request(handle, cursor)

        Array(body["tweets"]).each do |t|
          tweet = normalize(t, fallback_author: handle)
          next if tweet.nil?
          next if too_new?(tweet)

          if too_old?(tweet)
            # Page 1 leads with the pinned post whatever its age, so an old pin
            # says nothing about what follows it.
            next if t["isPinned"]

            # Otherwise posts come newest-first; stop the whole account here.
            return tweets
          end

          tweets << tweet
          return tweets if tweets.size >= @max_per_account
        end

        # A page can come back empty and still report more; the flag decides.
        cursor = body["next_cursor"]
        pages += 1
        break unless body["has_next_page"] && cursor && !cursor.to_s.empty?
        break if pages >= MAX_PAGES
      end

      tweets
    rescue *Http::RETRYABLE => e
      log "  ! fetch failed for @#{handle}: #{e.message}"
      @failures_lock.synchronize { @failures << handle }
      []
    end

    private

    def too_new?(tweet)
      @until_at && tweet.created_at && tweet.created_at >= @until_at
    end

    def too_old?(tweet)
      tweet.created_at && tweet.created_at < @since
    end

    def build_conn
      Faraday.new(url: BASE_URL) do |f|
        f.headers["x-api-key"] = @api_key
        f.options.timeout = 30
        f.options.open_timeout = 10
        f.adapter Faraday.default_adapter
      end
    end

    def request(handle, cursor)
      with_retries("@#{handle}") do
        params = {
          includeReplies: replies_for?(handle),
          sinceTime: @since.getutc.iso8601,
          pageSize: @max_per_account
        }
        params[:untilTime] = @until_at.getutc.iso8601 if @until_at
        params[:cursor] = cursor if cursor && !cursor.to_s.empty?
        resp = @conn.get(format(ENDPOINT, URI.encode_www_form_component(handle)), params)
        raise_unless_ok(resp)

        JSON.parse(resp.body)
      end
    end

    # Map a raw Xquik tweet object to a Tweet struct, or nil if unusable.
    def normalize(t, fallback_author:)
      return nil unless t.is_a?(Hash)

      # We enable includeReplies to surface self-thread continuations, but we
      # don't want replies to OTHER accounts in the digest — those are
      # half-conversations without parent context. Keep only originals,
      # retweets/quotes, and self-replies.
      reply_target = t["inReplyToUsername"]
      if reply_target && reply_target.to_s.downcase != fallback_author.to_s.downcase
        return nil
      end

      retweeted = t["retweeted_tweet"]
      quoted    = t["quoted_tweet"]

      kind =
        if retweeted || t["isRetweet"] then :retweet
        elsif quoted || t["isQuoteStatus"] then :quote
        else :original
        end

      author = dig_author(t) || fallback_author
      content_src = kind == :retweet ? (retweeted || t) : t
      urls = extract_urls(content_src) + extract_urls(quoted)
      media = extract_media(content_src) + extract_media(quoted)

      quoted_src = retweeted || quoted
      # Second level: the post in quoted_src may itself be a quote tweet (most
      # commonly a retweet of someone quoting a news link). Capture its nested
      # quote so the innermost source isn't lost.
      inner = quoted_src && quoted_src["quoted_tweet"]

      text = clean_text(t["text"].to_s)
      quoted_author = presence(quoted_src && dig_author(quoted_src))
      quoted_text = presence(quoted_src && clean_text(quoted_src["text"].to_s))

      if kind == :retweet && (m = text.match(RT_PREFIX))
        quoted_author ||= m[1]
        quoted_text ||= presence(text.sub(RT_PREFIX, ""))
      end

      media = media.uniq { |mi| mi.thumb || mi.url }
      return nil if quoted_text.nil? && text.empty? && media.empty? && urls.empty?

      link_map = extract_link_map(t, retweeted, quoted, inner)

      Tweet.new(
        id: presence(t["id"]),
        author: author,
        kind: kind,
        text: text,
        created_at: parse_time(t["createdAt"]),
        url: t["url"],
        urls: urls.uniq,
        like_count: int(t["likeCount"]),
        retweet_count: int(t["retweetCount"]),
        reply_count: int(t["replyCount"]),
        quote_count: int(t["quoteCount"]),
        quoted_id: presence(quoted_src && quoted_src["id"]),
        quoted_author: quoted_author,
        quoted_text: quoted_text,
        quoted_inner_author: presence(inner && dig_author(inner)),
        quoted_inner_text: presence(inner && clean_text(inner["text"].to_s)),
        source: :twitter,
        media: media,
        link_map: link_map,
        card: extract_card([t, retweeted, quoted, inner], link_map),
        conversation_id: presence(t["conversationId"]),
        thread_root_id: nil # filled in by ThreadAssembly later
      )
    end

    # Photo + video thumbnails. Xquik's mediaUrl is the image itself for a
    # photo and the preview frame for a video or GIF; its url is only the t.co.
    def extract_media(t)
      return [] unless t.is_a?(Hash)

      Array(t["media"]).filter_map do |m|
        next unless m.is_a?(Hash)

        image = presence(m["mediaUrl"])
        next if image.nil?

        type = case m["type"].to_s
               when "video"        then :video
               when "animated_gif" then :gif
               else :photo
               end
        MediaItem.new(type: type, url: image, thumb: image, alt: presence(m["altText"]))
      end
    end

    def dig_author(t)
      t.dig("author", "username")
    end

    def extract_urls(t)
      return [] unless t.is_a?(Hash)

      url_entities(t).filter_map do |u|
        url = u["expanded_url"] || u["url"]
        url unless tco?(url)
      end
    end

    # A long post's links past the first 280 characters live only on noteTweet.
    def url_entities(t)
      (Array(t.dig("entities", "urls")) + Array(t.dig("noteTweet", "entities", "urls")))
        .select { |u| u.is_a?(Hash) }
    end

    # Twitter's card for the link this tweet shared: real headline, description,
    # and preview image, already scraped by Twitter. The card's own url is the
    # t.co shortlink, so expand it through the tweet's link map to get the
    # article URL the digest clusters on.
    def extract_card(sources, link_map)
      sources.compact.each do |src|
        next unless src.is_a?(Hash)

        card = src["card"]
        next unless card.is_a?(Hash)

        values = card_values(card)
        title = presence(clean_text(values["title"]))
        next if title.nil?

        short = values["card_url"] || card["url"]
        url = presence(link_map[short] || short)
        next if url.nil? || tco?(url)

        return LinkPreview.new(
          url: url,
          title: title,
          description: presence(clean_text(values["description"])),
          image: presence(CARD_IMAGE_KEYS.filter_map { |k| presence(values[k]) }.first),
          site: presence(values["vanity_url"] || values["domain"])
        )
      end
      nil
    end

    # bindingValues is undocumented; live responses key it by name, with text
    # as bare strings and images as {url:, width:, height:}. Flatten to
    # name => string.
    def card_values(card)
      raw = card["bindingValues"]
      return {} unless raw.is_a?(Hash)

      raw.transform_values { |value| value.is_a?(Hash) ? value["url"] : value }
    end

    def extract_link_map(*sources)
      sources.compact.each_with_object({}) do |src, map|
        next unless src.is_a?(Hash)

        links = url_entities(src).map { |u| [u["url"], u["expanded_url"]] }
        media = Array(src["media"]).filter_map { |m| [m["url"], m["expandedUrl"]] if m.is_a?(Hash) }
        (links + media).each do |short, expanded|
          next if short.nil? || expanded.nil? || !short.include?("t.co/")

          map[short] ||= expanded
        end
      end
    end

    # t.co self-links and pic.twitter links aren't "articles"; drop them.
    def tco?(url)
      url.nil? || url.include?("t.co/") || url.include?("pic.twitter.com") ||
        url.include?("twitter.com") || url.include?("x.com/")
    end

    # Twitter's API returns tweet text with HTML entities (&amp;, &lt;, &gt;,
    # and named ones like &rsquo;). Decode them once here so downstream
    # rendering (which re-escapes) doesn't double-encode into &amp;amp;.
    def clean_text(str)
      Entities.decode(str).gsub(/[[:space:]]+/, " ").strip
    end

    def parse_time(val)
      return nil if val.nil? || val.to_s.empty?

      Time.parse(val.to_s)
    rescue ArgumentError
      begin
        # Twitter's classic format, just in case Time.parse is strict.
        Time.strptime(val.to_s, "%a %b %d %H:%M:%S %z %Y")
      rescue ArgumentError
        nil
      end
    end

    def int(val) = val.nil? ? 0 : val.to_i

    def presence(val)
      s = val.to_s
      s.empty? ? nil : s
    end

    def log(msg)
      @logger&.puts(msg)
    end
  end
end
