# mindcourt-uptime

External check that https://app.mindcourt.co.il/coach and its API answer, every hour (GitHub may delay or skip scheduled runs).
A failed run emails the account owner. Decision: Matan, 2026-10-06 (keep the CRM on the Mac).

## How it decides

- `scripts/uptime-check.sh` probes both URLs and retries for about 85 seconds before it calls anything an outage.
- The alert names the layer: DNS, TLS, connection, Cloudflare tunnel (530/1033), Cloudflare edge (52x), local server, CRM, or an unexpected answer. A 403 means Cloudflare blocked the check itself.
- One push when an outage is confirmed, one push when it ends. The state is a small file in the Actions cache. If a push is not delivered, the next run sends it.
- If the runner has no internet of its own, the run ends as inconclusive and nobody is alerted.

Test locally: `bash tests/uptime-check.test.sh`. Test the alert for real: run the workflow by hand with `synthetic_failure`.
