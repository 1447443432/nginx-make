#!/usr/bin/env bash
set -euo pipefail

package=$(realpath "${1:?Usage: bash verify-nginx-connect.sh /path/to/nginx-VERSION-glibcVERSION-ARCH.tar.gz}")
package_name=$(basename "$package")
read -r expected_digest expected_name < "${package}.sha256"
digest_line=$(cd "$(dirname "$package")" && sha256sum -- "$package_name")
digest=${digest_line%% *}
printf '%s SHA256: %s\n' "$package_name" "$digest"
if [[ "${expected_name#\*}" != "$package_name" || "$digest" != "$expected_digest" ]]; then
    printf 'The package does not match its SHA256 file.\n' >&2
    exit 1
fi
case "$digest" in
    22da13a98123d7491120692f5df51258e0b7cfe4e639fac6f16e7eb164711e55|8664f70d43a684458ebb7a01c6f54f6646c3f9ae622b458cc9de18306ad68409)
        printf 'This is the previous Release package, without the CONNECT fix. Download the current package and SHA256 file together.\n' >&2
        exit 1
        ;;
esac

case "$(uname -m)" in
    x86_64) arch=amd64 ;;
    aarch64) arch=arm64 ;;
    *) printf 'Unsupported architecture: %s\n' "$(uname -m)" >&2; exit 1 ;;
esac
[[ "$package_name" =~ ^nginx-(1\.30\.8|1\.31\.[0-9]+)-glibc[0-9]+\.[0-9]+-${arch}\.tar\.gz$ ]] || {
    printf 'Expected a Linux nginx 1.30.8 or 1.31.x package for %s\n' "$arch" >&2
    exit 1
}
package_version=${BASH_REMATCH[1]}

work=$(mktemp -d)
proxy_port=${NGINX_CONNECT_PROXY_PORT:-13128}
disabled_port=${NGINX_CONNECT_DISABLED_PORT:-13129}
tls_port=${NGINX_CONNECT_TLS_PORT:-19443}
for port in "$proxy_port" "$disabled_port" "$tls_port"; do
    [[ "$port" =~ ^[0-9]{4,5}$ ]] && (( 10#$port >= 1024 && 10#$port <= 65535 )) || {
        printf 'Invalid test port: %s\n' "$port" >&2
        exit 1
    }
done
if [[ "$proxy_port" == "$disabled_port" || "$proxy_port" == "$tls_port" || "$disabled_port" == "$tls_port" ]]; then
    printf 'The three test listeners must use different ports.\n' >&2
    exit 1
fi

cleanup() {
    local status=$?
    if [[ -n "${nginx_pid:-}" ]] && jobs -pr | grep -Fxq -- "$nginx_pid"; then
        kill "$nginx_pid" 2>/dev/null || true
        wait "$nginx_pid" 2>/dev/null || true
    fi
    if (( status != 0 )); then
        for log in "$work/connect-curl.log" "$work/nginx/logs/error.log" "$work/nginx/logs/connect-access.log"; do
            if [[ -s "$log" ]]; then
                printf '\n--- %s ---\n' "$log" >&2
                tail -n 30 "$log" >&2 || true
            fi
        done
    fi
    printf 'Test files: %s\n' "$work"
}
trap cleanup EXIT

tar -xzf "$package" -C "$work"
prefix="$work/nginx"
nginx="$prefix/sbin/nginx"
version_info=$("$nginx" -V 2>&1)
printf '%s\n' "$version_info"
if [[ "${version_info%%$'\n'*}" != "nginx version: nginx/$package_version" ]]; then
    printf 'The embedded nginx version does not match %s.\n' "$package_name" >&2
    exit 1
fi

cat > "$work/cert.cnf" <<'EOF'
[req]
distinguished_name = dn
prompt = no
x509_extensions = ext
[dn]
CN = 127.0.0.1
[ext]
subjectAltName = IP:127.0.0.1
EOF
if ! openssl req -x509 -newkey rsa:2048 -nodes -days 1 -config "$work/cert.cnf" \
    -keyout "$work/tls.key" -out "$work/tls.crt" 2>"$work/certificate.log"; then
    cat "$work/certificate.log" >&2
    exit 1
fi
probe_id="nginx-connect-${work##*/}"

cat > "$prefix/conf/connect-test.conf" <<EOF
daemon off;
master_process off;
pid logs/connect-test.pid;
error_log logs/error.log info;
events {}
http {
    log_format connect_test '\$server_port "\$request" \$status';
    access_log logs/connect-access.log connect_test;
    server {
        listen 127.0.0.1:$proxy_port;
        proxy_connect;
        proxy_connect_allow $tls_port;
        location / { return 200 "$probe_id"; }
    }
    server {
        listen 127.0.0.1:$disabled_port;
        location / { return 200 "$probe_id"; }
    }
    server {
        listen 127.0.0.1:$tls_port ssl;
        ssl_certificate "$work/tls.crt";
        ssl_certificate_key "$work/tls.key";
        location / { return 200 "$probe_id"; }
    }
}
EOF
"$nginx" -p "$prefix/" -c conf/connect-test.conf -t
"$nginx" -p "$prefix/" -c conf/connect-test.conf &
nginx_pid=$!

target="https://127.0.0.1:$tls_port/"
ready=false
for attempt in {1..30}; do
    if ! kill -0 "$nginx_pid" 2>/dev/null; then
        printf 'The candidate nginx exited during startup.\n' >&2
        exit 1
    fi
    if [[ $(curl -q -fs --noproxy '*' --max-time 1 --cacert "$work/tls.crt" "$target") == "$probe_id" &&
          $(curl -q -fs --noproxy '*' --max-time 1 "http://127.0.0.1:$proxy_port/") == "$probe_id" &&
          $(curl -q -fs --noproxy '*' --max-time 1 "http://127.0.0.1:$disabled_port/") == "$probe_id" ]]; then
        ready=true
        break
    fi
    sleep 0.2
done
if [[ "$ready" != true ]]; then
    printf 'The candidate nginx did not answer on all three test ports.\n' >&2
    exit 1
fi

actual=$(curl -q -svS --noproxy '' --max-time 8 --proxy "http://127.0.0.1:$proxy_port" \
    --cacert "$work/tls.crt" -o "$work/response.html" \
    -w '%{http_connect} %{http_code} %{ssl_verify_result}' "$target" 2>"$work/connect-curl.log")
printf 'CONNECT status, origin status, TLS verification result: %s\n' "$actual"
[[ "$actual" == '200 200 0' ]]
[[ $(cat "$work/response.html") == "$probe_id" ]]

actual=$(curl -q -s --noproxy '' --max-time 5 --proxy "http://127.0.0.1:$disabled_port" \
    -o /dev/null -w '%{http_connect}' "$target" || true)
printf 'CONNECT status on listener without proxy_connect: %s\n' "$actual"
[[ "$actual" == 405 ]]
printf '\nPASS：CONNECT 隧道、HTTPS 响应、TLS 证书校验和 405 对照检查均通过。\n'
