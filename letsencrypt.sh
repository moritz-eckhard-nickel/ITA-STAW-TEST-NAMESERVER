#!/usr/bin/env bash
set -Eeuo pipefail

domain=ns.amsterdam.onlymoritz.de
email=moritz@onlymoritz.de
site=/etc/nginx/conf.d/it26-nameserver.conf
tls_dir=/etc/nginx/it26-tls.d
tls=$tls_dir/https.conf
webroot=/var/lib/letsencrypt-it26
lineage=/etc/letsencrypt/live/$domain
hook=/etc/letsencrypt/renewal-hooks/deploy/it26-nginx

if ((EUID != 0)); then
    echo 'Run as root: sudo bash letsencrypt.sh' >&2
    exit 1
fi
if [[ ! -f $site || -L $site ]] || ! systemctl is-active --quiet nginx; then
    echo 'Run install.sh first and verify Nginx is running.' >&2
    exit 1
fi

exec 9>/run/lock/it26-nameserver-install.lock
flock -n 9 || { echo 'Another installer is already running.' >&2; exit 1; }

work=$(mktemp -d)
paths=("$site" "$tls" "$hook")
changed=0
cleanup() {
    local status=$? i
    trap - EXIT
    set +e
    if ((changed)); then
        for i in "${!paths[@]}"; do
            if [[ -f $work/backup-$i ]]; then
                cp -a --remove-destination "$work/backup-$i" "${paths[i]}"
            else
                rm -f -- "${paths[i]}"
            fi
        done
        nginx -t && systemctl reload nginx
    fi
    rm -rf -- "$work"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

export DEBIAN_FRONTEND=noninteractive
if ! command -v certbot >/dev/null; then
    apt-get -o APT::Update::Error-Mode=any update
    apt-get install -y --no-install-recommends certbot
fi

for i in "${!paths[@]}"; do
    if [[ -L ${paths[i]} || ( -e ${paths[i]} && ! -f ${paths[i]} ) ]]; then
        echo "Expected a regular file at ${paths[i]}." >&2
        exit 1
    fi
    if [[ -f ${paths[i]} ]]; then cp -a -- "${paths[i]}" "$work/backup-$i"; fi
done
install -d -m 0755 "$tls_dir" "$webroot/.well-known/acme-challenge" "$(dirname "$hook")"

# Migrate Nginx configurations created by older releases of install.sh.
python3 - "$site" >"$work/site.conf" <<'PYTHON'
from pathlib import Path
import sys

site = Path(sys.argv[1]).read_text()
include = "    include /etc/nginx/it26-tls.d/*.conf;"
if include not in site:
    anchor = "    location = / {"
    if site.count(anchor) != 1:
        sys.exit("Cannot identify the managed Nginx greeting. Rerun the latest install.sh.")
    site = site.replace(anchor, include + """
    location ^~ /.well-known/acme-challenge/ {
        root /var/lib/letsencrypt-it26;
        try_files $uri =404;
    }
""" + anchor, 1)
sys.stdout.write(site)
PYTHON

changed=1
install -m 0644 "$work/site.conf" "$site"
nginx -t
systemctl reload nginx

certbot certonly --webroot --webroot-path "$webroot" --cert-name "$domain" \
    --domain "$domain" --email "$email" --agree-tos --non-interactive --keep-until-expiring

cat >"$work/https.conf" <<NGINX
listen 443 ssl;
listen [::]:443 ssl;
ssl_certificate $lineage/fullchain.pem;
ssl_certificate_key $lineage/privkey.pem;
ssl_protocols TLSv1.2 TLSv1.3;
NGINX
cat >"$work/renew-hook" <<'HOOK'
#!/bin/sh
set -eu
[ "${RENEWED_LINEAGE:-}" = /etc/letsencrypt/live/ns.amsterdam.onlymoritz.de ] || exit 0
nginx -t
systemctl reload nginx
HOOK
install -m 0644 "$work/https.conf" "$tls"
install -m 0755 "$work/renew-hook" "$hook"
nginx -t
systemctl reload nginx
systemctl enable --now certbot.timer

page=$(curl --noproxy '*' -fsS --max-time 10 --resolve "$domain:443:127.0.0.1" "https://$domain/")
[[ $page == *'Wer das liest ist Geflagmeiert!'* ]] || { echo 'HTTPS greeting check failed.' >&2; exit 1; }
changed=0
printf 'HTTPS is ready at https://%s/\n' "$domain"
