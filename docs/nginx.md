# nginx Reverse Proxy Notes

This document explains the hardened nginx example in
[`nginx/bitwarden-lite.conf.example`](../nginx/bitwarden-lite.conf.example)
and the review of the site configuration used before it.

## Deployment model

- Bitwarden Lite runs its own nginx inside the container. The host nginx is
  only the TLS-terminating reverse proxy in front of `127.0.0.1:<BW_PORT_HTTP>`.
- Bitwarden Lite's bundled nginx already sets:
  - `server_tokens off`
  - `client_max_body_size 505m`
  - security headers (`Referrer-Policy`, `X-Content-Type-Options`,
    `X-XSS-Protection`, CSP, `X-Frame-Options: SAMEORIGIN`, `X-Robots-Tag`)
  - WebSocket routes `/notifications/hub` and
    `/notifications/anonymous-hub`
- The host nginx must therefore add only what is specific to the TLS edge:
  HSTS (and optionally an access-log policy). Duplicating application headers
  at the host creates duplicate response headers and can break WebAuthn/SSO
  connector iframes or WebSocket upgrades.

## Review of the original snippet

| Item | Finding | Change in the example |
| --- | --- | --- |
| `server_name` vs HTTP redirect | The original snippet used `pass.example.com` as `server_name` but tested a different hostname in the `if` block. | Use one placeholder hostname (`vault.example.com`) in both server blocks and a plain `return 301 https://$host$request_uri;` for the dedicated HTTP block. |
| `X-Frame-Options DENY` | Bitwarden Lite already sends `SAMEORIGIN` for the web vault and connector pages. `DENY` conflicts with WebAuthn/FIDO2/SSO iframes. | Do not add `X-Frame-Options` at the host; let Lite's internal nginx send the app-appropriate value. |
| `X-XSS-Protection "1; mode=block"` | Obsolete header; Bitwarden Lite still sends it internally. Duplicating a different value at the host is worse than leaving the backend value alone. | Do not duplicate it at the host. |
| Duplicate security headers | Lite already sends CSP, `X-Content-Type-Options`, `Referrer-Policy`, `X-Frame-Options`, etc. | Host adds HSTS only. |
| Missing `client_max_body_size` | nginx defaults to 1M, which rejects attachment/Send uploads. | Set `client_max_body_size 505M` to match Lite's internal limit. |
| `types { ... }` block | Lite's internal nginx serves MIME types from its own `mime.types`; the host proxies the content. A server-level `types` block overrides the host MIME map and is unnecessary. | Remove the `types` block. |
| `Connection "upgrade"` | Sending `upgrade` unconditionally can interfere with normal keepalive connections. | Use a `map $http_upgrade` with a site-unique variable, then send the mapped `Connection` value. |
| Missing proxy timeouts | nginx defaults can return 504 on large uploads or long-lived WebSockets. | Add `proxy_connect_timeout`, `proxy_send_timeout`, and `proxy_read_timeout`. |
| `proxy_redirect off` | Correct for this backend because Lite generates public URLs. | Kept. |
| Proxy headers | `Host`, `X-Real-IP`, `X-Forwarded-For`, `X-Forwarded-Proto`, `X-Forwarded-Host`, and `X-Forwarded-Port` are needed by Lite and for client IP logging. | Kept; `X-Forwarded-Proto` uses `$scheme`. |
| Access log token | `/notifications/hub?access_token=...` and `/notifications/anonymous-hub?token=...` put credentials in the query string. | `access_log off` for both notification paths. |
| `server_tokens off` | Hides host nginx version. | Added. |
| HTTP/2 | Enabling HTTP/2 requires a nginx build patched for CVE-2026-123007 / CVE-2026-123633 (>= 1.30.7 or >= 1.31.9). | Not enabled by default. |
| HSTS `includeSubDomains` | Applies to every subdomain of the configured name. | Kept with an explicit note; adjust if any child hostname is HTTP-only. |
| Admin UI | Bitwarden Lite requires `BW_ENABLE_ADMIN=true` for automatic database migrations, so the service cannot be disabled in `.env`. | Host nginx blocks external `/admin` with 404 by default. Replace the block with an IP/VPN allowlist temporarily when the admin UI is needed. |
| TLS certificates | Certbot paths were redacted in the original snippet. | Keep certificate/key paths as placeholders; never commit private keys or certificates. |

## Real client IPs

The host nginx sends `X-Real-IP` and `X-Forwarded-For`. Bitwarden Lite only
uses the forwarded address when the proxy is trusted; configure
`BW_REAL_IPS` in `.env` with the Docker bridge gateway address as seen from
the container (commonly the host address on the Compose network) when accurate
client IPs are needed in Lite's logs. Leaving it unset makes requests appear
to come from the Docker gateway.

## Installation and validation

```bash
# From the project root
sudo cp nginx/bitwarden-lite.conf.example /etc/nginx/sites-available/bitwarden-lite.conf
sudoedit /etc/nginx/sites-available/bitwarden-lite.conf
# Replace vault.example.com, the certificate paths, and 127.0.0.1:8080.
sudo ln -s ../sites-available/bitwarden-lite.conf /etc/nginx/sites-enabled/bitwarden-lite.conf
sudo nginx -t
sudo systemctl reload nginx
```

The `map` directive must stay in nginx's `http {}` context. On Debian/Ubuntu,
files under `/etc/nginx/sites-enabled/` are included in that context. If you
paste the server blocks into a different configuration, move the `map` block
next to the other `http`-level maps.

Only the host nginx should expose ports 80/443. Keep `BW_BIND_ADDRESS=127.0.0.1`
and verify the upstream port matches `BW_PORT_HTTP` in `.env`.
