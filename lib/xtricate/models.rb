module Xtricate
  DEFAULT_TWITTER_VIEWER = "https://xcopy.uk".freeze
  TWITTER_EMBED = "https://platform.twitter.com/embed/Tweet.html?id=".freeze

  STATUS_URL = %r{(?:twitter|x)\.com/([^/\s]+)/status/(\d+)}.freeze

  def self.viewer_base
    # Blank counts as unset: an empty `.env` line or an unset GitHub var arrives as "".
    base = ENV["XTRICATE_TWITTER_VIEWER"].to_s.strip
    (base.empty? ? DEFAULT_TWITTER_VIEWER : base).chomp("/")
  end

  def self.post_url(author, id)
    handle = normalize_handle(author)
    return nil if id.to_s.empty? || handle.nil? || handle == "i"

    "#{viewer_base}/#{handle}/status/#{id}"
  end

  def self.embed_url(id)
    id.to_s.empty? ? nil : "#{TWITTER_EMBED}#{id}"
  end

  def self.status_url(author, id)
    handle = normalize_handle(author)
    return nil if id.to_s.empty? || handle.nil?

    "https://x.com/#{handle}/status/#{id}"
  end

  def self.viewer_url(url)
    m = STATUS_URL.match(url.to_s)
    m && post_url(m[1], m[2])
  end

  def self.normalize_handle(author)
    handle = author.to_s.delete_prefix("@")
    handle.empty? ? nil : handle
  end

  # A media attachment on a tweet/post: photo, video preview, or animated gif.
  # `thumb` is the small preview URL (used in the digest); `url` is the
  # full-size click-through (for the future "open in browser" path).
  MediaItem = Struct.new(:type, :url, :thumb, :alt, keyword_init: true)

  # Twitter's own scrape of a shared link, handed to us with the tweet. Paywalled
  # outlets that 401 our scraper still serve Twitter, so this is often the only
  # place the real headline exists. `url` is the expanded article URL.
  LinkPreview = Struct.new(:url, :title, :description, :image, :site, keyword_init: true)

  # A single post from a followed account, normalized from Xquik OR
  # Bluesky's getAuthorFeed. `source` distinguishes them so the renderer can
  # build the right permalinks and badges. The shared model lets the rest of
  # the pipeline (clustering, themes, articles) treat both identically.
  #
  # For :retweet  -> quoted/* holds the original author + text we're amplifying.
  # For :quote    -> text is the author's commentary; quoted/* holds the quoted post.
  #
  # quoted_inner_* is the second level: when the post in quoted/* is itself a
  # quote tweet (e.g. a retweet of someone quoting a news link), this holds the
  # post THAT post quotes, so the digest can show the whole chain rather than
  # dropping the innermost source. nil when there's no nested quote.
  #
  # Thread fields (for self-threads only):
  #   conversation_id    — id of the root post in a multi-post conversation
  #   thread_root_id     — id of the first post in this author's self-thread
  #                        (== id when this post IS the head)
  #   thread_position    — 0-based index in the thread (head = 0)
  #   thread_continuations — for the head only: ordered Tweet objects for
  #                          positions 1..N, attached during assembly so the
  #                          renderer can show the whole thread as one card.
  Tweet = Struct.new(
    :id, :author, :kind, :text, :created_at, :url, :urls,
    :like_count, :retweet_count, :reply_count, :quote_count,
    :quoted_id, :quoted_author, :quoted_text,
    :quoted_inner_author, :quoted_inner_text,
    :source, :media, :link_map, :card,
    :conversation_id, :thread_root_id, :thread_position, :thread_continuations,
    keyword_init: true
  ) do
    def retweet? = kind == :retweet
    def quote?   = kind == :quote
    def thread_head? = thread_root_id && thread_root_id == id
    def thread_member? = thread_root_id && thread_root_id != id

    def engagement
      (like_count.to_i) + (retweet_count.to_i * 2) + (quote_count.to_i * 2)
    end

    def amplified_text
      quoted_text.to_s.empty? ? text : quoted_text
    end

    # Permalink to this post.
    def permalink
      case source
      when :bluesky
        url || (!id.to_s.empty? && author ? "https://bsky.app/profile/#{author}/post/#{id}" : nil)
      else
        Xtricate.post_url(author, id) || url
      end
    end

    def quoted_permalink
      return nil if quoted_id.to_s.empty?

      case source
      when :bluesky
        quoted_author ? "https://bsky.app/profile/#{quoted_author}/post/#{quoted_id}" : nil
      else Xtricate.post_url(quoted_author, quoted_id)
      end
    end

    # Profile URL for the author of this post.
    def author_profile_url
      return nil if author.nil? || author.empty?

      case source
      when :bluesky then "https://bsky.app/profile/#{author}"
      else "https://x.com/#{author}"
      end
    end

    def quoted_profile_url
      return nil if quoted_author.nil? || quoted_author.empty?

      case source
      when :bluesky then "https://bsky.app/profile/#{quoted_author}"
      else "https://x.com/#{quoted_author}"
      end
    end
  end

  AccountActivity = Struct.new(:handle, :tweets, :source, keyword_init: true) do
    def empty? = tweets.nil? || tweets.empty?
  end

  ArticleCluster = Struct.new(:url, :mentions, keyword_init: true) do
    def total_engagement = mentions.sum(&:engagement)
    def sharers = mentions.map(&:author).uniq
  end
end
