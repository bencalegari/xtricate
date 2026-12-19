require "faraday"
require "json"
require "time"

require "set"

require_relative "models"
require_relative "entities"
require_relative "http"
require_relative "pool"

module Xtricate
  # Pulls recent tweets for each followed account from the selected reader and
  # normalizes them into Tweet structs. Stateless: a rolling window keyed off
  # each tweet's timestamp, so there's nothing to persist between runs.
  #
  # API: GET /twitter/user/last_tweets
  #   auth header: x-api-key
  #   params: userName, cursor
  # Response is parsed defensively (field names vary), degrading gracefully.
  class Fetch
    ORIGINS = { twitterapi: "https://api.twitterapi.io", blipbird: "https://api.blipbird.com" }.freeze
    ENDPOINT = "/twitter/user/last_tweets".freeze
    RT_PREFIX = /\ART @([A-Za-z0-9_]{1,15}):\s*/.freeze
    CARD_IMAGE_KEYS = %w[
      photo_image_full_size_large summary_photo_image_large thumbnail_image_large
      photo_image_full_size summary_photo_image thumbnail_image
    ].freeze

    include Http

    attr_reader :failures

    def initialize(api_key:, since:, until_at: nil, max_per_account: 100, reply_handles: [], qps: 4,
                   reader: :twitterapi, max_retries: 3, conn: nil, throttle: nil, sleeper: nil, logger: nil)
      @api_key = api_key
      @since = since
      @until_at = until_at
      @max_per_account = max_per_account
      @reply_handles = reply_handles.map { |h| h.to_s.downcase }.to_set
      @max_retries = max_retries
      @logger = logger
      @conn = conn || build_conn(reader)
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
        raw = extract_tweets(body)
        break if raw.empty?

        raw.each do |t|
          tweet = normalize(t, fallback_author: handle)
          next if tweet.nil?
          # Tweets come newest-first; stop the whole account once we cross the cutoff.
          return tweets if tweet.created_at && tweet.created_at < @since
          next if too_new?(tweet)

          tweets << tweet
          return tweets if tweets.size >= @max_per_account
        end

        cursor = body["next_cursor"] || body.dig("data", "next_cursor")
        has_next = body["has_next_page"] || body.dig("data", "has_next_page")
        pages += 1
        break unless has_next && cursor && !cursor.to_s.empty?
        break if pages >= 20 # hard safety stop on pagination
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

    def build_conn(reader)
      Faraday.new(url: ORIGINS.fetch(reader)) do |f|
        f.headers["x-api-key"] = @api_key
        f.options.timeout = 30
        f.options.open_timeout = 10
        f.adapter Faraday.default_adapter
      end
    end

    def request(handle, cursor)
      with_retries("@#{handle}") do
        params = { userName: handle, includeReplies: replies_for?(handle) }
        params[:cursor] = cursor if cursor && !cursor.to_s.empty?
        resp = @conn.get(ENDPOINT, params)
        raise_unless_ok(resp)

        body = JSON.parse(resp.body)
        raise Http::Error.new(status: resp.status, body: "timeline lookup failed") if body["status"] == "error"

        body
      end
    end

    def extract_tweets(body)
      tweets =
        body.dig("data", "tweets") ||
        body["tweets"] ||
        (body["data"].is_a?(Array) ? body["data"] : nil)
      Array(tweets)
    end

    # Map a raw twitterapi.io tweet object to a Tweet struct, or nil if unusable.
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

      retweeted = t["retweeted_tweet"] || t["retweet"]
      quoted    = t["quoted_tweet"] || t["quote"]

      kind =
        if retweeted then :retweet
        elsif quoted || t["isQuote"] then :quote
        else :original
        end

      author = dig_author(t) || fallback_author
      content_src = kind == :retweet ? (retweeted || t) : t
      urls = extract_urls(content_src) + extract_urls(quoted)
      media = extract_media(content_src) + extract_media(quoted)

      # twitterapi.io exposes the conversation id as `conversationId` (or rarely
      # `conversation_id_str`). When present, this lets us detect self-threads.
      conv_id = t["conversationId"] || t["conversation_id"] || t["conversation_id_str"]
      in_reply_to = t["inReplyToId"] || t["in_reply_to_status_id_str"] || t["in_reply_to_status_id"]

      quoted_src = retweeted || quoted
      # Second level: the post in quoted_src may itself be a quote tweet (most
      # commonly a retweet of someone quoting a news link). Capture its nested
      # quote so the innermost source isn't lost.
      inner = quoted_src && (quoted_src["quoted_tweet"] || quoted_src["quote"])

      text = clean_text(t["text"] || t["full_text"] || "")
      quoted_author = presence(quoted_src && dig_author(quoted_src))
      quoted_text = presence(quoted_src && clean_text(quoted_src["text"] || quoted_src["full_text"] || ""))

      if kind == :retweet && (m = text.match(RT_PREFIX))
        quoted_author ||= m[1]
        quoted_text ||= presence(text.sub(RT_PREFIX, ""))
      end

      media = media.uniq { |mi| mi.thumb || mi.url }
      return nil if quoted_text.nil? && text.empty? && media.empty? && urls.empty?

      link_map = extract_link_map(t, retweeted, quoted, inner)

      Tweet.new(
        id: presence(t["id"] || t["tweet_id"] || t["id_str"]),
        author: author,
        kind: kind,
        text: text,
        created_at: parse_time(t["createdAt"] || t["created_at"]),
        url: t["url"] || t["tweet_url"],
        urls: urls.uniq,
        like_count: int(t["likeCount"] || t["favorite_count"] || t["like_count"]),
        retweet_count: int(t["retweetCount"] || t["retweet_count"]),
        reply_count: int(t["replyCount"] || t["reply_count"]),
        quote_count: int(t["quoteCount"] || t["quote_count"]),
        quoted_id: presence(quoted_src && (quoted_src["id"] || quoted_src["tweet_id"] || quoted_src["id_str"])),
        quoted_author: quoted_author,
        quoted_text: quoted_text,
        quoted_inner_author: presence(inner && dig_author(inner)),
        quoted_inner_text: presence(inner && clean_text(inner["text"] || inner["full_text"] || "")),
        source: :twitter,
        media: media,
        link_map: link_map,
        card: extract_card([t, retweeted, quoted, inner], link_map),
        conversation_id: conv_id&.to_s,
        thread_root_id: in_reply_to && conv_id ? nil : nil # filled in by ThreadAssembly later
      )
    end

    # Extract photo + video thumbnails from a tweet/entity object.
    def extract_media(t)
      return [] unless t.is_a?(Hash)

      raw = t.dig("extendedEntities", "media") ||
            t.dig("extended_entities", "media") ||
            t.dig("entities", "media") ||
            t["media"] ||
            []
      Array(raw).filter_map do |m|
        next unless m.is_a?(Hash)

        type = case (m["type"] || m["media_type"]).to_s
               when "photo", "image" then :photo
               when "video"          then :video
               when "animated_gif"   then :gif
               else :photo
               end
        photo_url = m["media_url_https"] || m["media_url"] || m["url"]
        thumb = m["preview_image_url"] || m["preview_url"] || photo_url
        next if photo_url.nil? && thumb.nil?

        MediaItem.new(type: type, url: photo_url || thumb, thumb: thumb || photo_url, alt: m["alt_text"] || m["ext_alt_text"])
      end
    end

    def dig_author(t)
      t.dig("author", "userName") ||
        t.dig("author", "screen_name") ||
        t.dig("user", "screen_name") ||
        t["author_username"] ||
        t["screen_name"]
    end

    def extract_urls(t)
      return [] unless t.is_a?(Hash)

      entries = t.dig("entities", "urls") || t["urls"] || []
      Array(entries).filter_map do |u|
        next u if u.is_a?(String)

        url = u["expanded_url"] || u["unwound_url"] || u["url"] || u["display_url"]
        url unless tco?(url)
      end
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

    # binding_values arrives either as a list of {key:, value:} pairs or as a
    # hash keyed by name, depending on the endpoint. Flatten both to name => string.
    def card_values(card)
      raw = card["binding_values"]
      pairs =
        case raw
        when Array then raw.filter_map { |bv| [bv["key"], bv["value"]] if bv.is_a?(Hash) }
        when Hash  then raw.map { |k, v| [k, v] }
        else []
        end

      pairs.each_with_object({}) do |(key, value), out|
        next unless key && value.is_a?(Hash)

        out[key] = value["string_value"] || value.dig("image_value", "url")
      end
    end

    def extract_link_map(*sources)
      sources.compact.each_with_object({}) do |src, map|
        next unless src.is_a?(Hash)

        entries = Array(src.dig("entities", "urls")) +
                  Array(src.dig("extendedEntities", "media")) +
                  Array(src.dig("extended_entities", "media")) +
                  Array(src.dig("entities", "media"))
        entries.each do |e|
          next unless e.is_a?(Hash)

          short = e["url"]
          expanded = e["expanded_url"] || e["unwound_url"]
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
