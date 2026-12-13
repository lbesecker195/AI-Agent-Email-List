# `lib/email_provider_web`

The web layer: the REST API, the MCP server, the browser console and the public
pages.

- `articles/`: Helpers for the guides in `priv/articles`.
- `console_html/`: Templates for the browser console, and the page layout of the
  guides.
- `controllers/`: Controllers for the API, the console and the public pages.
- `mcp/`: The tools the MCP server offers to agents.
- `plugs/`: Checks that run before a controller: who is asking, what they may
  do, and how fast.
- `analytics_tag.ex`: The browser half of usage reporting.
- `articles.ex`: Articles, rendered from `priv/articles/*.md` at compile time.
- `chrome.ex`: The header, the footer and the mark, for every page that has
  them.
- `console_html.ex`: Every page a person sees.
- `endpoint.ex`: The HTTP endpoint: every request passes through its plugs
  before it reaches the router.
- `mcp.ex`: Model Context Protocol server, spoken as JSON-RPC 2.0 over HTTP.
- `multipart.ex`: How a multipart form body becomes params.
- `router.ex`: Maps URLs to the code that answers them.
- `telemetry.ex`: Declares the metrics the app measures.
- `views.ex`: Shapes records for the API.

## See it live

- [Agent Email List](https://ai.agentemaillist.com/): send from your own domain, free
- [transactional email API guide](https://ai.agentemaillist.com/transactional-email-api-developers-guide): how the sending API is meant to be used
