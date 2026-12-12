# `lib`

The application code.

- `email_provider/`: The mail service itself: accounts, sending domains, the
  send and receive pipeline, warmup and screening.
- `email_provider_web/`: The web layer: the REST API, the MCP server, the
  browser console and the public pages.
- `email_provider.ex`: Documents the namespace the mail service lives in.
- `email_provider_web.ex`: Shared set-up for controllers, templates and the
  router.

## See it live

- [email sending service for agents](https://ai.agentemaillist.com/): send from your own domain, free
- [transactional email API guide](https://ai.agentemaillist.com/transactional-email-api-developers-guide): how the sending API is meant to be used
