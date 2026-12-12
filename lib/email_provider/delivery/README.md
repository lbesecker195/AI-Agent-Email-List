# `lib/email_provider/delivery`

What happens to a message between being stored and leaving the machine, and the
parsing of mail that comes in. `queue.ex` picks up due messages, `mime.ex`
renders them, `tracking.ex` and `dkim.ex` finish them, and `sender/` hands them
over.

- `sender/`: Ways of handing a signed message to the outside world.
- `automated.ex`: Whether a tracking hit came from a person or from a machine on
  their behalf.
- `dkim.ex`: DKIM signing, RSA-SHA256, relaxed/relaxed canonicalization (RFC
  6376).
- `inbound.ex`: Parse a raw RFC 5322 document into the fields the rest of the
  system uses.
- `mime.ex`: Render a stored message into RFC 5322 bytes.
- `queue.ex`: Polls the messages table and dispatches what is due.
- `raw_mime.ex`: The HTML part of a message somebody else composed.
- `sender.ex`: Hands a signed message to the outside world.
- `tracking.ex`: Open and click tracking: the token scheme, and the rewrite that
  puts it into an outbound message on its way to the wire.

## See it live

- [Agent Email List](https://ai.agentemaillist.com/): send from your own domain, free
- [inbox placement for transactional email](https://ai.agentemaillist.com/email-deliverability-guide-transactional): what keeps mail out of spam
- [SPF and DKIM setup](https://ai.agentemaillist.com/spf-dkim-setup-transactional-email): the DNS records a domain needs
