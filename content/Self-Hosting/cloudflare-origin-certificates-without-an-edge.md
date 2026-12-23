---
title: "Cloudflare origin certificates: TLS behind Cloudflare without Let's Encrypt, nginx or an edge box"
tags:
  - cloudflare
  - tls
  - kamal
  - self-hosting
  - devops
created: 2026-12-23
updated:
status: draft
---
## Why I looked into this

We were moving three static frontends (a React app, an admin panel and an Astro marketing site) off Netlify, onto the same servers as our Rails API. The API was already deployed with [Kamal](https://kamal-deploy.org/), so the frontends became small nginx images deployed the same way, routed by hostname through Kamal's proxy.

Serving the files was the easy part. The interesting question was **who does HTTPS**, once Netlify isn't doing it for us. And the answer changed how we're planning our next server.

This post walks through the problem we had, the idea that fixes it (Cloudflare's origin certificates), and exactly how to set it up: with Kamal on a VPS, and with nginx if that's what you have today.

## The setup we started from

Our production lived on a server in the office. The office has one public IP, so the router sends ports 80 and 443 to one box, an **edge** nginx that routes each hostname to the right server on the LAN. The server's own nginx does TLS, with a Let's Encrypt certificate, and passes requests to `kamal-proxy`, which routes them to the containers.

![[01-office-today.svg]]

It works, and it's a common pattern for an office or a homelab. But it has three problems that get worse as more apps move onto it.

### ① The edge is a single point of failure

Every request, for every app, goes through the edge box. If it reboots, runs out of disk or gets a bad config, everything is down at once, however healthy the servers behind it are.

### ② Let's Encrypt and Cloudflare's proxy don't mix well

We wanted Cloudflare's proxy (the orange cloud) in front: its CDN for the static files, its protection, and the office IP hidden. But Let's Encrypt's usual check, the **HTTP-01 challenge**, needs Let's Encrypt to fetch a file from your server over plain HTTP on port 80, every time the certificate renews (every 60 to 90 days).

With Cloudflare proxying and **Always Use HTTPS** on, that plain HTTP request is redirected at Cloudflare's edge before it ever reaches you. The challenge fails, and the renewal fails silently until the certificate expires. The ways around it all add work:
- **DNS-01 challenges:** an API token for your DNS on the server.
- **Page rules:** exceptions for `/.well-known/acme-challenge/`.
- **Remembering:** turning the proxy off for every renewal.

### ③ Anyone with your IP can skip Cloudflare

If your server accepts HTTPS from anywhere, someone who finds its IP (from an old DNS record, or another hostname that isn't proxied) can connect directly. They bypass Cloudflare's protection, and they can set the header that's supposed to carry the visitor's real IP to anything they like.

## The idea: two TLS connections, and a certificate only Cloudflare trusts

When Cloudflare proxies a hostname, a request is really **two separate TLS connections**:

![[02-two-tls-legs.svg]]

- **Leg 1, browser to Cloudflare:** always Cloudflare's own certificate, from a public CA, issued and renewed by Cloudflare. You never touch it.
- **Leg 2, Cloudflare to your server:** your server's certificate. How strictly Cloudflare checks it is the zone's **SSL/TLS encryption mode**:

| Mode | Leg 2 | Use it? |
|---|---|---|
| Off | No HTTPS at all | No |
| Flexible | Plain HTTP to your server | No: traffic crosses the internet unencrypted, and it causes redirect loops with servers that force HTTPS |
| Full | Encrypted, but **any** certificate is accepted (self-signed, expired, for another name) | Only as a stepping stone |
| **Full (strict)** | Encrypted, and the certificate must be valid for the hostname: from a public CA, **or from Cloudflare's Origin CA** | Yes |

That last part is the key. Since the browser never sees leg 2, your server's certificate only has to satisfy Cloudflare. Cloudflare runs its own CA for exactly this, the **Origin CA**, and its certificates have useful properties:

- **Free, and valid for up to 15 years.** No renewals, no challenges, no port 80.
- **A wildcard included:** `example.com` and `*.example.com` in one certificate.
- **Trusted only by Cloudflare.** A browser connecting straight to your server gets a certificate warning. That's a feature: it makes going around Cloudflare look broken.

![[04-certificate-trust.svg]]

Put together with a firewall that only lets Cloudflare in, that fixes all three problems. There's no Let's Encrypt to renew, no edge box, and no way around Cloudflare. And since `kamal-proxy` can serve a certificate you give it, you don't need nginx in front either.

![[03-vps-target.svg]]

### Origin CA vs Let's Encrypt, side by side

| | Let's Encrypt | Cloudflare Origin CA |
|---|---|---|
| Who trusts it | Every browser | Only Cloudflare |
| Validity | 90 days, renewed automatically | Up to 15 years |
| Needs | Port 80 reachable (HTTP-01) or a DNS API token (DNS-01) | Nothing on the server: create it once in the dashboard |
| Works if you turn the proxy off | Yes | No: browsers will warn |
| Good for | Servers browsers reach directly | Servers only Cloudflare reaches |

The last two rows are the trade-off. An origin certificate commits you to keeping that hostname proxied. For a production app behind Cloudflare, that's what you want anyway.

## Implementation

The example below uses `example.com` with four apps: `api`, `app`, `mgmt` and the marketing site on the apex and `www`. The VPS is `203.0.113.10`.

### 1. Create the origin certificate

In the Cloudflare dashboard, for your zone:

1. **SSL/TLS → Origin Server → Create Certificate**.
2. **Generate private key and CSR with Cloudflare**, key type **RSA (2048)** (ECC works too).
3. Hostnames: `example.com` **and** `*.example.com`. The wildcard covers one level only (`app.example.com`, not `a.b.example.com`) and doesn't cover the apex, so list both.
4. Validity: 15 years.
5. Format **PEM**. Copy the **Origin Certificate** into `example.com.pem` and the **Private Key** into `example.com.key`.

> The private key is shown **once**. If you lose it, revoke the certificate and create another. Keep both files somewhere outside every git repo, readable only by you:
>
> ```sh
> mkdir -p ~/.secrets/cloudflare && chmod 700 ~/.secrets/cloudflare
> mv example.com.pem example.com.key ~/.secrets/cloudflare/
> chmod 600 ~/.secrets/cloudflare/*
> ```

### 2. Give it to Kamal as secrets

Kamal can load a custom certificate for `kamal-proxy` from secrets, instead of getting one from Let's Encrypt. In each app's `.kamal/secrets`, read the files. The file only holds the command, so the certificate never lands in the repo:

```sh
# .kamal/secrets
CERTIFICATE_PEM=$(cat ~/.secrets/cloudflare/example.com.pem)
PRIVATE_KEY_PEM=$(cat ~/.secrets/cloudflare/example.com.key)
```

### 3. Point the proxy at it

In `config/deploy.yml`, `proxy.ssl` takes the names of those two secrets:

```yaml
# config/deploy.yml (the API)
service: my_api
image: my_api

servers:
  web:
    - 203.0.113.10

proxy:
  hosts:
    - api.example.com
  app_port: 3000
  # The visitor's address is in X-Forwarded-For from Cloudflare; trust it
  # because the firewall (step 5) lets nothing but Cloudflare in.
  forward_headers: true
  ssl:
    certificate_pem: CERTIFICATE_PEM
    private_key_pem: PRIVATE_KEY_PEM
```

A static frontend is the same, with its own hosts. Several apps share the one `kamal-proxy` on the server, which picks the certificate and the app by hostname (SNI):

```yaml
# config/deploy.yml (a frontend: an nginx image listening on 8080)
service: my_web
image: my_web

servers:
  web:
    - 203.0.113.10

proxy:
  hosts:
    - app.example.com
  app_port: 8080
  healthcheck:
    path: /up
  forward_headers: true
  ssl:
    certificate_pem: CERTIFICATE_PEM
    private_key_pem: PRIVATE_KEY_PEM
```

> **A Kamal gotcha with destinations:** `config/deploy.staging.yml` is *merged onto* `config/deploy.yml`, it doesn't replace it. If production sets `proxy.run` (custom ports, bind addresses), staging inherits them unless it sets its own. We found this the hard way when staging's proxy would have bound to `127.0.0.1` after its next reboot.

Then deploy each app as usual:

```sh
bin/kamal deploy
```

### 4. Check it before DNS points there

Before any DNS change, test the server directly with `--resolve`, which sends the request to an IP of your choosing while keeping the hostname. `-k` is needed because your laptop, like any browser, doesn't trust the Origin CA:

```sh
curl -skI --resolve app.example.com:443:203.0.113.10 https://app.example.com/
```

And see the certificate the server presents for a hostname:

```sh
openssl s_client -connect 203.0.113.10:443 -servername app.example.com </dev/null 2>/dev/null \
  | openssl x509 -noout -subject -issuer -dates
# issuer: ... CloudFlare Origin SSL Certificate Authority
# notAfter: ... (15 years out)
```

### 5. Let only Cloudflare in

Cloudflare publishes its address ranges at <https://www.cloudflare.com/ips-v4> and <https://www.cloudflare.com/ips-v6>. The server should accept 80 and 443 only from those, and SSH only from you.

There's a catch with Docker. `kamal-proxy` runs in a container, and Docker publishes its ports through iptables' `FORWARD` chain, which **skips ufw's rules**. A `ufw allow from <cloudflare range>` would leave 80 and 443 open to everyone. The rules for container ports belong in Docker's own `DOCKER-USER` chain, and like any iptables rule they're gone after a reboot, and need refreshing when Cloudflare's ranges change.

[[cloudflare-only.sh]] does all of that:

- **SSH:** ufw denies everything by default and allows SSH only from the addresses you list.
- **80 and 443:** a `CF-ONLY` chain, jumped to from `DOCKER-USER`, accepts new connections to those ports only from Cloudflare's ranges, kept in two `ipset`s. It matches on the port the visitor asked for, before Docker rewrites it to the container's.
- **Never half-applied:** the ranges are loaded into a new set and swapped in. A failed or suspiciously short download changes nothing.
- **Kept up:** `install` adds a systemd service that re-applies the rules at boot (after Docker), and a daily timer that refreshes the ranges.
- **Can't lock you out:** it refuses to run without `SSH_ALLOW`, and connections already open (your SSH session) stay open.

**Usage**, on the VPS, as root (install `ipset` first if it's missing: `apt install ipset`):

```sh
# 1. Who may SSH in (one or more IPs or ranges), and optionally which interface is public.
cat <<'CONF' | sudo tee /etc/cloudflare-only.conf
SSH_ALLOW="198.51.100.7"
# SSH_PORT=22
# WEB_PORTS="80 443"
# IFACE=eth0        # default: the default route's interface
CONF

# 2. See what it would do, without changing anything.
sudo ./cloudflare-only.sh apply --dry-run

# 3. Install it (to /usr/local/sbin), with the boot service and the daily refresh, and apply.
sudo ./cloudflare-only.sh install

# 4. Check: the ipsets, the DOCKER-USER and CF-ONLY chains, ufw, the timer.
sudo cloudflare-only.sh status
```

Keep your current SSH session open while you check that a **new** one still connects. From a machine that isn't Cloudflare, the web ports should now time out, while Cloudflare still reaches them:

```sh
curl -m 5 -skI --resolve app.example.com:443:203.0.113.10 https://app.example.com/   # from your laptop: times out
curl -sI https://app.example.com/                                                    # through Cloudflare: 200
```

To undo it, `sudo cloudflare-only.sh uninstall` removes the web-port rules, the service and the timer. ufw's SSH rules stay, since you still want those.

If your provider has its own firewall in its dashboard (most do), you can allow Cloudflare's ranges there too. It's applied before traffic reaches the server, so it's a second layer. But it doesn't refresh itself when the ranges change, which is why the script is the main one.

With this in place, problem ③ is gone: nothing reaches the apps except through Cloudflare, so the forwarded client IP can be trusted.

### 6. Switch Cloudflare over

1. **SSL/TLS → Overview → Configure → Full (strict)**, then Save. This applies to **every proxied record in the zone**, so check **DNS → Records** first: any orange-cloud record pointing at a server with a self-signed or expired certificate will start failing (526). Grey-cloud records aren't affected.
2. **SSL/TLS → Edge Certificates:** turn on **Always Use HTTPS** and set **Minimum TLS Version** to 1.2.
3. **DNS → Records:** point each hostname at the server, **proxied**:

| Type | Name | Content | Proxy |
|---|---|---|---|
| A | `example.com` | `203.0.113.10` | Proxied |
| A | `www` | `203.0.113.10` | Proxied |
| A | `app` | `203.0.113.10` | Proxied |
| A | `mgmt` | `203.0.113.10` | Proxied |
| A | `api` | `203.0.113.10` | Proxied |

Leave mail records (MX, SPF, DKIM, DMARC) alone: they stay DNS only and aren't affected. Proxied records have a short TTL, so a switch takes effect within a minute or so. To undo it, put the old value back.

Move one site at a time, starting with the least critical, and check each in a browser before the next. If a record was a CNAME (to Netlify, say) and it's becoming an A record, Cloudflare may make you delete it and add a new one rather than edit it.

### 7. Optional: cache the hashed assets

Vite and Astro put fingerprinted files under `/assets/` and `/_astro/`, which never change. Serve them with `Cache-Control: public, max-age=31536000, immutable` from your nginx image, and Cloudflare will cache them at its edge. Keep `index.html` and any service worker on `no-cache`, so a new release reaches everyone on their next visit.

## If you have nginx in front today

This is our office setup during the move, before the VPS. The same origin certificate works for nginx: put it where nginx can read it, only root able to read the key.

```sh
sudo mkdir -p /etc/ssl/cloudflare
sudo install -m 644 -o root -g root example.com.pem /etc/ssl/cloudflare/example.com.pem
sudo install -m 600 -o root -g root example.com.key /etc/ssl/cloudflare/example.com.key
```

Then a server block for the proxied hostnames, passing everything to `kamal-proxy` (here on `127.0.0.1:8090`):

```nginx
server {
    listen 443 ssl;
    http2 on;
    server_name app.example.com mgmt.example.com example.com www.example.com;

    ssl_certificate     /etc/ssl/cloudflare/example.com.pem;
    ssl_certificate_key /etc/ssl/cloudflare/example.com.key;

    # The visitor's address, from Cloudflare's header. Trust it only from
    # whoever connects to you: Cloudflare's ranges, or your edge box's address.
    set_real_ip_from 192.168.1.8;
    real_ip_header CF-Connecting-IP;

    location / {
        proxy_pass http://127.0.0.1:8090;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header X-Forwarded-Proto https;
    }
}
```

```sh
sudo nginx -t && sudo systemctl reload nginx
```

## When something's wrong

| You see | Usually means | Fix |
|---|---|---|
| **526** Invalid SSL certificate | Full (strict) and the server's certificate doesn't cover the hostname, has expired, or isn't from a public CA or the Origin CA | Check the hostname is in the certificate (the apex needs its own entry), and that the server is really serving it: `openssl s_client` above |
| **525** SSL handshake failed | Nothing is doing TLS on 443 for that hostname | The proxy or nginx isn't serving that host over HTTPS yet; deploy, or reload nginx |
| **521** / **522** Web server down / timed out | Cloudflare can't connect at all | The firewall is blocking Cloudflare's ranges, or the server is down |
| Redirect loop | Flexible mode with a server that redirects HTTP to HTTPS | Use Full (strict) |
| Certificate warning, but only when you skip Cloudflare | Working as intended | Go through Cloudflare, or use `curl -k` for tests |

## Keeping it running

- **Expiry:** 15 years is long enough to forget. Put the `notAfter` date in a calendar, and check it now and then with the `openssl` command above.
- **If the key leaks:** revoke the certificate in **SSL/TLS → Origin Server**, create a new one, update the files in `~/.secrets/cloudflare/`, and redeploy each app. Kamal sends the new certificate to `kamal-proxy`.
- **Moving servers:** the certificate isn't tied to an IP. Change `servers:` in each `config/deploy.yml`, deploy, then point the DNS records at the new server.
- **Turning the proxy off for a hostname** brings back browser warnings on it, because browsers don't trust the Origin CA. Turn it back on, or give that host a public certificate first.

## Checklist

- [ ] Origin certificate for `example.com` and `*.example.com`, the key stored outside every repo
- [ ] `.kamal/secrets` reads both files; `proxy.ssl` names them in every app
- [ ] Each staging destination sets its own `proxy.run` if production has one
- [ ] Deployed, and checked with `curl --resolve` and `openssl s_client` before DNS moves
- [ ] Firewall: `cloudflare-only.sh install`, checked from a new SSH session and from outside Cloudflare
- [ ] SSL/TLS **Full (strict)**, after checking every existing proxied record
- [ ] Records switched to proxied one site at a time, each checked in a browser
- [ ] Mail records untouched
- [ ] The certificate's expiry date in a calendar
