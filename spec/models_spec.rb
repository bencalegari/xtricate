require "xtricate/models"

RSpec.describe Xtricate do
  around do |example|
    original = ENV["XTRICATE_TWITTER_VIEWER"]
    example.run
    ENV["XTRICATE_TWITTER_VIEWER"] = original
  end

  def tweet(**attrs) = Xtricate::Tweet.new(source: :twitter, **attrs)

  describe ".viewer_base" do
    it "defaults to xcopy.uk" do
      ENV.delete("XTRICATE_TWITTER_VIEWER")

      expect(described_class.viewer_base).to eq("https://xcopy.uk")
    end

    it "treats a blank override as unset, since an empty .env line or unset GitHub var arrives as \"\"" do
      ENV["XTRICATE_TWITTER_VIEWER"] = " "

      expect(described_class.post_url("alice", "5")).to eq("https://xcopy.uk/alice/status/5")
    end

    it "takes an override so a takedown is a config change, not a code change" do
      ENV["XTRICATE_TWITTER_VIEWER"] = "https://example.test"

      expect(described_class.post_url("alice", "5")).to eq("https://example.test/alice/status/5")
    end

    it "strips a trailing slash off the override rather than doubling it" do
      ENV["XTRICATE_TWITTER_VIEWER"] = "https://example.test/"

      expect(described_class.post_url("alice", "5")).to eq("https://example.test/alice/status/5")
    end
  end

  describe ".post_url" do
    it "builds the viewer's /<handle>/status/<id> route" do
      expect(described_class.post_url("alice", "5")).to eq("https://xcopy.uk/alice/status/5")
    end

    it "tolerates a leading @ on the handle" do
      expect(described_class.post_url("@alice", "5")).to eq("https://xcopy.uk/alice/status/5")
    end

    it "is nil without an author, since the viewer route cannot be built from an id alone" do
      expect(described_class.post_url(nil, "5")).to be_nil
      expect(described_class.post_url("", "5")).to be_nil
    end

    it "is nil without an id" do
      expect(described_class.post_url("alice", nil)).to be_nil
      expect(described_class.post_url("alice", "")).to be_nil
    end

    it "is nil for the reserved 'i' handle, which the viewer 404s" do
      expect(described_class.post_url("i", "5")).to be_nil
    end
  end

  describe ".embed_url" do
    it "points at X's own logged-out embed, which takes the bare id" do
      expect(described_class.embed_url("5"))
        .to eq("https://platform.twitter.com/embed/Tweet.html?id=5")
    end

    it "is nil without an id" do
      expect(described_class.embed_url("")).to be_nil
    end
  end

  describe ".status_url" do
    it "builds the canonical x.com permalink" do
      expect(described_class.status_url("alice", "5")).to eq("https://x.com/alice/status/5")
    end

    it "keeps the 'i' handle, which x.com does serve" do
      expect(described_class.status_url("i", "5")).to eq("https://x.com/i/status/5")
    end

    it "is nil without an author or an id" do
      expect(described_class.status_url(nil, "5")).to be_nil
      expect(described_class.status_url("alice", "")).to be_nil
    end
  end

  describe ".viewer_url" do
    it "carries the handle over from an x.com status link" do
      expect(described_class.viewer_url("https://x.com/alice/status/5?s=20"))
        .to eq("https://xcopy.uk/alice/status/5")
    end

    it "carries the handle over from a legacy twitter.com status link" do
      expect(described_class.viewer_url("https://twitter.com/alice/status/5"))
        .to eq("https://xcopy.uk/alice/status/5")
    end

    it "is nil for an /i/status/ link, which has no handle to route with" do
      expect(described_class.viewer_url("https://x.com/i/status/5")).to be_nil
    end

    it "is nil for a non-status URL" do
      expect(described_class.viewer_url("https://example.com/article")).to be_nil
    end
  end

  describe Xtricate::Tweet do
    it "sends a twitter permalink through the viewer" do
      expect(tweet(id: "5", author: "alice").permalink)
        .to eq("https://xcopy.uk/alice/status/5")
    end

    it "falls back to the raw url when the viewer route cannot be built" do
      expect(tweet(id: "", author: "alice", url: "https://x.com/alice/status/5").permalink)
        .to eq("https://x.com/alice/status/5")
    end

    it "sends a quoted permalink through the viewer using the quoted author" do
      expect(tweet(id: "5", author: "alice", quoted_id: "9", quoted_author: "bob").quoted_permalink)
        .to eq("https://xcopy.uk/bob/status/9")
    end

    it "leaves a quoted permalink nil when the quoted author is unknown" do
      expect(tweet(id: "5", author: "alice", quoted_id: "9").quoted_permalink).to be_nil
    end

    it "leaves bluesky permalinks on bsky.app" do
      t = Xtricate::Tweet.new(source: :bluesky, id: "abc", author: "alice.bsky.social")

      expect(t.permalink).to eq("https://bsky.app/profile/alice.bsky.social/post/abc")
    end
  end
end
