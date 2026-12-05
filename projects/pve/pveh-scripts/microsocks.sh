#!/usr/bin/env bash
set -euo pipefail
--- Cấu hình mặc định (có thể chỉnh trước khi chạy) ---
CTID="${CTID:-}"
HOSTNAME="${HOSTNAME:-microsocks-proxy}"
STORAGE="${STORAGE:-local-lvm}"
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-local}"
CORES="${CORES:-1}"
MEMORY="${MEMORY:-128}"
SWAP="${SWAP:-64}"
BRIDGE="${BRIDGE:-vmbr0}"
GATEWAY="${GATEWAY:-10.0.0.1}"
CIDR_MASK="${CIDR_MASK:-24}"
PROXY_USER="${PROXY_USER:-user1}"
PROXY_PASS="${PROXY_PASS:-user1}"
Danh sách cặp: "IP_LAN:PORT" cách nhau bởi dấu cách
ENDPOINTS="${ENDPOINTS:-10.0.0.51:1081 10.0.0.52:1082}"

if [[ -z "$CTID" ]]; then
CTID=$(pvesh get /cluster/nextid)
fi

echo "==> Đang kiểm tra template Alpine trên PVE..."
pveam update >/dev/null
TEMPLATE=$(pveam available --section system | awk '/alpine-3./ {print $2}' | sort -V | tail -n1)
if [[ -z "$TEMPLATE" ]]; then
echo "Không tìm thấy template Alpine tự động. Vui lòng tải template Alpine trên PVE trước."
exit 1
fi

if ! pveam list "$TEMPLATE_STORAGE" | grep -q "$TEMPLATE"; then
echo "==> Đang tải $TEMPLATE vào $TEMPLATE_STORAGE..."
pveam download "$TEMPLATE_STORAGE" "$TEMPLATE"
fi
Tách IP đầu tiên làm IP chính khi tạo CT
FIRST_EP="${ENDPOINTS%% }"
FIRST_IP="${FIRST_EP%%:}"

echo "==> Đang tạo LXC CTID=$CTID ($HOSTNAME) với IP $FIRST_IP/$CIDR_MASK..."
pct create "$CTID" "$TEMPLATE_STORAGE:vztmpl/$TEMPLATE" 
--hostname "$HOSTNAME" 
--cores "$CORES" 
--memory "$MEMORY" 
--swap "$SWAP" 
--storage "$STORAGE" 
--net0 "name=eth0,bridge=$BRIDGE,ip=$FIRST_IP/$CIDR_MASK,gw=$GATEWAY" 
--unprivileged 1 
--features nesting=1 
--onboot 1 
--start 1

echo "==> Chờ LXC khởi động và có mạng..."
sleep 3
for _ in $(seq 1 15); do
if pct exec "$CTID" -- ping -c 1 -W 2 1.1.1.1 >/dev/null 2>&1; then
break
fi
sleep 2
done

echo "==> Gán thêm các IP nội bộ (nếu có)..."
for ep in $ENDPOINTS; do
ip="${ep%%:*}"
if [[ "$ip" != "$FIRST_IP" ]]; then
pct exec "$CTID" -- ip addr add "$ip/$CIDR_MASK" dev eth0 2>/dev/null || true
fi
done

echo "==> Cài đặt microsocks và tạo dịch vụ tự chạy..."
pct exec "$CTID" -- sh -c "apk update && apk add --no-cache microsocks"

pct exec "$CTID" -- sh -c "cat << 'EOF' > /etc/init.d/microsocks
#!/sbin/openrc-run

name="microsocks"
description="Multi-port SOCKS5 proxy instances"

depend() {
need net
after firewall
}

start() {
local idx=1
for ep in ${ENDPOINTS}; do
local ip="${ep%%:}"
local port="${ep##:}"
ebegin "Starting microsocks instance #${idx} on ${ip}:${port}"
start-stop-daemon --start --background --make-pidfile 
--pidfile "/run/microsocks_${idx}.pid" 
--exec /usr/bin/microsocks -- -q -i "$ip" -p "$port" -u "{PROXY_USER}\" -P \"{PROXY_PASS}"
eend $?
idx=$((idx + 1))
done
}

stop() {
local idx=1
for ep in ${ENDPOINTS}; do
if [ -f "/run/microsocks_${idx}.pid" ]; then
ebegin "Stopping microsocks instance #${idx}"
start-stop-daemon --stop --pidfile "/run/microsocks_${idx}.pid" --retry 5
rm -f "/run/microsocks_${idx}.pid"
eend $?
fi
idx=$((idx + 1))
done
}
EOF
chmod +x /etc/init.d/microsocks
rc-update add microsocks default
/etc/init.d/microsocks restart"

echo ""
echo "=========================================="
echo "HOÀN TẤT! LXC CTID: $CTID"
echo "Danh sách proxy SOCKS5:"
for ep in $ENDPOINTS; do
ip="${ep%%:}"
port="${ep##:}"
echo "  socks5://$PROXY_USER:$PROXY_PASS@$ip:$port"
done
echo "=========================================="
