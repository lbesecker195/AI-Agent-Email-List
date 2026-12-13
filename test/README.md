# `test`

The test suite. Run it with `mix test`.

- `email_provider/`: Tests for the mail service in `lib/email_provider`.
- `email_provider_web/`: Tests for the web layer.
- `support/`: Code the tests share.
- `config_helpers_test.exs`: Config is evaluated before `lib/` compiles, so the
  helper lives in `config/` and is loaded here the same way the config files
  load it.
- `test_helper.exs`: Starts ExUnit before the tests run.

## See it live

- [free email API for AI agents](https://ai.agentemaillist.com/): send from your own domain, free
- [email API guide for agents](https://ai.agentemaillist.com/llms.txt): every endpoint and limit in one file
