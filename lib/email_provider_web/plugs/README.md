# `lib/email_provider_web/plugs`

Checks that run before a controller: who is asking, what they may do, and how
fast.

- `admin_auth.ex`: Guards the admin dashboard: a signed-in admin account, or a
  shared token.
- `analytics.ex`: Report REST API usage.
- `api_auth.ex`: Authenticate an API request.
- `browser_auth.ex`: Signed-in state for the browser console.
- `load_domain.ex`: Resolve the `:domain` path segment to a domain the caller
  owns.
- `require_scope.ex`: Refuse a request whose API key does not carry the required
  scope.
- `signup_limit.ex`: Caps how many accounts one address can open.

## See it live

- [Agent Email List](https://ai.agentemaillist.com/): send from your own domain, free
- [transactional email API guide](https://ai.agentemaillist.com/transactional-email-api-developers-guide): how the sending API is meant to be used
