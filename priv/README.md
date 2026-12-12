# `priv`

Files the app needs at run time that are not Elixir code.

- `articles/`: The guides on the site, as Markdown. Every `.md` file in there
  becomes a page, which is why it has no README.
- `repo/`: Database files.
- `static/`: Files the site serves as they are.
- `templates/`: Text files rendered when they are requested, not at build time.

## See it live

- [free SMTP relay](https://ai.agentemaillist.com/): send from your own domain, free
- [Amazon SES vs Mailgun](https://ai.agentemaillist.com/amazon-ses-vs-mailgun-vs-agent-email-list): a page built from this code
- [llms.txt](https://ai.agentemaillist.com/llms.txt): every endpoint and limit in one file
