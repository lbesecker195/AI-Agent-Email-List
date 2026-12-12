# `lib/email_provider/mail`

Messages, their attachments, and the events that happen to them.

- `attachment.ex`: A file a message was sent with.
- `attachments.ex`: The parts of a received message that are not its body.
- `event.ex`: An append-only record of something that happened to a message.
- `message.ex`: One email, outbound or inbound, with its delivery and moderation
  state.
- `params.ex`: Parse the Mailgun-shaped send parameters into something typed.

## See it live

- [free email API for AI agents](https://ai.agentemaillist.com/): send from your own domain, free
- [transactional email API guide](https://ai.agentemaillist.com/transactional-email-api-developers-guide): how the sending API is meant to be used
