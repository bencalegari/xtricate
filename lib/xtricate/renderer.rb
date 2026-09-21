require "erb"
require "cgi"

module Xtricate
  # Wraps the digest data in the HTML email shell. The template renders tweets
  # verbatim from the canonical Tweet objects (no Claude rewriting), with
  # permalinks to view each on Twitter. Article cards show og:image thumbnails
  # and a classification badge (long-form / short-form / news bulletin / other).
  class Renderer
    TEMPLATE = File.expand_path("../../templates/digest.html.erb", __dir__)
    UNITS_TEMPLATE = File.expand_path("../../templates/_units.html.erb", __dir__)

    TYPE_LABELS = {
      "long_form"     => "Long-form",
      "short_form"    => "Short-form",
      "news_bulletin" => "News",
      "other"         => "Other"
    }.freeze

    TYPE_COLORS = {
      "long_form"     => "#7c3aed", # purple — sit down for this
      "short_form"    => "#0ea5e9", # blue — quick read
      "news_bulletin" => "#dc2626", # red — news
      "other"         => "#525252"  # gray — fallback
    }.freeze

    def initialize(template_path: TEMPLATE, units_template_path: UNITS_TEMPLATE, timezone: nil)
      @template = ERB.new(File.read(template_path, encoding: "UTF-8"), trim_mode: "-")
      @units_template = ERB.new(File.read(units_template_path, encoding: "UTF-8"), trim_mode: "-")
      @timezone = timezone
    end

    GMAIL_CLIP_BYTES = 102_400
    PART_BUDGET = 90_000
    SECTIONS = %i[themes articles solo_picks discoveries].freeze

    def render(result)
      @result = result
      minify(@template.result(binding))
    end

    def parts(result, budget: PART_BUDGET)
      shell = encoded_size(render(slice(result, [])))
      groups = [[]]
      running = shell

      units_of(result).each do |unit|
        size = encoded_size(render(slice(result, [unit]))) - shell
        if groups.last.any? && running + size > budget
          groups << []
          running = shell
        end
        groups.last << unit
        running += size
      end

      filled = groups.reject(&:empty?)
      return [render(slice(result, []))] if filled.empty?

      filled.map { |group| render(slice(result, group)) }
    end

    def encoded_size(html)
      [html].pack("M").bytesize
    end

    def render_units(tweets, show_days: true)
      @units_template.result(binding)
    end

    def subject(result)
      "Your Twitter digest — #{result.period_label}"
    end

    INLINE_TAG = /(?:a|span|b|strong|em|i|small|code|u|img|br)/.freeze

    def minify(html)
      html
        .gsub(/^[ \t]+(?=<)/, "")
        .gsub(%r{(</#{INLINE_TAG}>|<(?:img|br)\b[^>]*>)\s*\n\s*(?=<#{INLINE_TAG}[\s/>])}) { "#{$1} " }
        .gsub(/>\n\s*</, "><")
        .gsub(/style="([^"]*)"/) { %(style="#{$1.gsub(/\s*;\s*/, ";").gsub(/:\s+/, ":").strip}") }
    end

    def units_of(result)
      SECTIONS.flat_map { |section| Array(result.public_send(section)).map { |item| [section, item] } }
    end

    def slice(result, units)
      chosen = units.group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
      result.dup.tap do |copy|
        SECTIONS.each { |section| copy.public_send(:"#{section}=", chosen[section] || []) }
      end
    end

    # --- Template helpers below (invoked via ERB binding). ---

    def h(str)
      CGI.escapeHTML(str.to_s)
    end

    # Escape tweet text, then turn bare URLs into <a> tags. URLs are matched
    # *after* HTML escaping, so safety is preserved.
    def render_tweet_text(text, tweet = nil)
      escaped = h(text)
      escaped.gsub(%r{(https?://[^\s<]+)}) do |u|
        # Trim trailing punctuation that's likely sentence-final.
        trailing = ""
        clean = u.dup
        while clean =~ /[)\].,!?;:]\z/
          trailing = clean[-1] + trailing
          clean = clean[0..-2]
        end
        %(<a href="#{link_href(clean, tweet)}" style="color:#1d4ed8; text-decoration:none;">#{clean}</a>#{trailing})
      end
    end

    def link_href(url, tweet)
      expanded = tweet&.link_map&.[](url)
      Xtricate.viewer_url(expanded || url) || url
    end

    def author_link(handle)
      handle_link(handle, :twitter)
    end

    def handle_link(handle, source)
      return "" if handle.nil? || handle.empty?

      base = source == :bluesky ? "https://bsky.app/profile/" : "https://x.com/"
      %(<a href="#{base}#{h(handle)}" style="color:#1d4ed8; text-decoration:none; font-weight:600;">@#{h(handle)}</a>)
    end

    def type_label(type) = TYPE_LABELS.fetch(type, "Other")
    def type_color(type) = TYPE_COLORS.fetch(type, TYPE_COLORS["other"])

    # "View on Twitter" or "View on Bluesky" depending on a tweet's source.
    def view_label(tweet)
      tweet&.source == :bluesky ? "View on Bluesky" : "View on Twitter"
    end

    def view_links(tweet, prefer_quoted: false)
      return "" if tweet.nil?

      anchors =
        if tweet.source == :bluesky
          link = (prefer_quoted && tweet.quoted_permalink) || tweet.permalink
          [[link, view_label(tweet)]]
        else
          author, id = link_target(tweet, prefer_quoted)
          [
            [Xtricate.post_url(author, id) || tweet.url, view_label(tweet)],
            [Xtricate.embed_url(id), "Embed"],
            [Xtricate.status_url(author, id) || tweet.url, "Original"]
          ]
        end

      anchors = anchors.reject { |href, _| href.nil? || href.to_s.empty? }.uniq(&:first)
      return "" if anchors.empty?

      anchors.map { |href, label| view_anchor(href, label) }.join(" &middot; ") + " &rarr;"
    end

    def link_target(tweet, prefer_quoted)
      if prefer_quoted && !tweet.quoted_id.to_s.empty?
        [tweet.quoted_author, tweet.quoted_id]
      else
        [tweet.author, tweet.id]
      end
    end

    def view_anchor(href, label)
      %(<a href="#{h(href)}" style="color:#6b7280; text-decoration:none;">#{label}</a>)
    end

    # Inline media thumbnails for tweet/post cards. Up to 4 per card, capped to
    # keep the email tight. Returns "" if there's no media.
    def render_media(items, tweet = nil)
      return "" if items.nil? || items.empty?

      thumbs = items.first(4)
      cell_w = thumbs.size == 1 ? 360 : (thumbs.size == 2 ? 180 : 120)
      cell_h = thumbs.size == 1 ? 200 : (thumbs.size == 2 ? 180 : 120)

      cells = thumbs.map do |m|
        src = m.thumb || m.url
        next if src.nil? || src.empty?

        # Video indicator: small inline badge below the thumb instead of a
        # CSS-positioned overlay (negative-margin overlays break in most email
        # clients and leave a cell-height-tall gap below the image).
        badge = m.type == :video ? %(<div style="font-size:11px; color:#6b7280; margin-top:2px;">&#9658; Video</div>) : ""
        img = %(<img src="#{h(src)}" alt="#{h(m.alt || '')}" width="#{cell_w}" height="#{cell_h}" style="display:block; border-radius:8px; width:#{cell_w}px; height:#{cell_h}px; object-fit:cover; background:#f4f5f7;">)
        href = media_href(m, tweet)
        linked = href ? %(<a href="#{h(href)}" target="_blank" style="text-decoration:none;">#{img}</a>) : img
        %(<td valign="top" style="padding:2px;">#{linked}#{badge}</td>)
      end.compact.join

      return "" if cells.empty?

      %(<table role="presentation" cellpadding="0" cellspacing="0" style="margin-top:8px;"><tr>#{cells}</tr></table>)
    end

    def media_href(item, tweet)
      post = tweet && (tweet.retweet? ? (tweet.quoted_permalink || tweet.permalink) : tweet.permalink)
      return post if item.type == :video || item.type == :gif

      full_size_media_url(item.url || item.thumb) || post
    end

    def full_size_media_url(url)
      return nil if url.nil? || url.to_s.empty?
      return url unless url.include?("pbs.twimg.com")

      base, query = url.split("?", 2)
      params = CGI.parse(query.to_s).transform_values(&:first)
      params["name"] = "large"
      "#{base}?#{params.map { |k, v| "#{CGI.escape(k)}=#{CGI.escape(v)}" }.join('&')}"
    end

    # Same idea for Discovery rows.
    def view_source_label(source)
      source == :bluesky ? "Bluesky" : "Twitter"
    end

    # Time-of-day stamp for tweet cards (e.g. "11:45am"). The date is already
    # carried by the day divider above the unit, so we don't repeat it here.
    def format_time(t)
      in_zone(t) { |local| local.strftime("%-l:%M%p").sub("AM", "am").sub("PM", "pm") }
    end

    def format_day(t)
      in_zone(t) { |local| local.strftime("%a, %b %-d") }
    end

    def in_zone(t)
      return nil if t.nil?

      previous = ENV["TZ"]
      ENV["TZ"] = @timezone if @timezone
      yield t.getlocal
    rescue StandardError
      nil
    ensure
      if @timezone
        previous.nil? ? ENV.delete("TZ") : ENV["TZ"] = previous
      end
    end

    # Collapse retweets of the same original tweet into a single render unit, so
    # we don't repeat the original text once per retweeter. When the original
    # tweet itself is also present in the theme (a follow posted it AND another
    # follow retweeted it), the two merge into one unit anchored on the original
    # — the retweeters are listed alongside its author rather than rendered as a
    # second, near-identical block. Quote tweets are never merged (their
    # commentary makes each one unique). Then sort units chronologically (oldest
    # first) so the reader can follow how a story evolved within the theme.
    #
    # Units are keyed by the original tweet's id: a :single original keys on its
    # own id, and a retweet keys on its quoted_id, so the two land in the same
    # slot and collapse together regardless of arrival order.
    #
    # Returns an array of hashes:
    #   { type: :single, tweet: Tweet, retweeters: [handle, ...], at: Time? }
    #   { type: :retweet_group, anchor: Tweet, retweeters: [handle, ...], at: Time? }
    # For :single, `at` is the original's timestamp; for :retweet_group it's the
    # earliest retweet we saw of that original.
    def theme_units(theme)
      units_for(theme.tweets)
    end

    def units_for(tweets)
      units = []
      index_by_key = {}

      Array(tweets).each do |t|
        if t.kind == :retweet
          key = (t.quoted_id || t.id).to_s
          if (i = index_by_key[key])
            unit = units[i]
            unit[:retweeters] << t.author unless unit[:retweeters].include?(t.author)
            # Only nudge `at` earlier for retweet groups; a :single keeps the
            # original's own timestamp (which is what its card displays).
            if unit[:type] == :retweet_group && t.created_at &&
               (unit[:at].nil? || t.created_at < unit[:at])
              unit[:at] = t.created_at
            end
          else
            index_by_key[key] = units.size
            units << { type: :retweet_group, anchor: t, retweeters: [t.author], at: t.created_at }
          end
        else
          key = t.id.to_s
          if (i = index_by_key[key]) && units[i][:type] == :retweet_group
            # We already saw this content via a retweet; now we have the source
            # tweet itself. Promote to a :single anchored on the original,
            # carrying over the retweeters we accumulated.
            old = units[i]
            units[i] = { type: :single, tweet: t, retweeters: old[:retweeters], at: t.created_at }
          elsif !index_by_key.key?(key)
            index_by_key[key] = units.size
            units << { type: :single, tweet: t, retweeters: [], at: t.created_at }
          end
        end
      end

      # Sort chronologically (oldest first). Tweets without a timestamp sink
      # to the end so they don't distort the story.
      units.sort_by { |u| u[:at] || Time.at(2_147_483_647) }
    end
  end
end
