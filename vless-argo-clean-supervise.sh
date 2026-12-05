#!/bin/bash
# vless + Cloudflare Argo Tunnel，干净独立版
# ============================================================================
# 这是一个从零写的独立脚本，不含任何第三方一键脚本的代码，
# 不装 nginx、不装订阅转换、不做系统升级、不装其它协议，只做一件事：
#   sing-box（本地 vless + WebSocket）+ cloudflared（Argo 隧道）-> 你的自定义域名
#
# 下载来源只有两个官方地址，不走任何第三方镜像：
#   github.com/SagerNet/sing-box
#   github.com/cloudflare/cloudflared
#
# 用法：
#   bash vless-argo-clean.sh                        # 不带参数直接进选择菜单
#   bash vless-argo-clean.sh --menu                 # 同上
#   bash vless-argo-clean.sh -d 你的域名 -t '你的 Argo Token'
#   bash vless-argo-clean.sh -d 你的域名            # 不带 token 时隐藏输入
#   bash vless-argo-clean.sh -d 你的域名 -t 'TOKEN' \
#       -u 11111111-2222-3333-4444-555555555555 -w /vless -p 8002
#   bash vless-argo-clean.sh --temporary            # 临时隧道：不用 Token/域名，
#                                                   # cloudflared 随机给一个 trycloudflare.com 域名
#
# 隧道类型（固定 vs 临时）：
#   固定隧道：你自己的域名 + Argo Token，域名固定不变，重启也不变，
#             但必须先在 Cloudflare 仪表盘建 Tunnel 并加 hostname。
#   临时隧道：不用 Token、不用自己域名、不用建 Tunnel，cloudflared 一跑
#             就随机分配一个 *.trycloudflare.com 域名；代价是域名每次重启
#             都会变，进程一停节点就没了，只适合临时测试，不适合长期用。
#   切换：固定 <-> 临时切换时，重装后脚本会自动重新启动 argo 一次，
#         不用再手动选菜单 3——旧进程不会自动读新 Token/新启动脚本，
#         不重启就会出现新域名不通、旧域名还在线的情况。
#
# 选择菜单（不带参数或 --menu 时出现）：
#   1 安装 / 重装（含换域名：用新域名重装即可；安装时会先问固定还是临时）
#   5 更新临时链接（不重启：已在外面重启过 argo、域名已变时，从日志里找当前域名重写 client.txt）
#   2 卸载
#   3 重新启动 argo（只重启 cloudflared，不动 sing-box）
#   6 重新启动 sing-box（只重启 sing-box，不动 argo）
#   4 查看状态
#   0 退出
#
# 参数：
#   -d DOMAIN         自定义域名（必填）。必须是已接入 Cloudflare 的域名。
#   -t TOKEN          Argo Token，也可用环境变量 ARGO_AUTH 代替
#   -u UUID           客户端 UUID，不给就自动生成
#   -w PATH           WebSocket 路径，默认 /vless-argo
#   -p PORT           本地监听端口，默认 8002，只监听 127.0.0.1，不对外暴露
#   --install-dir DIR 安装目录，默认 /opt/vless-argo-clean
#   --no-systemd      不写 systemd，改用安装目录下的 start.sh / stop.sh
#   --dry-run         只生成配置和客户端链接到 ./vless-argo-clean-out，
#                     不下载、不装服务、不启动
#   --temporary       临时隧道模式：不用 -d/-t，域名由 cloudflared 随机分配
#   --status          查看运行状态和客户端链接
#   --restart-argo    只重启 cloudflared（不重启 sing-box；临时隧道重启后域名会变，脚本会重写 client.txt）
#   --restart-singbox 只重启 sing-box（不重启 cloudflared）
#   --refresh-temp-link  不重启，只从日志里找当前临时域名并重写 client.txt（适合在外面用 systemctl/start.sh 重启过之后补更新）
#   --menu            显示选择菜单（不带参数时默认就是菜单）
#   --uninstall [--force]  停止并删除本脚本装的东西
#   -h, --help        显示帮助
#
# 在 Cloudflare 端必须先做的一步（脚本代替不了）：
#   Zero Trust -> Networks -> Tunnels -> 建一个 Tunnel -> 复制 Token
#   -> Add public hostname：域名填 -d 的域名，Service 填 http://localhost:8002
#   （端口要和 -p 一致；Service 用 http，因为本地就是明文监听；
#    Tunnel 建好 hostname 后，域名解析由 Cloudflare 自动处理，不用你手动加 DNS）
#
# 客户端链接格式（脚本结束时打印，也写入 client.txt）：
#   vless://UUID@域名:443?encryption=none&security=tls&sni=域名&type=ws&host=域名&path=%2Fvless-argo#vless-argo
#
# 安全说明：
#   - Token 只写进安装目录下的 .env，权限 600，脚本不会把它打印到屏幕或链接里。
#   - 本地只监听 127.0.0.1，公网流量只能经 Cloudflare 隧道进来。
#   - 别在这台 Muse 沙箱机器上跑：它出站被拦，隧道注册不上。
#     也别指望会自动暂停的免费云电脑长期跑节点（例如闲置自动暂停的机器）。
# ============================================================================
set -euo pipefail

# 修改 2026-11-30：Alpine/OpenRC 下改用 supervise-daemon 守护（进程挂了自动拉起 + 健康检查）

DOMAIN=""
TOKEN="${ARGO_AUTH:-}"
UUID_ARG=""
WS_PATH="/vless-argo"
LOCAL_PORT="8002"
INSTALL_DIR="/opt/vless-argo-clean"
USE_SYSTEMD=1
DRY_RUN=0
FORCE=0
ACTION="install"
TUNNEL_MODE="fixed"
SHOW_MENU=0
# 不带任何参数时默认进菜单；带参数走原来的命令行方式，不被菜单打断
[ $# -eq 0 ] && SHOW_MENU=1

usage() {
    sed -n '2,/^# ===/p' "$0"
    exit 0
}

# 从 cloudflared 日志（systemd 用 journal，nohup 用 cloudflared.log）
# 里找临时隧道分配的域名，找不到返回空，不报错。
# 注意：必须取最新的一条（tail -1），不能取第一条——systemd 的 journal 是
# 累积的，重启后旧域名还在日志里，取第一条就会误把旧域名当新域名。
trycloudflare_domain() {
    local dom=""
    if [ -f /etc/systemd/system/vless-argo-clean-cloudflared.service ] && [ -d /run/systemd/system ]; then
        dom="$(journalctl -u vless-argo-clean-cloudflared --no-pager 2>/dev/null \
            | grep -o 'https://[A-Za-z0-9-]*\.trycloudflare\.com' | tail -1 | sed 's|https://||' || true)"
    elif [ -f "$INSTALL_DIR/cloudflared.log" ]; then
        dom="$(grep -o 'https://[A-Za-z0-9-]*\.trycloudflare\.com' "$INSTALL_DIR/cloudflared.log" 2>/dev/null | tail -1 | sed 's|https://||' || true)"
    fi
    printf '%s' "$dom"
}

# 从当前 client.txt 里读旧临时域名（不是 trycloudflare 域名时返回空）
current_temp_domain() {
    local dom=""
    if [ -f "$INSTALL_DIR/client.txt" ]; then
        dom="$(grep -o '[A-Za-z0-9-]*\.trycloudflare\.com' "$INSTALL_DIR/client.txt" 2>/dev/null | head -1 || true)"
    fi
    printf '%s' "$dom"
}

# 用已找到的临时域名 + config.json 里的 UUID/WS 路径，重写 client.txt
regenerate_temporary_link() {
    local dom="$1" uuid path path_enc
    uuid="$(sed -n 's/.*"uuid": "\([^"]*\)".*/\1/p' "$INSTALL_DIR/config.json" | head -1)"
    path="$(sed -n 's/.*"path": "\([^"]*\)".*/\1/p' "$INSTALL_DIR/config.json" | head -1)"
    [ -n "$dom" ] && [ -n "$uuid" ] && [ -n "$path" ] || return 1
    path_enc="%2F${path#/}"
    printf 'vless://%s@%s:443?encryption=none&security=tls&sni=%s&type=ws&host=%s&path=%s#vless-argo\n' \
        "$uuid" "$dom" "$dom" "$dom" "$path_enc" > "$INSTALL_DIR/client.txt"
    cat "$INSTALL_DIR/client.txt"
}

# 等临时隧道域名出现（最多约 60 秒），找到了就重写 client.txt 并打印。
# 关键：必须排除 client.txt 里已有的旧域名——否则 systemd 的累积日志里
# 旧域名会立刻被误认成新域名，脚本会“成功”地把旧链接又写回去，
# 看起来像没更新，实际是更新成了旧的。
wait_for_temporary_domain() {
    local i dom old_dom
    old_dom="$(current_temp_domain)"
    for i in $(seq 1 20); do
        dom="$(trycloudflare_domain)"
        if [ -n "$dom" ] && [ "$dom" != "$old_dom" ]; then
            echo "临时隧道域名：$dom"
            regenerate_temporary_link "$dom" || return 1
            return 0
        fi
        sleep 3
    done
    echo "警告：60 秒内没在日志里找到 trycloudflare.com 域名，请手动看日志："
    echo "  systemd：journalctl -u vless-argo-clean-cloudflared --no-pager | grep trycloudflare"
    echo "  nohup：grep -o 'https://[^ ]*trycloudflare.com' $INSTALL_DIR/cloudflared.log"
    echo "找到域名后，把 client.txt 里的 __TEMPORARY_DOMAIN__ 换成它即可"
    return 1
}

while [ $# -gt 0 ]; do
    case "$1" in
        -d) DOMAIN="${2:-}"; shift 2 ;;
        -t) TOKEN="${2:-}"; shift 2 ;;
        -u) UUID_ARG="${2:-}"; shift 2 ;;
        -w) WS_PATH="${2:-}"; shift 2 ;;
        -p) LOCAL_PORT="${2:-}"; shift 2 ;;
        --install-dir) INSTALL_DIR="${2:-}"; shift 2 ;;
        --no-systemd) USE_SYSTEMD=0; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --temporary) TUNNEL_MODE="temporary"; shift ;;
        --status) ACTION="status"; shift ;;
        --restart-argo) ACTION="restart-argo"; shift ;;
        --restart-singbox) ACTION="restart-singbox"; shift ;;
        --refresh-temp-link) ACTION="refresh-temp"; shift ;;
        --menu) SHOW_MENU=1; shift ;;
        --uninstall) ACTION="uninstall"; shift ;;
        --force) FORCE=1; shift ;;
        -h|--help) usage ;;
        *) echo "未知参数：$1，用 -h 看用法" >&2; exit 1 ;;
    esac
done

# ---- 选择菜单：不带参数或 --menu 时出现；带 -d 等参数时不出现 ----
if [ "$SHOW_MENU" -eq 1 ] && [ "$ACTION" = "install" ]; then
    echo "vless-argo-clean 选择菜单"
    echo "  1) 安装 / 重装（含换域名）"
    echo "  2) 卸载"
    echo "  3) 重新启动 argo（只重启 cloudflared，不动 sing-box）"
    echo "  4) 查看状态"
    echo "  5) 更新临时链接（不重启，从日志里找当前临时域名重写 client.txt）"
    echo "  6) 重新启动 sing-box（只重启 sing-box，不动 argo）"
    echo "  0) 退出"
    printf '请选择 [0-6]：'
    read -r choice
    case "$choice" in
        1)
            printf '隧道类型：1 固定隧道（自己的域名 + Token，长期用）  2 临时隧道（随机 trycloudflare 域名，重启会变，只适合临时测试） [默认 1]：'
            read -r tunnel_choice
            case "$tunnel_choice" in
                2) TUNNEL_MODE="temporary" ;;
                *) TUNNEL_MODE="fixed" ;;
            esac
            if [ "$TUNNEL_MODE" = "fixed" ]; then
                printf '域名（例如 vless.example.com）：'
                read -r DOMAIN
                if [ -z "$TOKEN" ] && [ "$DRY_RUN" -eq 0 ]; then
                    printf 'Argo Token（输入时不回显，留空则用环境变量 ARGO_AUTH）：'
                    read -rs TOKEN
                    echo
                fi
            else
                echo "临时隧道：不需要域名和 Token，启动后 cloudflared 会随机分配域名"
            fi
            printf 'UUID（留空自动生成；重装想保持原链接就填原 UUID）：'
            read -r UUID_ARG
            printf 'WS 路径（留空默认 /vless-argo）：'
            read -r input_path
            [ -n "$input_path" ] && WS_PATH="$input_path"
            printf '本地端口（留空默认 8002）：'
            read -r input_port
            [ -n "$input_port" ] && LOCAL_PORT="$input_port"
            ;;
        2) ACTION="uninstall" ;;
        3) ACTION="restart-argo" ;;
        4) ACTION="status" ;;
        5) ACTION="refresh-temp" ;;
        6) ACTION="restart-singbox" ;;
        0) echo "已退出"; exit 0 ;;
        *) echo "无效选择：$choice" >&2; exit 1 ;;
    esac
fi

# ---- 只重启 argo：不动 sing-box，只重启 cloudflared ----
if [ "$ACTION" = "restart-argo" ]; then
    # 判断当前装的是固定还是临时：优先看安装时写的 tunnel_mode 文件
    RESTART_MODE="fixed"
    if [ -f "$INSTALL_DIR/tunnel_mode" ]; then
        RESTART_MODE="$(cat "$INSTALL_DIR/tunnel_mode")"
    elif grep -q -- '--url ' "$INSTALL_DIR/run-cloudflared.sh" 2>/dev/null; then
        RESTART_MODE="temporary"
    fi
    if [ -f /etc/systemd/system/vless-argo-clean-cloudflared.service ] && [ -d /run/systemd/system ]; then
        systemctl restart vless-argo-clean-cloudflared
        sleep 3
        systemctl --no-pager is-active vless-argo-clean-cloudflared
        echo "argo 已重启（systemd）"
        if [ "$RESTART_MODE" = "temporary" ]; then
            echo "注意：临时隧道重启后域名会变，正在从日志里找新域名并更新 client.txt……"
            wait_for_temporary_domain || true
        fi
    elif command -v rc-service >/dev/null 2>&1 && [ -f /etc/init.d/vless-argo-clean-cloudflared ]; then
        rc-service vless-argo-clean-cloudflared restart
        sleep 3
        rc-service vless-argo-clean-cloudflared status
        echo "argo 已重启（OpenRC）"
        if [ "$RESTART_MODE" = "temporary" ]; then
            echo "注意：临时隧道重启后域名会变，正在从日志里找新域名并更新 client.txt……"
            wait_for_temporary_domain || true
        fi
    elif [ -x "$INSTALL_DIR/run-cloudflared.sh" ]; then
        # 非 systemd（例如 Alpine）方式：只杀 cwd 在本安装目录的 cloudflared，
        # 不碰四合一的 /etc/sing-box/argo，也不碰 sing-box
        for pid in $(pgrep -f cloudflared 2>/dev/null || true); do
            if [ -r "/proc/$pid/cwd" ] && [ "$(readlink "/proc/$pid/cwd" 2>/dev/null)" = "$INSTALL_DIR" ]; then
                kill "$pid" 2>/dev/null || true
            fi
        done
        sleep 2
        (cd "$INSTALL_DIR" && nohup ./run-cloudflared.sh > cloudflared.log 2>&1 &)
        echo "argo 已重启（nohup），新进程日志在 $INSTALL_DIR/cloudflared.log"
        if [ "$RESTART_MODE" = "temporary" ]; then
            echo "注意：临时隧道重启后域名会变，正在从日志里找新域名并更新 client.txt……"
            wait_for_temporary_domain || true
        else
            sleep 5
            grep -h "Registered tunnel connection" "$INSTALL_DIR/cloudflared.log" 2>/dev/null \
                && echo "隧道已重新注册成功" \
                || echo "提示：日志里还没看到 Registered tunnel connection，请先确认 Cloudflare 端 hostname 已建好，再看 cloudflared.log"
        fi
    else
        echo "错误：找不到已安装的 argo（$INSTALL_DIR/run-cloudflared.sh 不存在），请先选 1 安装" >&2
        exit 1
    fi
    exit 0
fi

# ---- 只重启 sing-box：不动 cloudflared ----
if [ "$ACTION" = "restart-singbox" ]; then
    if [ ! -f "$INSTALL_DIR/config.json" ]; then
        echo "错误：找不到 $INSTALL_DIR/config.json，请先选 1 安装" >&2
        exit 1
    fi
    # 先验配置：不通过就不动正在跑的进程
    "$INSTALL_DIR/sing-box" check -c "$INSTALL_DIR/config.json" || { echo "错误：配置检查没通过，sing-box 未重启" >&2; exit 1; }
    if [ -f /etc/systemd/system/vless-argo-clean-singbox.service ] && [ -d /run/systemd/system ]; then
        systemctl restart vless-argo-clean-singbox
        sleep 3
        systemctl --no-pager is-active vless-argo-clean-singbox
        echo "sing-box 已重启（systemd）"
    elif command -v rc-service >/dev/null 2>&1 && [ -f /etc/init.d/vless-argo-clean-singbox ]; then
        rc-service vless-argo-clean-singbox restart
        sleep 3
        rc-service vless-argo-clean-singbox status
        echo "sing-box 已重启（OpenRC）"
    elif [ -x "$INSTALL_DIR/sing-box" ]; then
        # 非 systemd 也没有 OpenRC 服务：只杀 cwd 在本安装目录的 sing-box，
        # 不碰四合一的 /etc/sing-box/sing-box，也不碰 cloudflared
        for pid in $(pgrep -f "sing-box run" 2>/dev/null || true); do
            if [ -r "/proc/$pid/cwd" ] && [ "$(readlink "/proc/$pid/cwd" 2>/dev/null)" = "$INSTALL_DIR" ]; then
                kill "$pid" 2>/dev/null || true
            fi
        done
        sleep 2
        (cd "$INSTALL_DIR" && nohup ./sing-box run -c ./config.json > singbox.log 2>&1 &)
        sleep 3
        echo "sing-box 已重启（nohup），新进程日志在 $INSTALL_DIR/singbox.log"
    else
        echo "错误：找不到已安装的 sing-box，请先选 1 安装" >&2
        exit 1
    fi
    exit 0
fi

# ---- 只更新临时链接：不重启，适合在外面重启过 argo 之后补更新 ----
if [ "$ACTION" = "refresh-temp" ]; then
    if [ ! -f "$INSTALL_DIR/config.json" ]; then
        echo "错误：找不到 $INSTALL_DIR/config.json，请先选 1 安装" >&2
        exit 1
    fi
    NEW_DOM="$(trycloudflare_domain)"
    OLD_DOM="$(current_temp_domain)"
    if [ -z "$NEW_DOM" ]; then
        echo "错误：日志里没找到 trycloudflare.com 域名，请先确认 cloudflared 正在运行并看日志" >&2
        echo "  systemd：journalctl -u vless-argo-clean-cloudflared --no-pager | grep trycloudflare"
        echo "  nohup：grep -o 'https://[^ ]*trycloudflare.com' $INSTALL_DIR/cloudflared.log"
        exit 1
    fi
    if [ -n "$OLD_DOM" ] && [ "$NEW_DOM" = "$OLD_DOM" ]; then
        echo "日志里的域名和 client.txt 一致（$NEW_DOM），没有新域名可更新"
        echo "如果域名其实已经变了，说明日志里还没有新域名的那行，请等 cloudflared 打印出新域名后再跑一次"
        exit 0
    fi
    echo "临时隧道域名：$NEW_DOM"
    regenerate_temporary_link "$NEW_DOM"
    exit 0
fi

# ---- 状态查看：不需要域名和 Token ----
if [ "$ACTION" = "status" ]; then
    echo "安装目录：$INSTALL_DIR"
    if [ -f "$INSTALL_DIR/tunnel_mode" ]; then
        echo "隧道类型：$(cat "$INSTALL_DIR/tunnel_mode")（temporary = 临时隧道，重启后域名会变）"
    fi
    if [ -f "$INSTALL_DIR/client.txt" ]; then
        echo "客户端链接："
        cat "$INSTALL_DIR/client.txt"
    else
        echo "还没有 client.txt，可能尚未安装。"
    fi
    if [ -f /etc/systemd/system/vless-argo-clean-singbox.service ]; then
        systemctl --no-pager status vless-argo-clean-singbox vless-argo-clean-cloudflared 2>/dev/null | head -30 || true
    else
        pgrep -af "vless-argo-clean/sing-box run" || echo "sing-box 未在运行"
        pgrep -af "vless-argo-clean/cloudflared" || echo "cloudflared 未在运行"
    fi
    exit 0
fi

# ---- 卸载 ----
if [ "$ACTION" = "uninstall" ]; then
    if [ "$FORCE" -eq 0 ]; then
        printf '确认删除 %s 及两个 systemd 服务吗？输入 yes 继续：' "$INSTALL_DIR"
        read -r answer
        [ "$answer" = "yes" ] || { echo "已取消"; exit 0; }
    fi
    # 先停 nohup 方式起的进程（--no-systemd 时没有 systemd 服务可停，只靠这一步）
    if [ -x "$INSTALL_DIR/stop.sh" ]; then "$INSTALL_DIR/stop.sh" 2>/dev/null || true; fi
    pkill -f "$INSTALL_DIR/sing-box run" 2>/dev/null || true
    pkill -f "$INSTALL_DIR/cloudflared" 2>/dev/null || true
    pkill -f "$INSTALL_DIR/run-cloudflared.sh" 2>/dev/null || true
    systemctl stop vless-argo-clean-singbox vless-argo-clean-cloudflared 2>/dev/null || true
    systemctl disable vless-argo-clean-singbox vless-argo-clean-cloudflared 2>/dev/null || true
    rm -f /etc/systemd/system/vless-argo-clean-singbox.service /etc/systemd/system/vless-argo-clean-cloudflared.service
    systemctl daemon-reload 2>/dev/null || true
    if [ -f /etc/init.d/vless-argo-clean-singbox ]; then
        rc-service vless-argo-clean-singbox stop 2>/dev/null || true
        rc-service vless-argo-clean-cloudflared stop 2>/dev/null || true
        rc-update del vless-argo-clean-singbox default 2>/dev/null || true
        rc-update del vless-argo-clean-cloudflared default 2>/dev/null || true
        rm -f /etc/init.d/vless-argo-clean-singbox /etc/init.d/vless-argo-clean-cloudflared
    fi
    rm -rf "$INSTALL_DIR"
    echo "已卸载：$INSTALL_DIR"
    exit 0
fi

# ---- 交互补齐必填项（临时隧道跳过域名和 Token） ----
if [ "$TUNNEL_MODE" = "temporary" ]; then
    if [ -n "$DOMAIN" ]; then
        echo "提示：临时隧道不能用自定义域名，已忽略 -d $DOMAIN，域名由 cloudflared 随机分配"
    fi
    # 占位域名：安装时先写进 client.txt，启动后解析到真实 trycloudflare 域名再覆盖
    DOMAIN="__TEMPORARY_DOMAIN__"
else
    if [ -z "$DOMAIN" ]; then
        printf '域名（例如 vless.example.com）：'
        read -r DOMAIN
    fi
    if [ -z "$TOKEN" ] && [ "$DRY_RUN" -eq 0 ]; then
        printf 'Argo Token（输入时不回显）：'
        read -rs TOKEN
        echo
    fi
    if [ "$DRY_RUN" -eq 1 ] && [ -z "$TOKEN" ]; then
        TOKEN="YOUR_ARGO_TOKEN_HERE"
    fi
    [ -n "$DOMAIN" ] || { echo "错误：域名不能为空" >&2; exit 1; }
    [ -n "$TOKEN" ] || { echo "错误：Argo Token 不能为空" >&2; exit 1; }
fi

case "$WS_PATH" in
    /*) ;;
    *) WS_PATH="/$WS_PATH" ;;
esac
case "$LOCAL_PORT" in
    ''|*[!0-9]*) echo "错误：端口必须是数字" >&2; exit 1 ;;
esac

if [ -n "$UUID_ARG" ]; then
    CLIENT_UUID="$UUID_ARG"
elif [ -r /proc/sys/kernel/random/uuid ]; then
    CLIENT_UUID="$(cat /proc/sys/kernel/random/uuid)"
else
    CLIENT_UUID="$(python3 -c 'import uuid; print(uuid.uuid4())' 2>/dev/null || echo '11111111-2222-3333-4444-555555555555')"
fi

# 切换检测：在覆盖 tunnel_mode 之前记下上一模式（dry-run 会改 INSTALL_DIR，所以必须先记）
PREV_TUNNEL_MODE=""
if [ -f "$INSTALL_DIR/tunnel_mode" ]; then
    PREV_TUNNEL_MODE="$(cat "$INSTALL_DIR/tunnel_mode")"
elif grep -q -- '--url ' "$INSTALL_DIR/run-cloudflared.sh" 2>/dev/null; then
    PREV_TUNNEL_MODE="temporary"
elif [ -f "$INSTALL_DIR/run-cloudflared.sh" ]; then
    PREV_TUNNEL_MODE="fixed"
fi
MODE_SWITCHED=0
if [ -n "$PREV_TUNNEL_MODE" ] && [ "$PREV_TUNNEL_MODE" != "$TUNNEL_MODE" ]; then
    MODE_SWITCHED=1
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "检测到隧道类型切换：$PREV_TUNNEL_MODE -> $TUNNEL_MODE（dry-run，仅生成文件，不实际重启）"
    else
        echo "检测到隧道类型切换：$PREV_TUNNEL_MODE -> $TUNNEL_MODE，安装完成后将重新启动 argo 一次"
    fi
fi

if [ "$DRY_RUN" -eq 1 ]; then
    INSTALL_DIR="./vless-argo-clean-out"
fi

WS_PATH_ENC="%2F${WS_PATH#/}"
CLIENT_LINK="vless://${CLIENT_UUID}@${DOMAIN}:443?encryption=none&security=tls&sni=${DOMAIN}&type=ws&host=${DOMAIN}&path=${WS_PATH_ENC}#vless-argo"

mkdir -p "$INSTALL_DIR"

cat > "$INSTALL_DIR/config.json" <<EOF
{
  "log": { "level": "info" },
  "inbounds": [
    {
      "type": "vless",
      "tag": "vless-argo",
      "listen": "127.0.0.1",
      "listen_port": ${LOCAL_PORT},
      "users": [
        { "uuid": "${CLIENT_UUID}", "flow": "" }
      ],
      "transport": {
        "type": "ws",
        "path": "${WS_PATH}",
        "max_early_data": 2560,
        "early_data_header_name": "Sec-WebSocket-Protocol"
      }
    }
  ],
  "outbounds": [
    { "type": "direct", "tag": "direct" }
  ]
}
EOF

printf '%s\n' "$TUNNEL_MODE" > "$INSTALL_DIR/tunnel_mode"

if [ "$TUNNEL_MODE" = "temporary" ]; then
    # 临时隧道不用 Token：删掉旧 .env，避免固定隧道切过来时残留旧 Token 被误认
    rm -f "$INSTALL_DIR/.env"
    cat > "$INSTALL_DIR/run-cloudflared.sh" <<EOS
#!/bin/bash
cd "\$(dirname "\$0")"
exec ./cloudflared tunnel --no-autoupdate --url http://localhost:${LOCAL_PORT}
EOS
else
    printf 'ARGO_AUTH=%s\n' "$TOKEN" > "$INSTALL_DIR/.env"
    chmod 600 "$INSTALL_DIR/.env"
    cat > "$INSTALL_DIR/run-cloudflared.sh" <<'EOS'
#!/bin/bash
cd "$(dirname "$0")"
set -a; source ./.env; set +a
exec ./cloudflared tunnel --no-autoupdate run --token "$ARGO_AUTH"
EOS
fi
chmod +x "$INSTALL_DIR/run-cloudflared.sh"

cat > "$INSTALL_DIR/start.sh" <<'EOS'
#!/bin/bash
cd "$(dirname "$0")"
if command -v rc-service >/dev/null 2>&1 && [ -f /etc/init.d/vless-argo-clean-singbox ]; then
    echo "已安装 OpenRC 守护服务，请用 rc-service vless-argo-clean-singbox/cloudflared start|stop|restart 管理，不要直接跑 start.sh"
    exit 1
fi
./sing-box check -c ./config.json || exit 1
nohup ./sing-box run -c ./config.json > singbox.log 2>&1 &
echo "sing-box 已启动 (PID $!)"
nohup ./run-cloudflared.sh > cloudflared.log 2>&1 &
echo "cloudflared 已启动 (PID $!)"
echo "等 20 秒后看 cloudflared.log 里出现 'Registered tunnel connection' 即表示隧道已通"
EOS
chmod +x "$INSTALL_DIR/start.sh"

cat > "$INSTALL_DIR/stop.sh" <<'EOS'
#!/bin/bash
cd "$(dirname "$0")"
if command -v rc-service >/dev/null 2>&1 && [ -f /etc/init.d/vless-argo-clean-singbox ]; then
    rc-service vless-argo-clean-singbox stop 2>/dev/null || true
    rc-service vless-argo-clean-cloudflared stop 2>/dev/null || true
else
    pkill -f "vless-argo-clean/sing-box run" 2>/dev/null || true
    pkill -f "vless-argo-clean/cloudflared" 2>/dev/null || true
fi
echo "已停止"
EOS
chmod +x "$INSTALL_DIR/stop.sh"

printf '%s\n' "$CLIENT_LINK" > "$INSTALL_DIR/client.txt"

if [ "$DRY_RUN" -eq 1 ]; then
    echo "dry-run 完成，文件在 $INSTALL_DIR（未下载、未装服务、未启动）"
    echo "客户端链接：$CLIENT_LINK"
    if [ "$TUNNEL_MODE" = "temporary" ]; then
        echo "注意：临时隧道的真实域名要等 cloudflared 启动后才分配，上面链接里的 __TEMPORARY_DOMAIN__ 只是占位，启动后脚本会从日志里解析真实域名并重写 client.txt"
    fi
    exit 0
fi

ARCH="$(uname -m)"
case "$ARCH" in
    x86_64|amd64) SB_ARCH="amd64"; CF_ARCH="amd64" ;;
    aarch64|arm64) SB_ARCH="arm64"; CF_ARCH="arm64" ;;
    *) echo "错误：不支持的架构 $ARCH" >&2; exit 1 ;;
esac

if [ ! -x "$INSTALL_DIR/sing-box" ]; then
    SB_VER="$(curl -fsSL https://api.github.com/repos/SagerNet/sing-box/releases/latest 2>/dev/null \
        | grep '"tag_name"' | head -1 | sed 's/.*: "\(.*\)".*/\1/' || true)"
    [ -n "$SB_VER" ] || SB_VER="v1.14.2"
    echo "下载 sing-box $SB_VER（官方 GitHub）..."
    curl -fsSL -o /tmp/sing-box.tar.gz \
        "https://github.com/SagerNet/sing-box/releases/download/${SB_VER}/sing-box-${SB_VER#v}-linux-${SB_ARCH}.tar.gz"
    tar xzf /tmp/sing-box.tar.gz -C /tmp
    cp "/tmp/sing-box-${SB_VER#v}-linux-${SB_ARCH}/sing-box" "$INSTALL_DIR/sing-box"
    chmod +x "$INSTALL_DIR/sing-box"
    rm -rf /tmp/sing-box.tar.gz "/tmp/sing-box-${SB_VER#v}-linux-${SB_ARCH}"
fi

if [ ! -x "$INSTALL_DIR/cloudflared" ]; then
    echo "下载 cloudflared（官方 GitHub）..."
    curl -fsSL -o "$INSTALL_DIR/cloudflared" \
        "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${CF_ARCH}"
    chmod +x "$INSTALL_DIR/cloudflared"
fi

"$INSTALL_DIR/sing-box" check -c "$INSTALL_DIR/config.json"

if [ "$USE_SYSTEMD" -eq 1 ] && [ -d /run/systemd/system ] && [ "$(id -u)" -eq 0 ]; then
    cat > /etc/systemd/system/vless-argo-clean-singbox.service <<EOF
[Unit]
Description=sing-box vless-argo-clean
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=${INSTALL_DIR}/sing-box run -c ${INSTALL_DIR}/config.json
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    cat > /etc/systemd/system/vless-argo-clean-cloudflared.service <<EOF
[Unit]
Description=cloudflared vless-argo-clean
After=network-online.target vless-argo-clean-singbox.service
Wants=network-online.target

[Service]
ExecStart=${INSTALL_DIR}/run-cloudflared.sh
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable vless-argo-clean-singbox vless-argo-clean-cloudflared
    # 关键：不能只用 enable --now——服务已在运行时它不会重启，旧进程会继续
    # 用旧的 .env/run-cloudflared.sh 跑，切换隧道类型（或换 Token/域名）后
    # 必须显式 restart 一次，新配置才生效
    systemctl restart vless-argo-clean-singbox vless-argo-clean-cloudflared
    if [ "$MODE_SWITCHED" -eq 1 ]; then
        echo "隧道类型已切换，argo 已重新启动一次（新模式：$TUNNEL_MODE）"
    fi
    sleep 8
    journalctl -u vless-argo-clean-cloudflared --no-pager -n 20 2>/dev/null | tail -20 || true
else
    if command -v rc-service >/dev/null 2>&1; then
        echo "检测到 OpenRC（Alpine），改用 /etc/init.d 守护服务"
    elif [ "$USE_SYSTEMD" -eq 1 ]; then
        echo "提示：没有 systemd 或不是 root，改用 start.sh 手动启停"
    fi
    # 非 systemd：先停掉旧进程再启动，否则旧 sing-box 还占着 8002、
    # 旧 cloudflared 还连着旧隧道，新进程起不来或新旧隧道同时在线。
    # 只杀 cwd 在本安装目录的进程，不碰四合一的 /etc/sing-box 进程。
    if [ -x "$INSTALL_DIR/stop.sh" ]; then (cd "$INSTALL_DIR" && ./stop.sh) 2>/dev/null || true; fi
    for pid in $(pgrep -f "sing-box run" 2>/dev/null || true) $(pgrep -f cloudflared 2>/dev/null || true); do
        if [ -r "/proc/$pid/cwd" ] && [ "$(readlink "/proc/$pid/cwd" 2>/dev/null)" = "$INSTALL_DIR" ]; then
            kill "$pid" 2>/dev/null || true
        fi
    done
    sleep 2
    if command -v rc-service >/dev/null 2>&1; then
        # OpenRC（Alpine）：写守护脚本，进程挂了自动拉起 + 健康检查
        cat > /etc/init.d/vless-argo-clean-singbox <<'EOF'
#!/sbin/openrc-run
# vless-argo-clean sing-box - Alpine OpenRC service with supervise-daemon
# 进程死了自动拉起（respawn），每 30 秒检查监听端口，端口没了也自动重启
# 安装：cp vless-argo-clean-singbox.init /etc/init.d/vless-argo-clean-singbox && chmod +x /etc/init.d/vless-argo-clean-singbox && rc-service vless-argo-clean-singbox restart
# 非默认安装目录时，把下面路径里的 __INSTALL_DIR__ 换成实际目录

description="sing-box vless-argo-clean"
supervisor=supervise-daemon

command="__INSTALL_DIR__/sing-box"
command_args="run -c __INSTALL_DIR__/config.json"
pidfile="/run/vless-argo-clean-singbox.pid"

respawn_delay=5
respawn_max=0
respawn_period=60

output_log="__INSTALL_DIR__/singbox.log"
error_log="__INSTALL_DIR__/singbox.err"

healthcheck_timer=30
healthcheck_delay=10

healthcheck() {
    # 从配置里取监听端口（clean 版只有一个 vless 入站），看它是不是在监听
    local port
    port=$(grep -m1 -o '"listen_port": *[0-9]*' __INSTALL_DIR__/config.json | grep -o '[0-9]*$')
    [ -n "$port" ] || return 1
    if command -v ss >/dev/null 2>&1; then
        ss -ltn | grep -q ":${port} "
    elif command -v netstat >/dev/null 2>&1; then
        netstat -ltn | grep -q ":${port} "
    else
        # 兜底：ss 和 netstat 都没有时直接读 /proc/net/tcp*，
        # 端口是 4 位大写十六进制；没有这层兜底，缺命令会让健康检查
        # 永远失败、OpenRC 每 30 秒重启一次正常服务
        local hex
        hex=$(printf '%04X' "$port")
        grep -q ":$hex " /proc/net/tcp /proc/net/tcp6 2>/dev/null
    fi
}
EOF
        cat > /etc/init.d/vless-argo-clean-cloudflared <<'EOF'
#!/sbin/openrc-run
# vless-argo-clean cloudflared - Alpine OpenRC service with supervise-daemon
# 进程死了自动拉起（respawn），每 60 秒检查隧道注册，丢了也自动重启
# 安装：cp vless-argo-clean-cloudflared.init /etc/init.d/vless-argo-clean-cloudflared && chmod +x /etc/init.d/vless-argo-clean-cloudflared && rc-service vless-argo-clean-cloudflared restart
# v2 (2026-12-05)：跟 argo.init 同一个坑——cloudflared 日志全走 stderr，
# 原版 error_log 分到 cloudflared.err，健康检查在 cloudflared.log 里永远找不到信号；
# 现两路都写 cloudflared.log，启动时先清日志。
# 非默认安装目录时，把下面路径里的 __INSTALL_DIR__ 换成实际目录

description="cloudflared vless-argo-clean"
supervisor=supervise-daemon

# 直接监管 run-cloudflared.sh：它最后 exec 成 cloudflared 本体，
# 固定隧道（从 .env 取 Token）和临时隧道（--url）两种模式都在里面，
# 守护盯的是最终的 cloudflared 进程
command="__INSTALL_DIR__/run-cloudflared.sh"
pidfile="/run/vless-argo-clean-cloudflared.pid"

respawn_delay=5
respawn_max=0
respawn_period=60

# 日志仍写原来的 cloudflared.log，安装脚本从这里取临时域名，别改路径
# cloudflared 的日志全走 stderr，stdout 是空的，所以 error_log 必须也指向
# cloudflared.log（两路都用 O_APPEND 打开，不会互相覆盖）
output_log="__INSTALL_DIR__/cloudflared.log"
error_log="__INSTALL_DIR__/cloudflared.log"

healthcheck_timer=60
healthcheck_delay=30

start_pre() {
    # 每次启动先清日志：supervise-daemon 是 O_APPEND 写日志，不清会越积越长
    : > __INSTALL_DIR__/cloudflared.log
}

healthcheck() {
    # 固定隧道注册成功会写 "Registered tunnel connection"，
    # 临时隧道会写出 trycloudflare.com 域名；两个有一个就算健康
    grep -q -e 'Registered tunnel connection' -e 'trycloudflare.com' __INSTALL_DIR__/cloudflared.log
}
EOF
        sed -i "s|__INSTALL_DIR__|$INSTALL_DIR|g" /etc/init.d/vless-argo-clean-singbox /etc/init.d/vless-argo-clean-cloudflared
        chmod +x /etc/init.d/vless-argo-clean-singbox /etc/init.d/vless-argo-clean-cloudflared
        rc-update add vless-argo-clean-singbox default >/dev/null 2>&1
        rc-update add vless-argo-clean-cloudflared default >/dev/null 2>&1
        rc-service vless-argo-clean-singbox restart
        rc-service vless-argo-clean-cloudflared restart
    else
        (cd "$INSTALL_DIR" && ./start.sh)
    fi
    if [ "$MODE_SWITCHED" -eq 1 ]; then
        echo "隧道类型已切换，argo 已重新启动一次（新模式：$TUNNEL_MODE）"
    fi
    if [ "$TUNNEL_MODE" = "temporary" ]; then
        echo "临时隧道启动中，正在等 cloudflared 分配域名……"
    else
        sleep 20
        grep -h "Registered tunnel connection" "$INSTALL_DIR/cloudflared.log" 2>/dev/null \
            && echo "隧道已注册成功" \
            || echo "警告：cloudflared.log 里还没看到 Registered tunnel connection，请先确认 Cloudflare 端的 hostname 已建好，再看日志排查"
    fi
fi

# 临时隧道：启动后从日志解析真实域名，覆盖占位链接
if [ "$TUNNEL_MODE" = "temporary" ]; then
    if wait_for_temporary_domain; then
        DOMAIN="$(sed -n 's|.*@\([^:]*\):443.*|\1|p' "$INSTALL_DIR/client.txt" | head -1)"
        CLIENT_LINK="$(cat "$INSTALL_DIR/client.txt")"
    fi
fi

echo
echo "完成。客户端链接（也已写入 $INSTALL_DIR/client.txt）："
echo "$CLIENT_LINK"
echo
if [ "$TUNNEL_MODE" = "temporary" ]; then
    echo "参数：隧道类型=临时（域名每次重启都会变，重启后脚本会自动更新 client.txt），本地端口=$LOCAL_PORT，WS 路径=$WS_PATH，UUID=$CLIENT_UUID"
    echo "注意：临时隧道只适合临时测试，进程一停节点就没了；长期用请选固定隧道"
else
    echo "参数：域名=$DOMAIN，本地端口=$LOCAL_PORT，WS 路径=$WS_PATH，UUID=$CLIENT_UUID"
    echo "换域名：改 Cloudflare 端 hostname 后，用新域名重新跑一遍本脚本即可（会覆盖配置并重启）"
fi
