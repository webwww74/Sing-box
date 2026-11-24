#!/usr/bin/env bash
# 改版说明（基于用户上传的 sbh.sh，UTF-16 已转 UTF-8）：
# - 删除 3000 端口 HTTP 服务：index.js / app.py 里的 /、/sub、/ps 三个路由
#   及 server.listen / start_http_server，节点本身不受影响（见下方补丁）
# - 补丁在 wget 下载后、混淆前执行，每次安装都会重新删一遍，不怕原版更新覆盖
# - 其余逻辑与原版一致；删完后节点只能在 VPS 上 cat sub.txt 查看，
#   不能再通过 http://服务器:3000/sub 远程取订阅

set -e
export UUID=${UUID:-$(cat /proc/sys/kernel/random/uuid 2>/dev/null)}
export DEBIAN_FRONTEND=noninteractive

# 安装目录
APP_DIR="/opt/myapp"
STATE_FILE="${APP_DIR}/.project_type"
APP_NAME=$(tr -dc a-z </dev/urandom | head -c 6)
export ARGO_PORT=${ARGO_PORT:-'8001'} 
export ARGO_DOMAIN=${ARGO_DOMAIN}
export ARGO_AUTH=${ARGO_AUTH}
export NEZHA_SERVER=${NEZHA_SERVER}
export NEZHA_PORT=${NEZHA_PORT}
export NEZHA_KEY=${NEZHA_KEY}
export SUB_PATH=${SUB_PATH}

[[ $EUID -ne 0 ]] && echo -e "\033[1;91m请root用户下运行脚本，输入：sudo -i 切换到root用户后再次运行！\033[0m" && exit 1

# 运行前先清理可能重复运行的旧进程
pkill -f '\.npm/' >/dev/null 2>&1 || true
pkill -f '\.cache/' >/dev/null 2>&1 || true

# 卸载模式：支持 -u 或 uninstall
if [[ "$1" == "-u" || "$1" == "u" || "$1" == "uninstall" ]]; then
    echo "执行卸载操作..."

    if [[ -f "${STATE_FILE}" ]]; then
        INSTALLED_TYPE=$(cat "${STATE_FILE}")
        echo "检测到已安装项目: ${INSTALLED_TYPE}"
    else
        echo "未检测到项目状态文件，将执行清理..."
        INSTALLED_TYPE="unknown"
    fi
    
    # 清理进程和pm2
    pkill -f '\.npm/' >/dev/null 2>&1 || true
    pkill -f '\.cache/' >/dev/null 2>&1 || true
    pm2 delete all 2>/dev/null || true
    pm2 save >/dev/null 2>&1 || true

    echo "删除 PM2 开机自启"
    pm2 unstartup systemd -u root --hp /root >/dev/null 2>&1 || true

    echo "删除项目目录"
    rm -rf "${APP_DIR}"

    echo ""
    echo -e "\e[1;32m卸载完成\033[0m"
    exit 0
fi

# 随机选择项目类型
if [[ "$1" == "-js" || "$1" == "js" || "$1" == "nodejs" ]]; then
    PROJECT_TYPE="nodejs"
elif [[ "$1" == "-py" || "$1" == "py" || "$1" == "python" ]]; then
    PROJECT_TYPE="python"
elif [[ -z "$1" ]]; then
    RANDOM_CHOICE=$((RANDOM % 2))
    if [[ $RANDOM_CHOICE -eq 0 ]]; then
        PROJECT_TYPE="nodejs"
        echo -e "\e[1;33m未指定项目类型，随机选择: Nodejs\033[0m"
    else
        PROJECT_TYPE="python"
        echo -e "\e[1;33m未指定项目类型，随机选择: Python\033[0m"
    fi
else
    echo -e "\e[1;31m错误：无效参数\033[0m"
    echo "用法："
    echo "  bash install.sh         随机选择 Nodejs 或 Python 项目"
    echo "  bash install.sh -js     启动 Node.js 项目"
    echo "  bash install.sh -py     启动 Python 项目"
    echo "  bash install.sh -u      卸载项目"
    exit 1
fi

# 安装公共依赖
echo "安装依赖中，请稍等..."

apt-get update -qq

apt-get install -y -qq \
curl \
wget \
git \
ca-certificates \
gnupg >/dev/null 2>&1

mkdir -p "${APP_DIR}"
echo "${PROJECT_TYPE}" > "${STATE_FILE}"
cd "${APP_DIR}"

# Node.js 项目流程
if [[ "$PROJECT_TYPE" == "nodejs" ]]; then
    if ! command -v node &> /dev/null; then
        echo "正在安装 Node.js，请稍等..."
        curl -fsSL https://deb.nodesource.com/setup_current.x | bash - >/dev/null 2>&1
        apt-get install -y -qq nodejs >/dev/null 2>&1
    else
        echo "Node.js 已安装，跳过"
    fi

    if ! command -v pm2 &> /dev/null; then
        echo "正在安装 PM2，请稍等..."
        npm install -g pm2 >/dev/null 2>&1
    else
        echo "PM2 已安装，跳过"
    fi

    echo "下载核心文件..."
    wget -q -O index.html https://raw.githubusercontent.com/eooce/node-ws/main/index.html
    wget -q -O index.js https://raw.githubusercontent.com/eooce/Sing-box/main/nodejs/index.js

    echo "删除 3000 端口 HTTP 服务..."
    node - <<'NODE_PATCH_EOF'
// 删除 index.js 里的 3000 端口 HTTP 服务（/、/sub、/ps）
// 只删 HTTP 层，不动下载 disbot / spawn / 环境变量 / main()
const fs = require('fs');
let s = fs.readFileSync('index.js', 'utf8');
const before = s;
if (!s.includes('3000') && !s.includes('server.listen') && !s.includes('createServer')) {
  console.log('index.js: 已无 3000 相关代码，跳过');
  process.exit(0);
}
// 1. 删除 PORT 定义和 http 引入
s = s.replace(/^const PORT = .*$\n/m, '');
s = s.replace(/^const http = require\('http'\);\n/m, '');
// 2. 删除 // HTTP 到 // 主函数 之间的整段 createServer（含 /、/sub、/ps）
const start = s.indexOf('// HTTP');
const end = s.indexOf('// 主函数');
if (start === -1 || end === -1 || end <= start) {
  console.error('未找到 HTTP 代码块边界，停止');
  process.exit(1);
}
s = s.slice(0, start) + s.slice(end);
// 3. 删除 main() 里打印 HTTP 地址的两行
s = s.split('\n').filter(l => !l.includes('HTTP: http://localhost') && !l.includes('Sub: http://localhost')).join('\n');
// 4. 删除 server.listen
s = s.replace(/^server\.listen\(.*$\n/m, '');
if (s.includes('3000') || s.includes('server.listen') || s.includes('createServer') || s.includes("'/ps'") || s.includes('"/ps"')) {
  console.error('删除后仍残留 3000 相关代码');
  process.exit(1);
}
if (!s.includes('downloadFile') || !s.includes('disbot') || !s.includes('spawn(binaryPath') || !s.includes('main();')) {
  console.error('核心启动逻辑被误删，停止');
  process.exit(1);
}
// 5. 保活：原来靠 server.listen 撑住事件循环，删掉后用定时器兜底
//    子进程 disbot 本身也会撑住循环，这行只是双保险；SIGINT 处理仍在，会正常退出
s = s.replace(/^main\(\);\s*$/m, 'main();\n\n// HTTP 服务已删除，节点由 disbot 子进程提供；定时器仅用于保活\nsetInterval(() => {}, 60000);\n');
fs.writeFileSync('index.js', s);
console.log('index.js: 已删除 3000 端口 HTTP 服务');
NODE_PATCH_EOF
    node --check index.js

    echo "初始化 npm ..."
    npm init -y >/dev/null 2>&1

    echo "安装项目依赖中, 请稍等..."
    npm install axios ws javascript-obfuscator >/dev/null 2>&1
    
    echo "配置环境变量..."
    echo "UUID=${UUID}" > "${APP_DIR}/.env"
    echo "SHOW_LOG=no" >> "${APP_DIR}/.env"
    [[ -n "${SUB_PATH}" ]] && echo "SUB_PATH=${SUB_PATH}" >> "${APP_DIR}/.env"
    [[ -n "${NEZHA_SERVER}" ]] && echo "NEZHA_SERVER=${NEZHA_SERVER}" >> "${APP_DIR}/.env"
    [[ -n "${NEZHA_PORT}" ]] && echo "NEZHA_PORT=${NEZHA_PORT}" >> "${APP_DIR}/.env"
    [[ -n "${NEZHA_KEY}" ]] && echo "NEZHA_KEY=${NEZHA_KEY}" >> "${APP_DIR}/.env"
    [[ -n "${ARGO_DOMAIN}" ]] && echo "ARGO_DOMAIN=${ARGO_DOMAIN}" >> "${APP_DIR}/.env"
    [[ -n "${ARGO_AUTH}" ]] && echo "ARGO_AUTH=${ARGO_AUTH}" >> "${APP_DIR}/.env"
    [[ -n "${ARGO_PORT}" ]] && echo "ARGO_PORT=${ARGO_PORT}" >> "${APP_DIR}/.env"

    echo "正在混淆文件..."
    npx javascript-obfuscator index.js \
    --output ${APP_NAME}.js \
    --compact true \
    --control-flow-flattening true \
    --control-flow-flattening-threshold 0.5 \
    --dead-code-injection true \
    --dead-code-injection-threshold 0.2 \
    --string-array true \
    --string-array-threshold 0.75 \
    --rename-globals false \
    >/dev/null 2>&1

    rm -f index.js  >/dev/null 2>&1

    echo "启动项目..."
    set -a; source "${APP_DIR}/.env"; set +a
    pm2 start ${APP_NAME}.js --name "${APP_NAME}" >/dev/null 2>&1

# Python 项目流程
elif [[ "$PROJECT_TYPE" == "python" ]]; then
    if ! command -v python3 &> /dev/null; then
        echo "正在安装 Python3，请稍等..."
        apt-get install -y -qq python3 python3-venv python3-pip >/dev/null 2>&1
    else
        echo "Python3 已安装，跳过"
    fi
    
    if ! command -v python3 &> /dev/null; then
        echo -e "\e[1;31mPython3 安装失败\033[0m"
        exit 1
    fi

    echo "正在安装 PM2 ..."
    if ! command -v pm2 &> /dev/null; then
        if ! command -v node &> /dev/null; then
            curl -fsSL https://deb.nodesource.com/setup_current.x | bash - >/dev/null 2>&1
            apt-get install -y -qq nodejs >/dev/null 2>&1
        fi
        npm install -g pm2 >/dev/null 2>&1
    fi

    echo "下载 Python 项目文件..."
    wget -q -O app.py https://raw.githubusercontent.com/eooce/Sing-box/main/python/app.py
    wget -q -O index.html https://github.com/eooce/python-ws/raw/refs/heads/main/index.html

    echo "删除 3000 端口 HTTP 服务..."
    python3 - <<'PY_PATCH_EOF'
# 删除 app.py 里的 3000 端口 HTTP 服务（/、/sub、/ps）
# 只删 HTTP 层，不动下载 sbsh / Popen / 环境变量 / main() / while True 保活
import sys

with open('app.py', encoding='utf-8') as f:
    s = f.read()

if '3000' not in s and 'start_http_server' not in s:
    print('app.py: 已无 3000 相关代码，跳过')
    sys.exit(0)

lines = s.split('\n')
out = []
i = 0
while i < len(lines):
    line = lines[i]
    # 删除 http.server / socketserver 引入、PORT / SUB_PATH 定义
    if line.startswith('import http.server') or line.startswith('import socketserver'):
        i += 1
        continue
    if line.startswith('PORT = ') and '3000' in line:
        i += 1
        continue
    if line.startswith('SUB_PATH = '):
        i += 1
        continue
    # 删除 CustomHTTPRequestHandler 整个类，到 def start_http_server 为止
    if line.startswith('class CustomHTTPRequestHandler'):
        while i < len(lines) and not lines[i].startswith('def start_http_server'):
            i += 1
        continue
    # 删除 start_http_server 整个函数，到 def cleanup 为止
    if line.startswith('def start_http_server'):
        while i < len(lines) and not lines[i].startswith('def cleanup'):
            i += 1
        continue
    # main() 里删除 HTTP 相关行
    if 'httpd = None' in line or 'httpd = start_http_server()' in line:
        i += 1
        continue
    if '# 启动HTTP服务器' in line:
        i += 1
        continue
    if 'HTTP server is running on' in line:
        i += 1
        continue
    if line.strip() == 'if httpd:':
        # 跳过 if httpd: 及其下一行 httpd.shutdown()
        i += 2
        continue
    out.append(line)
    i += 1

s = '\n'.join(out)
if '3000' in s or 'start_http_server' in s or 'CustomHTTPRequestHandler' in s or 'http.server' in s or 'socketserver' in s or "'/ps'" in s or '"/ps"' in s:
    print('删除后仍残留 3000 相关代码', file=sys.stderr)
    sys.exit(1)
if 'download_file' not in s or 'sbsh' not in s or 'subprocess.Popen' not in s or 'while True:' not in s:
    print('核心启动逻辑被误删，停止', file=sys.stderr)
    sys.exit(1)
with open('app.py', 'w', encoding='utf-8') as f:
    f.write(s)
print('app.py: 已删除 3000 端口 HTTP 服务')
PY_PATCH_EOF
    python3 -m py_compile app.py
    echo "创建 Python 虚拟环境..."
    python3 -m venv venv
    source venv/bin/activate

    echo "配置环境变量..."
    echo "UUID=${UUID}" > "${APP_DIR}/.env"
    echo "SHOW_LOG=no" >> "${APP_DIR}/.env"
    [[ -n "${SUB_PATH}" ]] && echo "SUB_PATH=${SUB_PATH}" >> "${APP_DIR}/.env"
    [[ -n "${NEZHA_SERVER}" ]] && echo "NEZHA_SERVER=${NEZHA_SERVER}" >> "${APP_DIR}/.env"
    [[ -n "${NEZHA_PORT}" ]] && echo "NEZHA_PORT=${NEZHA_PORT}" >> "${APP_DIR}/.env"
    [[ -n "${NEZHA_KEY}" ]] && echo "NEZHA_KEY=${NEZHA_KEY}" >> "${APP_DIR}/.env"
    [[ -n "${ARGO_DOMAIN}" ]] && echo "ARGO_DOMAIN=${ARGO_DOMAIN}" >> "${APP_DIR}/.env"
    [[ -n "${ARGO_AUTH}" ]] && echo "ARGO_AUTH=${ARGO_AUTH}" >> "${APP_DIR}/.env"
    [[ -n "${ARGO_PORT}" ]] && echo "ARGO_PORT=${ARGO_PORT}" >> "${APP_DIR}/.env"

    echo "正在混淆 Python 代码..."
    # 读取文件内容并进行 JSON 转义
    CODE_JSON=$(cat app.py | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')
    
    # 调用混淆 API 并提取 obfuscated 字段
    OBFUSCATED=$(curl -s -X POST https://obf.eooce.com/api/obfuscate \
        -H "Content-Type: application/json" \
        -d "{\"code\": ${CODE_JSON}}" | \
        grep -o '"obfuscated":"[^"]*"' | \
        sed 's/"obfuscated":"//' | \
        sed 's/"$//' | \
        sed 's/\\n/\n/g' | \
        sed 's/\\"/"/g' | \
        sed 's/\\\\/\\/g')
    
    if [[ -n "${OBFUSCATED}" ]]; then
        echo "${OBFUSCATED}" > ${APP_NAME}.py
        rm -f app.py  >/dev/null 2>&1
    else
        echo -e "\e[1;33m警告：代码混淆失败，使用原始代码\033[0m"
    fi

    echo "启动 Python 项目..."
    set -a; source "${APP_DIR}/.env"; set +a
    pm2 start ${APP_NAME}.py \
        --name "${APP_NAME}" \
        --interpreter "${APP_DIR}/venv/bin/python3" \
        >/dev/null 2>&1
fi

# 保存pm2开机自启
pm2 startup systemd -u root --hp /root >/dev/null 2>&1
pm2 save >/dev/null 2>&1

echo "请稍等35秒，等待项目启动并生成节点..."
sleep 35

echo ""
echo -e "\e[1;32m安装完成\033[0m"
echo ""
echo "项目类型: ${PROJECT_TYPE}"
echo "APP_NAME: ${APP_NAME}"
echo "节点信息如下: "
if [ "$PROJECT_TYPE" == "nodejs" ]; then
    cat ${APP_DIR}/.npm/sub.txt
elif [ "$PROJECT_TYPE" == "python" ]; then
    cat ${APP_DIR}/.cache/sub.txt
fi
echo ""
exit 0