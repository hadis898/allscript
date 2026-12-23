#!/usr/bin/env bash
# ============================================================
# relay.sh — 一键 TCP 中转（美国机 -> 韩国机）
# 带交互菜单，也可以命令行直接传参
#
# 用法:
#   bash relay.sh                       # 打开管理菜单
#   bash relay.sh <目标IP> <目标端口> [本机监听端口]   # 直接应用
#   bash relay.sh --remove              # 卸载全部规则与服务
#   bash relay.sh --status              # 非交互查看状态
#   bash relay.sh --test                # 非交互测试连通性
#   FORCE=1 bash relay.sh ...           # 端口被占时强制覆盖
# ============================================================
set -euo pipefail

TAG="relay-main"
CONF="/etc/relay.conf"
REAPPLY="/usr/local/bin/relay-reapply.sh"
UNIT="/etc/systemd/system/relay-reapply.service"

die() { echo "[x] $*" >&2; exit 1; }

[[ ${EUID:-$(id -u)} -eq 0 ]] || die "需要 root 运行"

# 自动安装缺失依赖（Debian / Ubuntu）
APT_UPDATED=0
ensure_deps() {
  local missing=()
  command -v iptables >/dev/null 2>&1 || missing+=(iptables)
  command -v ip >/dev/null 2>&1 || missing+=(iproute2)

  if [[ ${#missing[@]} -gt 0 ]]; then
    echo "[i] 缺少 ${missing[*]}，尝试自动安装..."
    if command -v apt-get >/dev/null 2>&1; then
      if [[ "$APT_UPDATED" -eq 0 ]]; then
        DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
        APT_UPDATED=1
      fi
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}" >/dev/null 2>&1 || true
    fi
  fi

  command -v iptables >/dev/null 2>&1 || die "iptables 未安装且自动安装失败；手动执行: apt update && apt install -y iptables"

  # 顺带装持久化工具；装不上也不影响（开机自愈服务会重新落规则）
  if [[ ${#missing[@]} -gt 0 ]] && ! command -v netfilter-persistent >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq iptables-persistent >/dev/null 2>&1 || true
  fi
}

# 取本机公网 IPv4：依次试几个接口，都失败则用默认路由源地址兜底
get_pub_ip() {
  local ip=""
  local url
  for url in https://ifconfig.me https://api.ip.sb/ip https://icanhazip.com; do
    ip="$(curl -4 -fsS --max-time 4 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then echo "$ip"; return 0; fi
  done
  ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' || true)"
  if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then echo "$ip"; fi
  return 0
}

# 目标填域名时解析成 IPv4（iptables 的 DNAT 只认 IP）
resolve_ipv4() {
  local target="$1" resolved=""
  if [[ "$target" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then echo "$target"; return 0; fi
  resolved="$(getent ahostsv4 "$target" 2>/dev/null | awk 'NR==1{print $1}' || true)"
  if [[ -z "$resolved" ]]; then echo "$target"; return 1; fi
  echo "$resolved"
}

# 网卡上绑定的 IPv4（入站地址）；存在 WARP/透明代理时它和出口 IP 不是一个
get_iface_ip() {
  local iface="$1" ip=""
  ip="$(ip -4 -o addr show dev "$iface" 2>/dev/null | awk 'NR==1{sub(/\/.*/,"",$4); print $4}' || true)"
  echo "$ip"
}

# 本机端口是否已被监听（占用时 DNAT 会抢占该端口，原服务收不到包）
port_in_use() {
  local port="$1"
  command -v ss >/dev/null 2>&1 || return 1
  ss -lntH 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]${port}$"
}

# 删除本脚本上次留下的规则（按 comment 标签匹配，幂等）
del_tagged() {
  local table="$1" chain="$2" line
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    eval "iptables -t '$table' -D ${line#-A }" 2>/dev/null || true
  done < <(iptables -t "$table" -S "$chain" 2>/dev/null | grep -E -- "--comment \"?${TAG}\"?" || true)
}

save_rules() {
  mkdir -p /etc/iptables
  if command -v netfilter-persistent >/dev/null 2>&1; then
    netfilter-persistent save >/dev/null 2>&1 || true
  fi
  iptables-save > /etc/iptables/rules.v4 2>/dev/null || true
}

# ---------------- 应用中转 ----------------
apply_relay() {
  local tip="$1" tport="$2" rport="$3"

  ensure_deps

  [[ -n "$tip" && -n "$tport" ]] || die "目标 IP / 端口不能为空"
  [[ "$tport" =~ ^[0-9]+$ && "$rport" =~ ^[0-9]+$ ]] || die "端口必须是数字"
  (( tport >= 1 && tport <= 65535 && rport >= 1 && rport <= 65535 )) || die "端口超出 1-65535"

  # 目标支持写域名，解析成 IPv4 再进 DNAT
  local real_ip
  real_ip="$(resolve_ipv4 "$tip")" || die "目标地址无法解析: $tip"
  if [[ "$real_ip" != "$tip" ]]; then
    echo "[i] 目标域名 $tip 解析为 $real_ip"
    tip="$real_ip"
  fi
  [[ "$tip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "目标 IP 格式不对: $tip"

  # 本机端口被别的服务占着时提醒（DNAT 会抢走该端口的入站流量）
  if port_in_use "$rport" && [[ "${FORCE:-0}" != "1" ]]; then
    die "本机端口 $rport 已被占用；换个端口，或 FORCE=1 bash relay.sh ... 强制覆盖"
  fi

  local iface="${IFACE:-$(ip -4 route show default | awk '{print $5}' | head -1)}"
  [[ -n "$iface" ]] || die "找不到默认网卡"

  echo "[i] 网卡=$iface   监听 :$rport  ->  ${tip}:${tport}"

  # 1) 内核转发
  sysctl -qw net.ipv4.ip_forward=1
  grep -q '^net\.ipv4\.ip_forward=1' /etc/sysctl.conf 2>/dev/null || echo 'net.ipv4.ip_forward=1' >> /etc/sysctl.conf

  # 2) 删旧规则（换 IP / 端口直接重跑即可）
  del_tagged nat PREROUTING
  del_tagged nat POSTROUTING
  del_tagged filter FORWARD

  # 3) 写入新规则
  iptables -t nat -A PREROUTING -i "$iface" -p tcp --dport "$rport" \
    -m comment --comment "$TAG" -j DNAT --to-destination "${tip}:${tport}"
  iptables -t nat -A POSTROUTING -o "$iface" -p tcp -d "$tip" --dport "$tport" \
    -m comment --comment "$TAG" -j MASQUERADE

  # FORWARD 必须插到最前：Docker 会把 FORWARD 默认策略设成 DROP
  iptables -I FORWARD 1 -p tcp -d "$tip" --dport "$tport" \
    -m comment --comment "$TAG" -j ACCEPT
  iptables -I FORWARD 1 -p tcp -s "$tip" --sport "$tport" \
    -m comment --comment "$TAG" -j ACCEPT

  # 4) ufw 若启用则放行
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow "${rport}/tcp" >/dev/null 2>&1 || true
  fi

  # 5) 保存配置并持久化
  umask 077
  cat > "$CONF" <<CONF_EOF
TARGET_IP=$tip
TARGET_PORT=$tport
RELAY_PORT=$rport
IFACE=$iface
CONF_EOF

  save_rules

  # 6) 开机自愈服务
  cat > "$REAPPLY" <<'REAPPLY_EOF'
#!/usr/bin/env bash
set -euo pipefail
TAG="relay-main"
. /etc/relay.conf

while IFS= read -r line; do
  [[ -z "$line" ]] && continue
  eval "iptables -D ${line#-A }" 2>/dev/null || true
done < <(iptables -S FORWARD 2>/dev/null | grep -E -- "--comment \"?relay-main\"?" || true)

iptables -I FORWARD 1 -p tcp -d "$TARGET_IP" --dport "$TARGET_PORT" -m comment --comment "$TAG" -j ACCEPT
iptables -I FORWARD 1 -p tcp -s "$TARGET_IP" --sport "$TARGET_PORT" -m comment --comment "$TAG" -j ACCEPT

iptables -t nat -C PREROUTING -i "$IFACE" -p tcp --dport "$RELAY_PORT" -m comment --comment "$TAG" -j DNAT --to-destination "$TARGET_IP:$TARGET_PORT" 2>/dev/null \
  || iptables -t nat -A PREROUTING -i "$IFACE" -p tcp --dport "$RELAY_PORT" -m comment --comment "$TAG" -j DNAT --to-destination "$TARGET_IP:$TARGET_PORT"
iptables -t nat -C POSTROUTING -o "$IFACE" -p tcp -d "$TARGET_IP" --dport "$TARGET_PORT" -m comment --comment "$TAG" -j MASQUERADE 2>/dev/null \
  || iptables -t nat -A POSTROUTING -o "$IFACE" -p tcp -d "$TARGET_IP" --dport "$TARGET_PORT" -m comment --comment "$TAG" -j MASQUERADE

sysctl -qw net.ipv4.ip_forward=1
REAPPLY_EOF
  chmod +x "$REAPPLY"

  cat > "$UNIT" <<'UNIT_EOF'
[Unit]
Description=Keep relay FORWARD rules on top
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/relay-reapply.sh

[Install]
WantedBy=multi-user.target
UNIT_EOF

  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl enable relay-reapply.service >/dev/null 2>&1 || true
  systemctl start relay-reapply.service >/dev/null 2>&1 || true

  # 7) 打印结果
  local pub_ip if_ip
  pub_ip="$(get_pub_ip)"
  if_ip="$(get_iface_ip "$iface")"
  echo
  echo "================ 中转已生效 ================"
  echo "本机入站 IP : ${if_ip:-未知}   (网卡 $iface，客户端填这个)"
  echo "出口公网 IP : ${pub_ip:-未知}   (走 WARP/代理时和入站不同，只用于出站)"
  echo "监听端口    : ${rport}"
  echo "转发到      : ${tip}:${tport}"
  echo
  echo "客户端链接  : 把地址改成 ${if_ip:-<本机入站IP>}，端口改成 ${rport}"
  echo "自测命令    : curl -m 6 -vk --noproxy '*' telnet://${if_ip:-本机入站IP}:${rport}"
  if [[ "$if_ip" =~ ^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.) ]]; then
    echo "[!] 入站 IP 是私网地址：本机在云 NAT 后面，客户端要用控制台里的公网 IP"
  fi
  echo "==========================================="
  echo
  echo "当前 relay 规则:"
  iptables -t nat -S | grep -E -- "--comment \"?${TAG}\"?" || true
  iptables -S FORWARD | grep -E -- "--comment \"?${TAG}\"?" || true
}

# ---------------- 卸载 ----------------
remove_relay() {
  del_tagged nat PREROUTING
  del_tagged nat POSTROUTING
  del_tagged filter FORWARD
  systemctl disable --now relay-reapply.service >/dev/null 2>&1 || true
  rm -f "$UNIT" "$REAPPLY" "$CONF"
  systemctl daemon-reload >/dev/null 2>&1 || true
  save_rules
  echo "[ok] relay 规则、配置与服务已移除"
}

# ---------------- 查看状态 ----------------
show_status() {
  echo
  echo "============== 当前中转状态 =============="
  if [[ -f "$CONF" ]]; then
    # shellcheck disable=SC1090
    ( . "$CONF"
      echo " 转发目标    : ${TARGET_IP}:${TARGET_PORT}"
      echo " 本机监听    : ${RELAY_PORT}"
      echo " 使用网卡    : ${IFACE}" )
  else
    echo " 尚未配置中转"
  fi
  local n
  if command -v iptables >/dev/null 2>&1; then
    n=$(iptables -t nat -S 2>/dev/null | grep -cE -- "--comment \"?${TAG}\"?" || true)
    echo " nat 规则数  : ${n}"
    n=$(iptables -S FORWARD 2>/dev/null | grep -cE -- "--comment \"?${TAG}\"?" || true)
    echo " FORWARD 规则: ${n}"
  else
    echo " 规则        : iptables 未安装"
  fi
  if command -v systemctl >/dev/null 2>&1; then
    echo " 自愈服务    : $(systemctl is-active relay-reapply.service 2>/dev/null || echo unknown)"
  fi
  local pub_ip ifname if_ip=""
  pub_ip="$(get_pub_ip)"
  ifname=$(grep -E '^IFACE=' "$CONF" 2>/dev/null | cut -d= -f2- || true)
  if [[ -n "$ifname" ]]; then if_ip="$(get_iface_ip "$ifname")"; fi
  echo " 本机入站 IP : ${if_ip:-未知}"
  echo " 出口公网 IP : ${pub_ip:-未知}"
  echo "=========================================="
  if command -v iptables >/dev/null 2>&1; then
    echo "规则明细:"
    iptables -t nat -S | grep -E -- "--comment \"?${TAG}\"?" || true
    iptables -S FORWARD | grep -E -- "--comment \"?${TAG}\"?" || true
  else
    echo "iptables 未安装（选 1 应用时会自动安装）"
  fi
}

# ---------------- 连通性测试 ----------------
test_link() {
  echo
  if [[ ! -f "$CONF" ]]; then
    echo "[x] 还没配置中转，先选 1 添加"
    return 0
  fi
  # shellcheck disable=SC1090
  ( . "$CONF"
    echo "[1/2] 测试本机 -> 目标 ${TARGET_IP}:${TARGET_PORT} ..."
    if timeout 5 bash -c "exec 3<>/dev/tcp/${TARGET_IP}/${TARGET_PORT}" 2>/dev/null; then
      echo "      [ok] TCP 可达"
    else
      echo "      [x] TCP 不可达（目标机防火墙/端口/网络）"
    fi
    pub_ip="$(get_pub_ip)"
    if_ip="$(get_iface_ip "${IFACE:-}")"
    echo "[2/2] 外部验证命令（在客户端机器执行，填本机入站 IP）:"
    echo "      curl -m 6 -vk --noproxy '*' telnet://${if_ip:-$pub_ip}:${RELAY_PORT}"
    echo "      出现 Connected 即入站+转发正常；云安全组需放行 ${RELAY_PORT}/tcp" )
}

# ---------------- 菜单项：新增/修改 ----------------
menu_add() {
  local cur_ip="" cur_port="" cur_relay=""
  if [[ -f "$CONF" ]]; then
    cur_ip=$(grep -E '^TARGET_IP=' "$CONF" 2>/dev/null | cut -d= -f2- || true)
    cur_port=$(grep -E '^TARGET_PORT=' "$CONF" 2>/dev/null | cut -d= -f2- || true)
    cur_relay=$(grep -E '^RELAY_PORT=' "$CONF" 2>/dev/null | cut -d= -f2- || true)
  fi

  local tip tport rport
  read -r -p "目标服务器 IP   [${cur_ip}]: " tip || return 0
  tip="${tip:-$cur_ip}"
  read -r -p "目标服务器端口  [${cur_port}]: " tport || return 0
  tport="${tport:-$cur_port}"
  read -r -p "本机监听端口    [${cur_relay:-$tport}]: " rport || return 0
  rport="${rport:-${cur_relay:-$tport}}"

  if [[ -z "$tip" || -z "$tport" ]]; then
    echo "[x] 目标 IP / 端口不能为空"
    return 0
  fi

  # 子 shell 里执行，避免 die 直接把整个菜单退出
  ( apply_relay "$tip" "$tport" "$rport" ) || echo "[x] 应用失败，检查上面的报错"
  read -r -p "按回车返回菜单..." _ || true
}

menu_remove() {
  read -r -p "确认卸载中转规则？[y/N]: " yn || return 0
  case "${yn,,}" in
    y|yes) remove_relay ;;
    *) echo "已取消" ;;
  esac
  read -r -p "按回车返回菜单..." _ || true
}

# ---------------- 菜单 ----------------
menu() {
  while true; do
    echo
    echo "============ 一键 TCP 中转 管理 ============"
    if [[ -f "$CONF" ]]; then
      echo " 当前: 本机 :$(grep -E '^RELAY_PORT=' "$CONF" | cut -d= -f2-) -> $(grep -E '^TARGET_IP=' "$CONF" | cut -d= -f2-):$(grep -E '^TARGET_PORT=' "$CONF" | cut -d= -f2-)"
    else
      echo " 当前: 未配置"
    fi
    echo "--------------------------------------------"
    echo " 1) 新增 / 修改转发"
    echo " 2) 查看状态与规则"
    echo " 3) 测试连通性"
    echo " 4) 卸载转发"
    echo " 0) 退出"
    echo "--------------------------------------------"
    local choice
    read -r -p "请选择 [0-4]: " choice || exit 0
    case "$choice" in
      1) menu_add ;;
      2) show_status ;;
      3) test_link ;;
      4) menu_remove ;;
      0) echo "bye"; break ;;
      "") ;;
      *) echo "[x] 无效选项: $choice" ;;
    esac
  done
}

# ---------------- 入口 ----------------
case "${1:-}" in
  --remove|--uninstall)
    remove_relay
    exit 0
    ;;
  --status)
    show_status
    exit 0
    ;;
  --test)
    test_link
    exit 0
    ;;
esac

if [[ $# -ge 2 ]]; then
  apply_relay "$1" "$2" "${3:-$2}"
  exit 0
elif [[ $# -eq 1 ]]; then
  die "参数不足。用法: bash relay.sh <目标IP> <目标端口> [本机端口]"
fi

menu
