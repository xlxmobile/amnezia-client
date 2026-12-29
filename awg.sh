#!/bin/bash
set -euo pipefail
umask 077

DIR=${AWG_DIR:-/opt/awg-server}
IMAGE=amneziavpn/amneziawg-go:3.1.20261221
NAME=awg-server
NET=10.213.77

tool() { docker run --rm -i --entrypoint awg "$IMAGE" "$@"; }

init() {
  local host=${1:?用法: awg.sh init 服务器公网IP [UDP端口]}
  local port=${2:-$((RANDOM % 20000 + 30000))}
  [ ! -e "$DIR/awg0.conf" ] || { echo "$DIR/awg0.conf 已存在，停止以免覆盖密钥"; exit 1; }
  mkdir -p "$DIR/clients"

  local key
  key=$(tool genkey)
  tool pubkey <<<"$key" >"$DIR/server.pub"
  echo "$host:$port" >"$DIR/endpoint"

  cat >"$DIR/params" <<EOF
Jc = 5
Jmin = 10
Jmax = 50
S1 = 12
S2 = 12
S3 = 12
S4 = 12
H1 = 1
H2 = 2
H3 = 3
H4 = 4
HeaderProtectionKey = $(tool genkey)
RekeyAfterTime = 100-120
RekeyTimeout = 3-7
RejectAfterTime = 150-180
KeepaliveTimeout = 5-15
MaxHandshakeAttempts = 15-20
RandomTrailers = on
DisableCookies = on
EOF

  cat >"$DIR/awg0.conf" <<EOF
[Interface]
PrivateKey = $key
Address = $NET.1/24
ListenPort = $port
MTU = 1280
$(cat "$DIR/params")
PostUp = iptables -t nat -A POSTROUTING -s $NET.0/24 ! -o awg0 -j MASQUERADE
EOF

  docker run -d --name "$NAME" --init --restart unless-stopped \
    --cap-add NET_ADMIN --device /dev/net/tun \
    --sysctl net.ipv4.ip_forward=1 \
    -p "$port:$port/udp" -v "$DIR:/conf" \
    --entrypoint bash "$IMAGE" \
    -c 'awg-quick up /conf/awg0.conf && exec tail -f /dev/null' >/dev/null
  echo "服务端已启动，请放行 UDP $port"
}

add() {
  local client=${1:?用法: awg.sh add 设备名}
  [[ $client =~ ^[a-zA-Z0-9_-]+$ ]] || { echo "设备名只能用字母、数字、- 和 _"; exit 1; }
  local file="$DIR/clients/$client.conf"
  [ ! -e "$file" ] || { echo "$file 已存在"; exit 1; }

  local n=2
  while grep -q "^AllowedIPs = $NET.$n/32$" "$DIR/awg0.conf"; do n=$((n + 1)); done
  [ "$n" -le 254 ] || { echo "地址已用完"; exit 1; }

  local key psk pub
  key=$(tool genkey)
  psk=$(tool genpsk)
  pub=$(tool pubkey <<<"$key")

  cat >"$file" <<EOF
[Interface]
PrivateKey = $key
Address = $NET.$n/32
DNS = 1.1.1.1, 8.8.8.8
MTU = 1280
$(cat "$DIR/params")

[Peer]
PublicKey = $(cat "$DIR/server.pub")
PresharedKey = $psk
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = $(cat "$DIR/endpoint")
PersistentKeepalive = 25-35
EOF

  cat >>"$DIR/awg0.conf" <<EOF

[Peer]
# $client
PublicKey = $pub
PresharedKey = $psk
AllowedIPs = $NET.$n/32
EOF

  local id
  id=$(docker ps -q -f "name=^$NAME" | head -1)
  [ -n "$id" ] || { echo "容器 $NAME 没有运行，设备已登记，启动容器后生效"; exit 1; }
  docker exec "$id" bash -c 'awg syncconf awg0 <(awg-quick strip /conf/awg0.conf)'
  echo "客户端配置: $file"
}

qr() {
  local file="$DIR/clients/${1:?用法: awg.sh qr 设备名}.conf"
  [ -f "$file" ] || { echo "$file 不存在"; exit 1; }
  docker run --rm -i alpine:3.19 sh -c \
    'apk add -q --no-cache libqrencode-tools && qrencode -t ansiutf8 -l L' <"$file"
}

case ${1:-} in
  init) shift; init "$@" ;;
  add) shift; add "$@" ;;
  qr) shift; qr "$@" ;;
  *) echo "用法: awg.sh init 服务器公网IP [UDP端口] | awg.sh add 设备名 | awg.sh qr 设备名"; exit 1 ;;
esac
