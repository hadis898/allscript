# 脚本介绍

- 系统工具管理脚本
```
bash -c "$(curl -fsSL https://raw.githubusercontent.com/hadis898/allscript/refs/heads/main/all.sh)"
```

- 开启ssh+BBR+root登录+密码设置(默认密码：woaichiyu9527)
```
bash -c  "$(curl -fsSL https://testingcf.jsdelivr.net/gh/hadis898/allscript@main/bbr-root.sh)"
```

- 一键清除Linux所有操作痕迹脚本
```
bash <(wget -qO- -o- https://raw.githubusercontent.com/hadis898/allscript/refs/heads/main/clear_all_logs.sh)
```

- 一键 TCP 中转脚本（一台机转发到另一台机，只需填目标 IP 和端口）
```
bash <(curl -fsSL https://raw.githubusercontent.com/hadis898/allscript/refs/heads/main/relay.sh)
```
  - 也支持直接带参：`bash relay.sh <目标IP> <目标端口> [本机监听端口]`
  - 卸载：`bash relay.sh --remove`
  - 依赖：Debian 10+/Ubuntu 20.04+，root；缺 iptables/iproute2 时脚本会自动 apt 安装；自动开 ip_forward、配 DNAT/MASQUERADE、插 FORWARD 规则、持久化、装开机自愈服务
  - 带交互菜单：新增/修改、查看状态、测试连通性、卸载
  - 支持目标填域名（自动解析）、本机端口占用检测、公网 IP 多源探测、`--status` / `--test` 非交互模式

# 更新日志
2026.12.23
1. 新增 relay.sh（一键 TCP 中转，带菜单）
2. all.sh 菜单新增「4. 一键TCP中转」

2024.12.13
1. bbr-root.sh
