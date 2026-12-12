# `lib/email_provider/delivery/sender`

Ways of handing a signed message to the outside world.

- `direct_mx.ex`: Deliver straight to the recipient's mail servers, with no
  smarthost.

## See it live

- [free SMTP relay](https://ai.agentemaillist.com/): send from your own domain, free
- [email deliverability guide](https://ai.agentemaillist.com/email-deliverability-guide-transactional): what keeps mail out of spam
- [DKIM and SPF records explained](https://ai.agentemaillist.com/spf-dkim-setup-transactional-email): the DNS records a domain needs
