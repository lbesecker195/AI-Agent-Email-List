# `priv/repo/migrations`

Database migrations. `mix ecto.migrate` runs them in filename order. Make a new
one with `mix ecto.gen.migration`, and leave those that have already run in
production as they are.

Tables created here: `users`, `api_keys`, `domains`, `messages`, `events`,
`suppressions`, `templates`, `template_versions`, `routes`, `webhooks`,
`sending_stats`, `user_profiles`, `message_attachments`.

## See it live

- [transactional email API](https://ai.agentemaillist.com/): send from your own domain, free
- [Amazon SES vs Mailgun](https://ai.agentemaillist.com/amazon-ses-vs-mailgun-vs-agent-email-list): a page built from this code
- [email API guide for agents](https://ai.agentemaillist.com/llms.txt): every endpoint and limit in one file
