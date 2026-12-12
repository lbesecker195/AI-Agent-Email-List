# `lib/email_provider_web/controllers`

Controllers for the API, the console and the public pages. The API ones are
shaped like Mailgun's.

- `page_html/`: The template for the landing page.
- `account_controller.ex`: Opens accounts, signs in, and manages API keys.
- `admin_controller.ex`: The operator's figures, as a page and as JSON.
- `admin_html.ex`: The operator dashboard.
- `console_controller.ex`: The signed-in pages: domains, sending, messages and
  API keys.
- `domain_controller.ex`: Adds, shows, verifies and removes sending domains.
- `error_json.ex`: Error bodies for JSON requests.
- `event_controller.ex`: Lists the events of a domain's messages.
- `health_controller.ex`: The health check.
- `inbound_controller.ex`: Takes in raw mail, and lists what screening filed as
  spam.
- `mcp_controller.ex`: The MCP endpoint.
- `message_controller.ex`: Sends messages, and lists and shows them.
- `page_controller.ex`: The landing page, the guides, the sitemap and
  `llms.txt`.
- `page_html.ex`: Holds the templates `page_controller.ex` renders.
- `profile_controller.ex`: Shows and refreshes an account's description.
- `registration_controller.ex`: Sign-up in the browser.
- `route_controller.ex`: Manages inbound routing rules.
- `session_controller.ex`: Signing in and out in the browser.
- `stats_controller.ex`: Totals, per-tag figures and the current sending limits.
- `suppression_controller.ex`: Manages addresses that must not be mailed.
- `template_controller.ex`: Manages stored templates and their versions.
- `tracking_controller.ex`: The two endpoints a tracked message points at.
- `validate_controller.ex`: Checks an address's syntax, and whether its domain
  has mail servers.
- `webhook_controller.ex`: Manages webhook subscriptions.

## See it live

- [email sending service for agents](https://ai.agentemaillist.com/): send from your own domain, free
- [email API guide for agents](https://ai.agentemaillist.com/llms.txt): every endpoint and limit in one file
- [Mailgun-compatible email API](https://ai.agentemaillist.com/mailgun-smtp-settings-replace-mailgun): moving over without a rewrite
