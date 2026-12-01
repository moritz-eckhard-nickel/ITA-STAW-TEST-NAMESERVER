#!/usr/bin/env bash
set -Eeuo pipefail

hostname=ns.amsterdam.onlymoritz.de

usage() {
    cat <<'HELP'
Usage:
  sudo ./install.sh [--ipv4 VPS_IPV4] [--ipv6 VPS_IPV6]

Public addresses are detected on the VPS. Override either address if necessary.
Use a dedicated Debian 13 or Ubuntu 26.04 VPS with systemd. The installer prints DNS records and
firewall rules.
HELP
}

ipv4=''
ipv6=''
while (($#)); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --ipv4|--ipv6)
            if (($# < 2)) || [[ -z $2 || $2 == -* ]]; then usage >&2; exit 2; fi
            if [[ $1 == --ipv4 ]]; then ipv4=$2; else ipv6=$2; fi
            shift 2 ;;
        *) usage >&2; exit 2 ;;
    esac
done

if ((EUID != 0)); then
    echo 'Run the installer as root (sudo).' >&2
    exit 1
fi

# shellcheck source=/dev/null
. /etc/os-release
case "$ID:$VERSION_ID" in
    debian:13|ubuntu:26.04) ;;
    *) echo "Unsupported distribution: $ID $VERSION_ID" >&2; exit 1 ;;
esac
if [[ $(ps -p 1 -o comm=) != systemd ]]; then
    echo 'The VPS must be booted with systemd.' >&2
    exit 1
fi

exec 9>/run/lock/it26-nameserver-install.lock
flock -n 9 || { echo 'Another installer is already running.' >&2; exit 1; }
work=$(mktemp -d)
applying=0
hostname_changed=0
was_active=()
paths=(
    /etc/unbound/unbound.conf.d/it26-nameserver.conf
    /etc/systemd/system/unbound.service.d/it26-network.conf
    /etc/nginx/conf.d/it26-nameserver.conf
    /etc/systemd/timesyncd.conf.d/90-it26-nameserver.conf
)
services=(unbound nginx systemd-timesyncd)

cleanup() {
    local status=$? i
    trap - EXIT
    set +e
    if ((applying)); then
        echo 'Setup failed. Restoring the previous service configuration.' >&2
        for i in "${!paths[@]}"; do
            if [[ -e $work/backup-$i ]]; then
                cp -a --remove-destination "$work/backup-$i" "${paths[i]}"
            else
                rm -f -- "${paths[i]}"
            fi
        done
        if ((hostname_changed)); then
            cat "$work/hosts.backup" >/etc/hosts
            hostnamectl --static set-hostname "$previous_static_hostname"
            hostnamectl --transient set-hostname "$previous_runtime_hostname"
        fi
        systemctl daemon-reload
        for i in "${!services[@]}"; do
            if [[ ${was_active[i]} == yes ]]; then
                systemctl restart "${services[i]}"
            else
                systemctl stop "${services[i]}"
            fi
        done
    fi
    rm -rf -- "$work"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

python3 - "$ipv4" "$ipv6" >"$work/addresses" <<'PYTHON'
import ipaddress
import json
import subprocess
import sys


def ip_json(*args):
    result = subprocess.run(['ip', '-j', *args], capture_output=True, check=True)
    return json.loads(result.stdout)


try:
    assigned = set()
    for iface in ip_json('address', 'show', 'up'):
        for info in iface.get('addr_info', []):
            if info.get('scope') != 'global' or any(
                info.get(flag) for flag in ('tentative', 'dadfailed', 'deprecated', 'temporary')
            ):
                continue
            address = ipaddress.ip_address(info['local'])
            if address.is_global and not address.is_multicast:
                assigned.add(address)

    for value, version, upstream in zip(
        sys.argv[1:], (4, 6), ('1.1.1.1', '2606:4700:4700::1111')
    ):
        candidates = {address for address in assigned if address.version == version}
        if value:
            address = ipaddress.ip_address(value)
            if address not in candidates:
                raise ValueError(f'{value} must be a public IPv{version} address assigned to the VPS')
        elif len(candidates) == 1:
            address, = candidates
        else:
            route = subprocess.run(
                ['ip', '-j', f'-{version}', 'route', 'get', upstream],
                capture_output=True,
            )
            source = json.loads(route.stdout)[0].get('prefsrc') if route.returncode == 0 else None
            address = ipaddress.ip_address(source) if source else None
            if address not in candidates:
                raise ValueError(
                    f'Cannot detect one public IPv{version} address. Check the VPS network '
                    f'configuration or specify --ipv{version} for an assigned public address.'
                )
        print(address)
except (ValueError, subprocess.CalledProcessError) as error:
    sys.exit(str(error))
PYTHON
mapfile -t addresses <"$work/addresses"
ipv4=${addresses[0]}
ipv6=${addresses[1]}

export DEBIAN_FRONTEND=noninteractive
apt-get -o APT::Update::Error-Mode=any update
apt-get install -y --no-install-recommends unbound nginx dns-root-data bind9-dnsutils curl ca-certificates systemd-timesyncd

cat >"$work/unbound.conf" <<DNS
server:
    interface: 127.0.0.1
    interface: ::1
    interface: $ipv4
    interface: $ipv6
    port: 53
    do-ip4: yes
    do-ip6: yes
    do-udp: yes
    do-tcp: yes
    access-control: 0.0.0.0/0 allow_cookie
    access-control: ::/0 allow_cookie
    access-control: 127.0.0.1/32 allow
    access-control: ::1/128 allow
    verbosity: 1
    log-queries: no
    log-replies: no
    log-tag-queryreply: no
    hide-identity: yes
    hide-version: yes
    edns-buffer-size: 1232
    answer-cookie: yes
    ip-ratelimit: 10
    ip-ratelimit-cookie: 10
    ip-ratelimit-factor: 0
    deny-any: yes
    num-threads: 1
    msg-cache-size: 16m
    rrset-cache-size: 32m
    ip-ratelimit-size: 4m
    unwanted-reply-threshold: 10000
    ratelimit: 100
    ratelimit-factor: 0
    prefetch: yes
    tls-cert-bundle: /etc/ssl/certs/ca-certificates.crt
DNS
cat >>"$work/unbound.conf" <<'DNS'
forward-zone:
    name: "."
    forward-tls-upstream: yes
    forward-first: no
    forward-addr: 1.1.1.1@853#cloudflare-dns.com
    forward-addr: 1.0.0.1@853#cloudflare-dns.com
DNS
cat >"$work/network.conf" <<'UNIT'
[Unit]
Wants=network-online.target
After=network-online.target
UNIT
cat >"$work/timesyncd.conf" <<'TIME'
[Time]
NTP=
NTP=1.ntp.moritzlabs.de 2.ntp.moritzlabs.de
FallbackNTP=
TIME
cat >"$work/nginx.conf" <<WEB
server {
    listen $ipv4:80 default_server;
    listen [$ipv6]:80 default_server;
    server_name $hostname $ipv4 [$ipv6];
    access_log off;
    error_log /dev/null;
    server_tokens off;
    default_type text/html;
    charset utf-8;
    add_header X-Content-Type-Options nosniff always;
    include /etc/nginx/it26-tls.d/*.conf;
    location ^~ /.well-known/acme-challenge/ {
        root /var/lib/letsencrypt-it26;
        try_files \$uri =404;
    }
    location = / {
        return 200 '<!doctype html><html lang="de"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>IT26 Nameserver</title><style>body{margin:0;min-height:100vh;min-height:100svh;display:grid;place-items:center;background:#f4f7fb;color:#14243b;font-family:system-ui,sans-serif}h1{max-width:22ch;margin:0;overflow-wrap:anywhere;font-size:clamp(2rem,7vw,6rem);line-height:1.15}main{padding:1rem;text-align:center}p{margin:1rem 0 0;font-size:clamp(.875rem,2vw,1.125rem)}</style><main><h1>hallo, ich bin ein nameserver für IT26 der STAW :)</h1><p>Wer das liest ist Geflagmeiert!</p></main></html>';
    }
    location / { return 404; }
}
WEB

for i in "${!paths[@]}"; do
    if [[ -L ${paths[i]} ]]; then
        echo "Refusing to overwrite symbolic link ${paths[i]}." >&2
        exit 1
    fi
    if [[ -e ${paths[i]} ]]; then cp -a -- "${paths[i]}" "$work/backup-$i"; fi
done
previous_static_hostname=$(hostnamectl --static)
previous_runtime_hostname=$(cat /proc/sys/kernel/hostname)
for service in "${services[@]}"; do
    if systemctl is-active --quiet "$service"; then was_active+=(yes); else was_active+=(no); fi
done
applying=1
install -d -m 0755 /etc/systemd/system/unbound.service.d /etc/systemd/timesyncd.conf.d
install -m 0644 "$work/unbound.conf" "${paths[0]}"
install -m 0644 "$work/network.conf" "${paths[1]}"
install -m 0644 "$work/nginx.conf" "${paths[2]}"
install -m 0644 "$work/timesyncd.conf" "${paths[3]}"
unbound-checkconf
nginx -t
systemctl daemon-reload
systemctl restart systemd-timesyncd unbound nginx

for resolver in "$ipv4" "$ipv6"; do
    for transport in +notcp +tcp; do
        # Probe the public ACL, including the cookie exchange on UDP.
        answer=$(dig -b "$resolver" "@$resolver" cloudflare.com. A "$transport" \
            +cookie +ignore +adflag +tries=2 +time=5)
        if ! grep -Eq '^;; flags:.*[[:space:]]ad[[:space:];]' <<<"$answer" ||
            ! grep -Eq '^cloudflare\.com\.[[:space:]]+[0-9]+[[:space:]]+IN[[:space:]]+A[[:space:]]' <<<"$answer"; then
            printf 'DNS smoke test failed on %s (%s). Check outbound TCP 853.\n%s\n' "$resolver" "$transport" "$answer" >&2
            exit 1
        fi
    done
done
for address in "$ipv4" "[$ipv6]"; do
    page=$(curl --noproxy '*' -fsS --max-time 5 --resolve "$hostname:80:$address" "http://$hostname/")
    if [[ $page != *'hallo, ich bin ein nameserver für IT26 der STAW :)'* ||
          $page != *'Wer das liest ist Geflagmeiert!'* ]]; then
        echo "HTTP smoke test failed on $address." >&2
        exit 1
    fi
done
systemctl is-active --quiet systemd-timesyncd

# Preserve provider-managed entries and only replace our own mapping on reruns.
cp -- /etc/hosts "$work/hosts.backup"
{
    printf '127.0.1.1 %s # IT26 nameserver\n' "$hostname"
    sed '/ # IT26 nameserver$/d' "$work/hosts.backup"
} >"$work/hosts"
hostname_changed=1
cat "$work/hosts" >/etc/hosts
hostnamectl --static --transient set-hostname "$hostname"
test "$(hostnamectl --static)" = "$hostname"
test "$(cat /proc/sys/kernel/hostname)" = "$hostname"
systemctl enable unbound nginx systemd-timesyncd
applying=0

cat <<RECORDS

Create these records in the onlymoritz.de DNS zone (DNS-only, without an HTTP proxy):

  Name          Type  TTL  Value
  ns.amsterdam  A     300  $ipv4
  ns.amsterdam  AAAA  300  $ipv6

System hostname: $hostname
Website: http://$hostname/
Client DNS IPv4: $ipv4
Client DNS IPv6: $ipv6
Use the IPs directly as custom DNS servers on the classroom devices.

VPS/provider firewall (keep the existing SSH rules):
  Inbound TCP 80 and UDP/TCP 53 from any IPv4/IPv6 address.
  Outbound TCP 853 to 1.1.1.1 and 1.0.0.1, and UDP 123 to the configured time servers.

Public UDP DNS uses DNS Cookies. Clients without a cookie can use TCP.
Queries are limited to approximately 10 per second per source IP.
Check clock synchronization with: timedatectl timesync-status

Local HTTP and DNS checks passed on IPv4 and IPv6. After adding the records and
firewall rules, verify from an external network with:
  dig @$ipv4 example.org A +cookie
  dig @$ipv6 example.org A +tcp
RECORDS
