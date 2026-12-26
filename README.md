# Xtricate

the twitter company makes me not happy-- thats okay, [ill still keep drinking that garbage](https://x.com/realDonaldTrump/status/258262904091058176?lang=en)

## How it works

```
subscribers ──► fetch once (Xquik / Bluesky) ──────────► per-subscriber slice
                                                                │
                                          cluster by article ──► Claude grouping
                                                                │
                              email (Gmail SMTP) ◄── ERB/HTML render (their timezone)
```

Article cards prefer the outlet's own `og:` tags. When a paywall blocks the scraper (WSJ 401s every
user agent), they fall back to the Twitter card metadata that came free with the tweet — real
headline, description, and preview image — and only then to a title derived from the URL slug.

Every account that posted shows up somewhere: if a follow lands in no theme and shares no picked
link, their most-engaged post of the week gets its own slot in an **Everyone else** section.

Gmail clips a message past ~102 KB, and it counts the *encoded* size — quoted-printable adds
roughly 9% in soft line breaks. Rather than drop content to fit, the renderer minifies (the
template's own indentation is ~20% of the raw bytes) and then splits a long week across several
emails, breaking on theme, article, and pick boundaries. Parts after the first reference the
first part's `Message-ID`, so Gmail groups them into one conversation instead of several inbox
entries.

One run serves several subscribers. Handles are fetched **once** across everybody — a follow shared
by three people is billed once — then each subscriber gets their own slice, their own Claude pass,
and their own email. Stateless: each run looks back `lookback_days` using post timestamps, so
there's no database.

## Setup

### 1. Install

```bash
bundle install
cp .env.example .env   # API keys only
```

### 2. Fill in `.env`

`.env` holds shared credentials, nothing personal.

| Var | Where | Notes |
| --- | --- | --- |
| `XQUIK_API_KEY` | dashboard.xquik.com → API Keys | Starts with `xq_`. Add a few $ of credits. Not your Twitter login. |
| `ANTHROPIC_API_KEY` | console.anthropic.com → API Keys | Separate from any Claude subscription; pay-as-you-go. Starts with `sk-ant-`. |
| `GMAIL_ADDRESS` / `GMAIL_APP_PASSWORD` | myaccount.google.com → Security → App passwords | Requires 2-Step Verification on. Only needed for live email, not `--dry-run`. |
| `XTRICATE_TWITTER_VIEWER` | optional | Logged-out viewer for tweet permalinks; must serve `/<handle>/status/<id>`. Defaults to `https://xcopy.uk` (a Nitter fork). Set this if that host disappears — X Corp takes these down periodically (twitterwebviewer.com, nitter.net and xcancel.com went dark in August–September 2026, twitterviewer.net in December). Check [status.d420.net](https://status.d420.net/) for live Nitter instances. In CI, set it as a repo **variable**. Each card also links to X's own embed and the raw x.com URL, so a dead viewer is not a dead digest. |

> If your work Google Workspace blocks app passwords, use a personal Gmail, or
> stick with `--dry-run` until you sort out delivery.

### 3. Your own settings: `subscribers.local.yml`

Gitignored, so it stays out of this public repo. Copy `subscribers.example.yml` and edit:

```yaml
- email: you@example.com
  accounts:
    - paulg
    - karpathy
  bluesky_accounts: []
  timezone: America/Los_Angeles
  lookback_days: 7
```

`accounts` takes a YAML list or a comma/newline string; a leading `@` is fine. `timezone` and
`lookback_days` are optional and fall back to `config.yml`.

## Run it locally

```bash
# 1. Sanity-check fetching against a few accounts (needs only XQUIK_API_KEY)
bin/digest --fetch-only --limit 3

# 2. Generate the digest to a local file and open it — review/tune before any email
#    (needs XQUIK_API_KEY + ANTHROPIC_API_KEY)
bin/digest --dry-run && open digest.html

# 3. The real thing: fetch, summarize, and email
bin/digest
```

Useful flags: `--subscribers FILE` for an alternate list, `--only subscriber-2` (or an email) to run
one person, `--out-dir DIR` for `--dry-run` with several subscribers, `--verbose` to print handles
and addresses (local only — CI logs are public).

### Backfilling a specific date range

By default every run covers the last `lookback_days` up to now. `--since` and `--until` pin the
window instead — useful for rebuilding a week you missed:

```bash
# One specific week (--until is inclusive of that day)
bin/digest --dry-run --since 2026-08-01 --until 2026-08-07

# Everything since a date, up to right now
bin/digest --dry-run --since 2026-08-01

# The lookback_days window ending on a past date
bin/digest --dry-run --until 2026-08-07
```

Bare dates are read in the `timezone` from `config.yml`; a full timestamp (`2026-08-01T09:00:00`) is
used as written. Give only one bound and each subscriber's own `lookback_days` supplies the other.

## Subscribing someone else

Each subscriber keeps their own settings in their own gist, so you never hand-maintain their follow
list and they can change it whenever they like.

**They do this:**

1. Create a **secret gist** at <https://gist.github.com> with one file named `xtricate.yml`:

   ```yaml
   accounts:
     - paulg
     - karpathy
   bluesky_accounts: []
   timezone: America/New_York
   lookback_days: 7
   ```

2. Send you the gist URL.

**You do this:** add a line to the `XTRICATE_SUBSCRIBERS` secret (Repo → **Settings → Secrets and
variables → Actions**), one entry per line:

```
you@example.com|https://gist.github.com/you/6f1c0b9e2d3a4b5c6d7e8f90
friend@example.com|https://gist.github.com/friend/9ab3c2d1e0f9a8b7c6d5e4f3
```

The email lives on your side, never in the gist — so a subscriber editing their own gist can't
point the digest at somebody else's inbox. Removing their line unsubscribes them.

> **A secret gist is unlisted, not private.** GitHub's own docs: "secret gists are not private — if
> you send the URL to a friend, they can see it." The URL is a 32-hex string nobody can guess or
> search for, and the roster of URLs lives in an Actions secret, so subscribers can't see each
> other's. But it is not encryption. Don't put anything in there you'd mind a URL leak exposing.

Runs log by position (`[subscriber-2] sent — 41 post(s), 5 theme(s).`) and never print handles,
emails, or gist URLs, because Actions logs on a public repo are world-readable.

## Tests

```bash
bundle exec rspec
```

Specs live in `spec/` and run offline (no API keys or network). They cover subscriber config
parsing, gist loading, per-subscriber slicing and timezones, and the renderer's unit-grouping logic.

## Schedule it (GitHub Actions)

1. Push this repo to GitHub.
2. Repo → **Settings → Secrets and variables → Actions** → add:
   `XTRICATE_SUBSCRIBERS`, `XQUIK_API_KEY`, `ANTHROPIC_API_KEY`, `GMAIL_ADDRESS`,
   `GMAIL_APP_PASSWORD`. Optionally add an `XTRICATE_TWITTER_VIEWER` variable to swap the
   tweet viewer without a code change.
3. Only `config.yml` is committed; everything personal lives in secrets and gists.
4. The workflow in `.github/workflows/weekly-digest.yml` runs every Monday. Use the
   **Actions** tab → *Weekly Twitter Digest* → **Run workflow** to trigger a test run. That form
   takes optional `since` / `until` dates (`YYYY-MM-DD`); leave them blank for the usual
   `lookback_days` window.

Adjust the day/time by editing the `cron:` line in that workflow. A subscriber whose gist fails to
load is skipped and the run still delivers to everyone else, then exits nonzero so you see the red X.

## Configuration (`config.yml`)

Global knobs, shared by every subscriber.

| Key | Default | Meaning |
| --- | --- | --- |
| `lookback_days` | 7 | Default window; a subscriber may override |
| `model` | `claude-sonnet-4-6` | Claude model used to write the digest |
| `max_tweets_per_account` | 100 | Per-account fetch cap |
| `include_replies` | `false` | Fetch replies too, so self-threads assemble. Costs roughly 30–40% more; a subscriber may override |
| `fetch_qps` | 4 | Sustained requests/second per source. Xquik allows far more; this just keeps runs polite |
| `max_solo_picks` | 25 | Accounts shown in "Everyone else", loudest first; a subscriber may override |
| `max_payload_tweets` | 150 | Posts sent to Claude per run; a subscriber may override |
| `payload_tweets_per_account` | 3 | Posts each account is guaranteed before leftover budget is filled by engagement; a subscriber may override |
| `max_discoveries` | 5 | Accounts suggested in "Accounts to consider"; a subscriber may override |
| `sender_name` | Xtricate Digest | Display name on the From line |
| `timezone` | `America/Los_Angeles` | Default IANA TZ; a subscriber may override |
| `preferred_long_form_outlets` | (list of left-wing outlets) | Domains to prioritize for long-form picks |

## Cost

Anthropic is a few cents per subscriber per run — the payload is capped, so it does not
grow with the follow list. GitHub Actions and Gmail are free. Xquik is the real bill, and
it scales with how many *posts* fall inside the window.

Xquik charges 1 credit per tweet returned; pay-as-you-go credits cost $0.00015 each
($10 buys 66,666) and do not expire. Empty pages, failed calls and rate-limited calls are
free. The fetcher sends the window to Xquik (`sinceTime` / `untilTime`) and asks for up to
`max_tweets_per_account` per page, so only in-window posts are billed and most accounts
take one request. Weekly runs, pay-as-you-go:

| Accounts followed | ~20 posts/week each | ~60 posts/week each | 100+ (capped) |
| --- | --- | --- | --- |
| 25 | <$1/mo | ~$1/mo | ~$2/mo |
| 500 | ~$7/mo | ~$20/mo | ~$33/mo |
| 2,000 | ~$26/mo | ~$78/mo | ~$130/mo |

`include_replies: true` costs more for a heavy poster, because replies to other people are
returned, billed, and then discarded — only self-replies are kept, and those are what make
threads work. Leave it off unless threads matter to that subscriber.

The monthly plans (Starter $20 / 140k credits, Pro $99 / 770k, Business $199 / 1.67M) only
shave the per-credit rate; pay-as-you-go is fine until a run consumes that much. Prices as
of December 2026 — check the Xquik dashboard before trusting this table.

Rate limits are generous (500 reads/second per account), so `fetch_qps` is about being
polite, not about staying under a cap.
