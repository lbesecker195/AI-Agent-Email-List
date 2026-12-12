# `lib/email_provider`

The mail service itself: accounts, sending domains, the send and receive
pipeline, warmup and screening. Nothing here knows about HTTP.

- `accounts/`: Records for account holders and their API keys.
- `delivery/`: What happens to a message between being stored and leaving the
  machine, and the parsing of mail that comes in.
- `domains/`: The record for a sending domain.
- `enrichment/`: Clients for outside services that tell us who an account holder
  is.
- `mail/`: Messages, their attachments, and the events that happen to them.
- `profiles/`: The short description kept for each account holder, and the code
  that writes it.
- `routes/`: The record for an inbound routing rule.
- `smtp/`: The SMTP side: the listeners, and the server that receives mail for
  hosted domains.
- `suppressions/`: The record for an address a domain must not mail again.
- `templates/`: Stored message bodies and their versions.
- `warmup/`: The daily counter the warmup ladder is worked out from.
- `webhooks/`: The record for a webhook subscription.
- `accounts.ex`: Account holders and their API credentials.
- `admin.ex`: Service-wide counts for the operator's dashboard.
- `analytics.ex`: Usage reporting to SeriouslySimpleAnalytics.
- `application.ex`: Starts the app and the processes it keeps running.
- `domains.ex`: Custom sending domains: registration, the DNS records the
  customer must publish, and verification of those records.
- `mail.ex`: The send and receive pipeline.
- `mailer.ex`: The Swoosh mailer.
- `moderation.ex`: Content screening through OpenAI's moderation endpoint, which
  is free to call.
- `profiles.ex`: A rolling ~200 word description of each account holder,
  rewritten as their mail moves.
- `rate_limit.ex`: A sliding-window counter, in memory.
- `release.ex`: Tasks a release can run without Mix, such as migrations.
- `repo.ex`: The Ecto repository, the way into Postgres.
- `reputation.ex`: How much an account is trusted, and what that buys it.
- `routes.ex`: Inbound routing: match an incoming message, then act on it.
- `spam_filter.ex`: Spam classification through the Claude API, alongside (not
  instead of) `EmailProvider.Moderation`.
- `suppressions.ex`: Addresses this domain must not mail again: hard bounces,
  unsubscribes and spam complaints.
- `templates.ex`: Stored, versioned message bodies, and the substitution used to
  render them.
- `warmup.ex`: Automatic sending warmup, per domain.
- `webhooks.ex`: Outbound event callbacks.

## See it live

- [transactional email API](https://ai.agentemaillist.com/): send from your own domain, free
- [email API for developers](https://ai.agentemaillist.com/transactional-email-api-developers-guide): how the sending API is meant to be used
