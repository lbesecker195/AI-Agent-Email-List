# `test/email_provider_web/controllers`

Tests that make requests to the API, the MCP server, the console and the public
pages.

- `admin_controller_test.exs`: Tests
  `lib/email_provider_web/controllers/admin_controller.ex`: the gate; the
  figures; every domain.
- `api_test.exs`: Tests: authentication; POST /v3/:domain/messages; a pre-built
  document cannot lie about who sent it.
- `article_test.exs`: Tests: the article page; discovery; serves at its keyword
  slug, without a key.
- `console_controller_test.exs`: Tests
  `lib/email_provider_web/controllers/console_controller.ex`: signing up;
  signing in; pages that need an account.
- `error_json_test.exs`: Tests the JSON bodies for 404 and 500.
- `mcp_controller_test.exs`: Tests
  `lib/email_provider_web/controllers/mcp_controller.ex`: the handshake;
  tools/list; creating an account from nothing.
- `page_controller_test.exs`: Tests
  `lib/email_provider_web/controllers/page_controller.ex`: GET /; the landing
  page; GET /app.
- `tracking_controller_test.exs`: The tracking endpoints, exercised through a
  real send: a message goes out through the queue, and the test follows the
  pixel and the link that arrived on the wire rather than ones it minted for
  itself.

## See it live

- [Agent Email List](https://ai.agentemaillist.com/): send from your own domain, free
- [llms.txt](https://ai.agentemaillist.com/llms.txt): every endpoint and limit in one file
