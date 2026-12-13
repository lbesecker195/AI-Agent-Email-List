# `test/email_provider/delivery`

Tests for the delivery pipeline: rendering, signing, tracking, queueing and
handing over.

- `automated_test.exs`: Tests `lib/email_provider/delivery/automated.ex`: a
  person; a machine; a quick click is a person, not a machine.
- `direct_mx_test.exs`: Tests `lib/email_provider/delivery/sender/direct_mx.ex`:
  finding mail servers; delivering; a domain that does not resolve has none.
- `dkim_test.exs`: Tests `lib/email_provider/delivery/dkim.ex`: relaxed
  canonicalization; signing; body matches the RFC 6376 example.
- `mime_attachments_test.exs`: What a message with files on it puts on the wire.
- `queue_test.exs`: Tests `lib/email_provider/delivery/queue.ex`: dispatching;
  failure handling; delivers a queued message and records the event.
- `raw_mime_test.exs`: Tests `lib/email_provider/delivery/raw_mime.ex`: html/1;
  replace_html/2; reads the HTML part out of a nested message.
- `tracking_test.exs`: Tests `lib/email_provider/delivery/tracking.ex`: a
  message that did not ask for tracking; a message that asked for tracking; what
  is never tracked.

## See it live

- [email deliverability guide](https://ai.agentemaillist.com/email-deliverability-guide-transactional): what keeps mail out of spam
- [free SMTP relay](https://ai.agentemaillist.com/): send from your own domain, free
