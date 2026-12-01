# IT26 STAW Nameserver

A small public DNS caching forwarder for classroom use. Unbound forwards cache misses to Cloudflare over authenticated DNS-over-TLS and validates DNSSEC. The public HTTP page at `ns.amsterdam.onlymoritz.de` has a responsive German greeting and uses no access logs, cookies, analytics, or external assets. DNS Cookies are used separately to protect the resolver. Unbound keeps operational logs, with query and reply logging disabled.

## Install on a VPS

Use a dedicated Debian 13 or Ubuntu 26.04 VPS running systemd, with `python3`, `ip`, and public IPv4 and IPv6 addresses assigned to its interfaces. Reserve UDP and TCP port 53 for Unbound and TCP port 80 for Nginx.
On Ubuntu, the standard `universe` APT component supplies Unbound.

```sh
sudo ./install.sh
```

The installer detects the public addresses. If the VPS advertises several or you want the services to bind to specific addresses, use `--ipv4 VPS_IPV4` or `--ipv6 VPS_IPV6`. The current setup expects both families and does not discover addresses assigned only to an upstream NAT gateway.

The script installs packages, checks both service configurations, starts the services, runs local smoke tests and enables systemd startup. It sets the VPS hostname to `ns.amsterdam.onlymoritz.de` and adds a local hostname mapping in `/etc/hosts`. It configures systemd-timesyncd to use `1.ntp.moritzlabs.de` and `2.ntp.moritzlabs.de` for standard NTP over UDP 123. Installation can replace another packaged time daemon on a dedicated VPS. Check synchronization with `timedatectl timesync-status`.

## Connect and verify

1. Add the printed DNS-only A and AAAA records for `ns.amsterdam` in the `onlymoritz.de` zone. The hostname identifies the resolver without delegating the zone.
2. Keep SSH access and allow inbound TCP 80 and UDP/TCP 53 from any address in both the VPS and provider firewalls. Allow outbound TCP 853 to `1.1.1.1` and `1.0.0.1` and outbound UDP 123 to the time servers.
3. From an external network, open `http://ns.amsterdam.onlymoritz.de/` and verify DNS on both addresses with `dig @VPS_IP example.org A +cookie +ignore` and `dig @VPS_IP example.org A +tcp`.
4. Configure the devices to use the VPS addresses as their DNS servers. Public UDP requires clients that support DNS Cookies. Clients without cookies need to retry using TCP. Check at least one of the intended classroom devices before changing network-wide settings.

## Resource limits

The resolver runs with one worker and 48 MiB configured for its two main DNS caches. Its bounded RAM caches evict older, little-used entries when full and expire records according to DNS TTLs. The cache writes no query data to disk, so disk occupancy does not trigger cache cleanup.

Unbound limits queries to roughly 10 per second per source IP, or 100 over ten seconds at a steady rate. Its limiter operates at second granularity. Devices behind the same NAT share the public source address. DNS Cookies validate the UDP return path to reduce reflection, and the per-source limits help with bursts. A distributed attack that saturates the link still needs mitigation at the VPS provider.

Inspect service failures with `sudo journalctl -u unbound -u nginx -u systemd-timesyncd -b`.

## Enable HTTPS

After the A and AAAA records point to the VPS and HTTP works publicly on both IPs, allow inbound TCP 443 and run `sudo bash letsencrypt.sh`. The script requests a Let's Encrypt certificate for `ns.amsterdam.onlymoritz.de` with `moritz@onlymoritz.de` as the account email. It enables automatic renewal and reloads Nginx when the certificate changes. Keep TCP 80 reachable for ACME HTTP validation. The greeting remains available over HTTP and HTTPS.

## Verify DNS from Windows PowerShell

```powershell
Resolve-DnsName ns.amsterdam.onlymoritz.de -Type A
Resolve-DnsName ns.amsterdam.onlymoritz.de -Type AAAA
Resolve-DnsName example.org -Type A -Server ns.amsterdam.onlymoritz.de -DnsOnly -NoHostsFile -TcpOnly
```

Replace the value after `-Server` with either VPS IP to test that address directly. `-TcpOnly` avoids relying on Windows DNS Cookie support.
