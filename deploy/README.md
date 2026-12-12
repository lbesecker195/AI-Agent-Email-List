# `deploy`

Everything that puts the service on an Ubuntu server: installer, systemd units,
nginx site. `DEPLOY.md` at the root walks through it.

- `autodeploy.sh`: Pull main, build it, and restart the service — but only when
  there is something new and only when it compiles.
- `deploy.sh`: Agent Email List — one-shot deploy for Ubuntu/Debian.
- `email-provider-autodeploy.service`: Runs deploy/autodeploy.sh once.
- `email-provider-autodeploy.timer`: Every ten minutes, check whether main has
  moved and deploy it if so.
- `email-provider.env.example`: Production environment for the systemd unit.
- `email-provider.service`: Systemd unit for the mail API release.
- `nginx-ai-agentemaillist.conf`: Nginx site for the mail API at
  ai.agentemaillist.com.

## See it live

- [free SMTP relay](https://ai.agentemaillist.com/): send from your own domain, free
- [email deliverability guide](https://ai.agentemaillist.com/email-deliverability-guide-transactional): what keeps mail out of spam
