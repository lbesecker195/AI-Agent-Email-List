# `test/email_provider_web/plugs`

Tests for the rate and sign-up limits.

- `api_auth_limit_test.exs`: Tests: a runaway client is paced, and told for how
  long; the pace limit is per account, not shared across the service; guessing
  keys is limited by address.
- `signup_limit_test.exs`: Tests `lib/email_provider_web/plugs/signup_limit.ex`:
  lets the first few through and then refuses with a retry-after; counts by
  address, so a different one is unaffected; trusts the address nginx appended,
  not one the client prepended.

## See it live

- [free SMTP relay](https://ai.agentemaillist.com/): send from your own domain, free
- [the API reference agents read](https://ai.agentemaillist.com/llms.txt): every endpoint and limit in one file
