# Cloudflare

## Set the SSL/TLS mode

If Cloudflare proxies your sites (the orange cloud), set the SSL/TLS encryption mode to **Full (strict)** in Cloudflare.
With Flexible, Cloudflare asks Caddy without encryption, and every page redirects forever. With Full, it doesn't check
Caddy's certificate.

## Show the real client IP

If Cloudflare proxies your sites (the orange cloud), every request reaches Caddy from one of Cloudflare's IP addresses. To
log and match your visitors' own, add these labels to the controller, or to Caddy's container if it runs
[standalone](standalone.md):

```yaml
      caddy.servers.trusted_proxies: cloudflare
      caddy.servers.client_ip_headers: CF-Connecting-IP
```

Only Cloudflare's IP ranges may then name the client. Don't leave out `client_ip_headers`: without it, Caddy goes by the
first address in `X-Forwarded-For`, and visitors can put any address there.

This applies to all sites of this Caddy. So let Cloudflare proxy each of them. On the others, anyone can name any
address with a [Cloudflare Worker](https://developers.cloudflare.com/fundamentals/reference/http-headers/), because it
also connects from Cloudflare's addresses. Don't let the client's IP address alone decide who gets in.

Caddy downloads Cloudflare's ranges every hour, and starts with a copy that's built in.
[caddy-cloudflare-ip](https://github.com/guzlewski/caddy-cloudflare-ip) describes its checks and its log messages.

To confirm that it works, turn on a site's access log with the label `caddy.log: ''`, and open the site through
Cloudflare. In the log, `client_ip` is your address, and `remote_ip` is Cloudflare's. Remove the label again afterwards,
or limit the size of Docker's logs. Otherwise, visitors can fill your disk, because Docker has no limit by default.

## Pass it on to your apps

Some apps go by the visitor's IP address too, for example to limit sign-ins. Others put the name in `X-Forwarded-Host` into
their links, for example to reset a password. But a visitor can send such headers too, and Caddy passes some of them on. For
these apps, let Caddy replace or remove them:

```yaml
      caddy.reverse_proxy: '{{upstreams 8080}}'
      caddy.reverse_proxy.header_up_0: X-Forwarded-For {client_ip}
      caddy.reverse_proxy.header_up_1: CF-Connecting-IP {client_ip}
      caddy.reverse_proxy.header_up_2: X-Real-IP {client_ip}
      caddy.reverse_proxy.header_up_3: X-Forwarded-Host {hostport}
      caddy.reverse_proxy.header_up_4: -True-Client-IP
      caddy.reverse_proxy.header_up_5: -X-Client-IP
      caddy.reverse_proxy.header_up_6: -Forwarded
```

If your app reads another header, replace that one too.

## Trust another proxy too

If another proxy in your network forwards requests to Caddy, list its IP address after `cloudflare`:

```yaml
      caddy.servers.trusted_proxies: cloudflare 192.168.1.10
```

Caddy then also believes the headers `CF-Connecting-IP`, `X-Forwarded-Host`, and `X-Forwarded-Proto` from that address.
Proxies usually pass on what their clients send, so a visitor could put anything there. To prevent that, let the proxy
replace the headers. In nginx:

```nginx
proxy_set_header CF-Connecting-IP $remote_addr;
proxy_set_header X-Forwarded-For $remote_addr;
proxy_set_header X-Forwarded-Host $host;
proxy_set_header X-Forwarded-Proto $scheme;
```

**Never list a Docker gateway,** such as `172.18.0.1`, and be careful with `private_ranges`, which trusts every private
address. With Docker's userland proxy, which can handle IPv6 clients, and with rootless Docker, visitors from the internet
seem to come from the gateway. They could then choose their own IP address. To check this, make a request without
Cloudflare over IPv4 and one over IPv6, and look at `remote_ip` in the site's access log: it must be the client's own
address. If only the one over IPv6 isn't, [turn on IPv6 in the network](setup.md#visitors-over-ipv6).
