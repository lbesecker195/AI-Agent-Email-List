# `test/email_provider`

Tests for the mail service in `lib/email_provider`.

- `delivery/`: Tests for the delivery pipeline: rendering, signing, tracking,
  queueing and handing over.
- `mail/`: Tests for messages and their attachments.
- `smtp/`: Tests for the SMTP server.
- `accounts_admin_test.exs`: Tests: nobody is an admin by default; signing up
  cannot make an account admin, however the flag is spelled; granted and revoked
  deliberately.
- `admin_test.exs`: Tests `lib/email_provider/admin.ex`: domain_activity/1;
  lists every domain, including ones that have never carried mail; counts sent
  and received separately, and leaves test mode out of sent.
- `analytics_test.exs`: Reporting is verified through an in-process plug rather
  than the network, so the suite never reaches SeriouslySimpleAnalytics.
- `domains_test.exs`: Tests `lib/email_provider/domains.ex`: registration; the
  records a customer publishes; verification.
- `mail_test.exs`: Tests `lib/email_provider/mail.ex`: sending; warmup
  enforcement; content screening.
- `profiles_test.exs`: Tests `lib/email_provider/profiles.ex`: updating on every
  message; enrichment; an empty API key.
- `rate_limit_test.exs`: Tests `lib/email_provider/rate_limit.ex`: allows up to
  the limit and then refuses; a refused hit is not itself counted, so the window
  still drains; keys do not interfere with each other.
- `reputation_limits_test.exs`: The tier limits, enforced at the places that
  actually create domains.
- `reputation_test.exs`: Tests `lib/email_provider/reputation.ex`: tiers; the
  domain limit; screening refusals.
- `warmup_test.exs`: Tests `lib/email_provider/warmup.ex`: the ladder; reserving
  capacity; status.

## See it live

- [Agent Email List](https://ai.agentemaillist.com/): send from your own domain, free
- [llms.txt](https://ai.agentemaillist.com/llms.txt): every endpoint and limit in one file
