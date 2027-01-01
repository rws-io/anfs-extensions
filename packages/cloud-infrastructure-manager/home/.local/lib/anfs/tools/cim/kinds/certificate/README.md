# certificate (a service kind)

A certificate from Let's Encrypt for names of the site, proved by a DNS record at Cloudflare (DNS-01), so nothing
has to be reached from outside. It renews itself. A kind that is a playbook (`playbook.yml`; cim's `sh/play.sh`);
it runs on the machine cim runs on.

```yaml
# services.yml
certificate:
  kind: certificate
  names: [storage.sin.rws.example.com, "*.storage.sin.rws.example.com"]
  acme: letsencrypt          # the default; letsencrypt-staging for a trial, or an ACME directory's URL
  for: [nas]                 # the services that read it: applied again when it is new
```

**The names are public**: every certificate is in the transparency logs for good. Use a wildcard, and no name of a
tenant's.

**The token**: a Cloudflare API token that may edit the DNS of that one zone (Zone, DNS, Edit), put by hand in
`<the site's state>/secrets/services/<entry>/cloudflare-token`, 0600. cim masks it in its output and logs, and lego
reads it from the file. Cloudflare cannot limit a token to a part of a zone: who reads this file can change the
whole domain. A token of its own for each host, limited to the site's public address, can be revoked alone.

**What a service gets**: `certificate.pem` beside the token (`cim service show <entry> --json`): the certificate, its
chain and its key in one file, 0600. A service on the cim host reads it at its own apply.

**Renewal**: `cim-certificate-<site>-<entry>.timer`, the account's, once a day. lego renews when a third of the
life is left, or when Let's Encrypt asks. Then each entry in `for:` that does not have it is applied
(`cim service apply <entry>`), but only while it is `ok`: one that was edited, or is from before an upgrade of cim,
waits for a person's apply, and the run fails to say so. An apply of this entry hands nothing over itself: run
`cim service apply <the other>` after the first one, or leave it to the timer.

- lego is a container pinned by digest, run for the moment; it asks public resolvers, since at home the zone may
  be forwarded to the site's own DNS, which has no challenge in it.
- No e-mail address is given to Let's Encrypt. It sends no reminders, so `cim service test <entry>` is the check: it
  fails with less than a quarter of the life left, or when the timer's last run failed.
- Lost with the host: nothing that matters. The next apply makes an account and a certificate anew (Let's
  Encrypt gives five a week for the same names).
