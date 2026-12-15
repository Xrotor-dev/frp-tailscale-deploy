#!/usr/bin/env bash
# =============================================================================
# deploy.sh
#   frp（P2P 打洞 / 经 VPS 中转，部署时选择）+ Tailscale（Peer Relay / 自建 DERP）交互式一键部署
#
#   适用系统：Debian 12 / Debian 13，amd64 / arm64，由 systemd 管理
#   运行方式：以 root 身份在交互式 SSH 终端中执行
#       bash deploy.sh               交互式部署（再次运行即重新部署所选组件）
#       bash deploy.sh --self-test   只在临时目录生成配置并自检，不修改系统
#       bash deploy.sh --help
#
#   原则：不执行 apt upgrade；不修改 SSH 配置（系统加固请用 server-hardening）；
#         本机 UFW 已启用时只放行所部署组件的端口；所有密钥只写入本机与导出目录。
# =============================================================================

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
LOCK_FILE=/run/lock/deploy-frp-tailscale.lock
# 本脚本添加的 UFW 规则带注释「frp-tailscale-deploy:组件」，重新部署时按它删除旧规则
UFW_TAG=frp-tailscale-deploy
TS_MIN_RELAY=1.86.0
# 导出目录为 /root/<项目名称>；目录内的标记文件表示由本脚本创建，重新部署时可以覆盖
EXPORT_MARK=.deploy-export
# 客户端安装脚本会用到的官方安装包（部署时取得其 SHA256，写入安装脚本供下载后校验）
CLIENT_ASSETS=(windows_amd64.zip windows_arm64.zip linux_amd64.tar.gz linux_arm64.tar.gz linux_arm_hf.tar.gz linux_arm.tar.gz)

# ---------------------------------------------------------------- 全局状态 ----
WORK=""; HELPER=""
POLICY_ACTIVE=0; POLICY_HAD=0
PHASE='初始化'
FW_LINES=(); CLAIMED=(); FW_COMP=""; UFW_OPENED=()
APT_OPTS=(-o DPkg::Lock::Timeout=600 -o Acquire::Retries=3 -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30)
APT_UPDATED=0
ARCH=""; CODENAME=""; OS_NAME=""; SERVER_IP=""
PROJECT=""; EXPORT_ROOT=""
CURRENT_HOST=""; NEW_HOST=""; CHANGE_HOST=0; PRESERVE_CLOUD=0
WANT_FRP=0; WANT_TS=0; WANT_DERP=0
DONE_FRP=0; DONE_TS=0; DONE_DERP=0; EXPORTED=0
OFF_FRP_LINUX=(); OFF_FRP_WIN=(); OFF_TS=(); OFF_GO=()

# frp（FRP_DL：在线下载来源 github / nju / ghfast / ghproxy / custom）
# FRP_MODE：fallback = P2P 打洞优先，打不通改走 VPS 中转；stcp = 强制经 VPS 中转
FRP_SRC=""; FRP_DL=""; GH_PREFIX=""; FRP_LOCAL=""; FRP_VERSION=""; FRP_TGZ=""
FRP_WIN_SRC=download; FRP_WIN_LOCAL=""; FRP_WIN_VERSION=""; FRP_WIN_ARCH=amd64; declare -A CLIENT_SHA=()
FRPS_PORT=0; FRP_WEB=0; FRP_WEB_PORT=0; FRP_WEB_USER=""; FRP_WEB_PASSWORD=""
FRP_TARGET_PORT=0; FRP_VISITOR_PORT=0; FRP_MODE=fallback; FRP_TIMEOUT=10000
FRP_PROTOCOL=quic; FRP_KEEP=1; FRP_STUN=""; FRP_CERT_DAYS=3650
FRP_TOKEN=""; FRP_XTCP_KEY=""; FRP_STCP_KEY=""

# Tailscale
TS_SRC=""; TS_LOCAL=""; TS_VER_HINT=""; TS_INSTALLED_VER=""; TS_TARGET_VER=""
TS_DEB=""; TS_DEB_VER=""; TS_DEB_SHA=""
TS_PORT=41641; TS_LOGIN=url; TS_AUTHKEY=""; TS_HOSTNAME=""
TS_ACCEPT_DNS=0; TS_SSH=0; TS_IP4=""
TS_TAG=tag:relay; TS_TAGGED=0; TS_OWNER=""
RELAY_ENABLE=0; RELAY_PORT=0; RELAY_STATIC=0

# DERP
GO_SRC=""; GO_LOCAL=""; GO_BASE=""; GO_BIN=""; KEEP_GO=0
GOPROXY_URL=""; GO_SUMDB=sum.golang.org; DERP_PORT=0; STUN_PORT=0; DERP_CERT_DAYS=3650
DERP_REGION_ID=0; DERP_REGION_CODE=""; DERP_REGION_NAME=""; DERP_OMIT=0; DERP_IPV6=none
DERP_CERTNAME=""; DERP_USER=derper

# ----------------------------------------------------------------- 输出交互 ----
# 输出风格：[信息] 蓝、[完成] 绿、[注意] 黄、[错误] 红；「==> 标题」为步骤；「? 」开头为需要输入
RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m'; BOLD=$'\033[1m'; NC=$'\033[0m'
LINE='------------------------------------------------------------'
banner() { printf '\n%s%s==\n   %s\n%s==%s\n' "$BOLD" "${LINE//-/=}" "$*" "${LINE//-/=}" "$NC"; }
step()  { printf '\n%s==> %s%s\n' "$BLUE$BOLD" "$*" "$NC"; }
sub()   { printf '\n  %s：\n' "$*"; }
# hint 文本：步骤内的说明（缩进两格，不带标签）
hint()  { printf '  %s\n' "$*"; }
note()  { printf '%s %s\n' "${BLUE}[信息]${NC}" "$*"; }
# 摘要框：frame_open 标题 [颜色]、frame_close [颜色]
frame_open()  { printf '\n%s==================== %s ====================%s\n' "${2:-$BOLD}" "$1" "$NC"; }
frame_close() { printf '%s==================================================%s\n' "${1:-$BOLD}" "$NC"; }
# recommend 第一行 [后续行...]：显示推荐的默认设置
recommend() {
    local l
    printf '%s %s\n' "${BLUE}[推荐]${NC}" "$1"; shift
    for l in "$@"; do printf '       %s\n' "$l"; done
}
ok()    { printf '%s %s\n' "${GREEN}[完成]${NC}" "$*"; }
warn()  { printf '%s %s\n' "${YELLOW}[注意]${NC}" "$*" >&2; }
die()   { printf '%s %s\n' "${RED}[错误]${NC}" "$*" >&2; exit 1; }

# 读取一行输入，提示以「? 」开头
read_q() {
    local __dest=$1 __prompt=$2 __hidden=${3-}
    if [[ $__hidden == hidden ]]; then
        IFS= read -r -s -p "$BOLD?$NC ${__prompt}" "$__dest" || die '输入已中断。'
        printf '\n'
    else
        IFS= read -r -p "$BOLD?$NC ${__prompt}" "$__dest" || die '输入已中断。'
    fi
}

ask() {
    local __dest=$1 __prompt=$2 __default=${3-} __reply
    if [[ -n $__default ]]; then
        read_q __reply "$__prompt [默认: $__default]: "
    else
        read_q __reply "$__prompt: "
    fi
    printf -v "$__dest" '%s' "${__reply:-$__default}"
}

ask_hidden() {
    local __dest=$1 __prompt=$2 __reply
    read_q __reply "$__prompt: " hidden
    printf -v "$__dest" '%s' "$__reply"
}

yesno() {
    local __prompt=$1 __default=${2:-n} __reply
    while :; do
        if [[ $__default == y ]]; then
            read_q __reply "$__prompt [Y/n]: "
        else
            read_q __reply "$__prompt [y/N]: "
        fi
        case ${__reply:-$__default} in
            y|Y|yes|YES|是) return 0 ;;
            n|N|no|NO|否) return 1 ;;
            *) warn '请输入 y 或 n' ;;
        esac
    done
}

ask_int() {
    local __dest=$1 __prompt=$2 __default=$3 __min=$4 __max=$5 __value
    while :; do
        ask __value "$__prompt" "$__default"
        if [[ $__value =~ ^[0-9]{1,8}$ ]] && (( 10#$__value >= __min && 10#$__value <= __max )); then
            printf -v "$__dest" '%s' "$((10#$__value))"
            return 0
        fi
        warn "请输入 ${__min}～${__max} 之间的整数"
    done
}

# choose_key 变量名 标题 默认键 键1 说明1 键2 说明2 ...
choose_key() {
    local __dest=$1 __title=$2 __defkey=$3; shift 3
    local -a __keys=() __labels=()
    local __i __def=1 __n
    while (( $# >= 2 )); do __keys+=("$1"); __labels+=("$2"); shift 2; done
    printf '  %s\n' "$__title"
    for __i in "${!__keys[@]}"; do
        printf '    %d) %s\n' "$((__i + 1))" "${__labels[__i]}"
        if [[ ${__keys[__i]} == "$__defkey" ]]; then __def=$((__i + 1)); fi
    done
    ask_int __n '请选择' "$__def" 1 "${#__keys[@]}"
    printf -v "$__dest" '%s' "${__keys[__n - 1]}"
}

# pick_file 变量名 标题 文件...
pick_file() {
    local __dest=$1 __title=$2; shift 2
    local -a __files=("$@")
    local __i __n
    if (( ${#__files[@]} == 1 )); then
        printf -v "$__dest" '%s' "${__files[0]}"
        note "使用：${__files[0]##*/}"
        return 0
    fi
    printf '  %s\n' "$__title"
    for __i in "${!__files[@]}"; do printf '    %d) %s\n' "$((__i + 1))" "${__files[__i]##*/}"; done
    ask_int __n '请选择（默认最新）' "${#__files[@]}" 1 "${#__files[@]}"
    printf -v "$__dest" '%s' "${__files[__n - 1]}"
}

ask_secret() {
    local __dest=$1 __label=$2 __v
    while :; do
        read_q __v "$__label（留空自动生成，或输入至少 16 个字符）: "
        if [[ -z $__v ]]; then
            __v=$(openssl rand -hex 32)
            note '已生成。'
            break
        fi
        if (( ${#__v} < 16 )) || [[ $__v =~ [[:cntrl:][:space:]] ]]; then
            warn '至少 16 个字符，且不能包含空格或控制字符。'
            continue
        fi
        break
    done
    printf -v "$__dest" '%s' "$__v"
}

tf() { if (( $1 )); then printf 'true'; else printf 'false'; fi; }
yn() { if (( $1 )); then printf '是'; else printf '否'; fi; }
ver_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n 1)" == "$2" ]]; }

# ------------------------------------------------------------ 端口与放行清单 ----
# fw_add 协议 端口 必须|建议 用途：记入放行清单（所属组件取自 FW_COMP）
fw_add() { FW_LINES+=("$1|$2|$3|$4|$FW_COMP"); }

port_claimed() {
    local key="$1:$2" k
    for k in "${CLAIMED[@]}"; do
        if [[ $k == "$key" ]]; then return 0; fi
    done
    return 1
}

# port_busy 协议 端口：本机是否已有其它程序监听该端口
# （本脚本部署的 frps / derper / tailscaled 除外：重新部署时会重启它们）
port_busy() {
    local flag=t out
    if [[ $1 == UDP ]]; then flag=u; fi
    out=$(ss -H -ln${flag}p "sport = :$2" 2>/dev/null || true)
    [[ -n $out && $out != *'"frps"'* && $out != *'"derper"'* && $out != *'"tailscaled"'* ]]
}

# ask_port 变量名 用途 默认值 协议 范围(open|suggest|client)
ask_port() {
    local __dest=$1 __label=$2 __default=$3 __proto=$4 __scope=$5
    local __hint __v
    case $__scope in
        open)    __hint="${__proto}，需在主机商防火墙/安全组放行" ;;
        suggest) __hint="${__proto}，建议在主机商防火墙/安全组放行" ;;
        client)  __hint="${__proto}，客户端电脑的本机端口，无需放行" ;;
        *) die '内部错误：未知的端口类型。' ;;
    esac
    while :; do
        ask_int __v "$__label（$__hint）" "$__default" 1 65535
        if [[ $__scope != client ]]; then
            if port_claimed "$__proto" "$__v"; then
                warn "${__proto} ${__v} 已分配给其它服务。"
                continue
            fi
            if port_busy "$__proto" "$__v"; then
                warn "${__proto} ${__v} 已被本机其它程序占用。"
                continue
            fi
            CLAIMED+=("$__proto:$__v")
            if [[ $__scope == open ]]; then
                fw_add "$__proto" "$__v" '必须' "$__label"
            else
                fw_add "$__proto" "$__v" '建议' "$__label"
            fi
        fi
        break
    done
    printf -v "$__dest" '%s' "$__v"
}

firewall_text() {
    local l proto port need purpose comp udp=0
    printf '  主机商防火墙 / 安全组需放行的入站规则：\n'
    printf '  %-6s %-7s %s\n' 'PROTO' 'PORT' '要求 / 用途'
    if (( ${#FW_LINES[@]} == 0 )); then
        printf '  （无）\n'
    fi
    for l in "${FW_LINES[@]}"; do
        IFS='|' read -r proto port need purpose comp <<<"$l"
        printf '  %-6s %-7s %s：%s\n' "$proto" "$port" "$need" "$purpose"
        if [[ $proto == UDP ]]; then udp=1; fi
    done
    if (( WANT_DERP )); then
        printf '  %-6s %-7s %s\n' 'ICMP' '-' '必须：DERP 需要（入站与出站）'
    fi
    if (( WANT_FRP )); then
        printf '  TARGET / VISITOR 的端口是客户端电脑的本机端口，无需放行。\n'
    fi
    if (( WANT_DERP )) && [[ $DERP_IPV6 != none ]]; then
        printf '  DERP 的端口与 ICMP 需同时放行 IPv6（%s）。\n' "$DERP_IPV6"
    fi
    if (( udp )); then printf '  UDP 端口须按 UDP 协议放行。\n'; fi
}

detect_local_firewall() {
    local u
    local -a active=()
    if ufw_active; then
        note '本机 UFW 已启用：各组件部署完成后，自动放行上表中的 TCP / UDP 端口。'
    fi
    for u in firewalld nftables; do
        if systemctl is-active --quiet "$u.service" 2>/dev/null; then active+=("$u"); fi
    done
    if (( ${#active[@]} )); then
        warn "本机防火墙 ${active[*]} 正在运行，请确认上述端口已放行（本脚本只自动处理 UFW）。"
    fi
    return 0
}

ufw_active() { command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; }

# ufw_ports 组件(frp|ts|derp)：该组件需要放行的端口（ufw 写法：端口/协议）
ufw_ports() {
    local l proto port need purpose comp
    for l in "${FW_LINES[@]}"; do
        IFS='|' read -r proto port need purpose comp <<<"$l"
        if [[ $comp == "$1" ]]; then printf '%s/%s\n' "$port" "${proto,,}"; fi
    done
}

# ufw_remove_ours 组件：删除本脚本先前为该组件添加的 UFW 规则（按注释识别）
ufw_remove_ours() {
    local rule
    if ! command -v ufw >/dev/null 2>&1; then return 0; fi
    while read -r rule; do
        ufw delete allow "$rule" >/dev/null 2>&1 || true
    done < <(ufw show added 2>/dev/null | sed -nE "s/^ufw allow ([0-9]+\/(tcp|udp)) comment '${UFW_TAG}:$1'$/\1/p")
}

# setup_ufw 组件：UFW 已启用时放行该组件的端口；先删除以前的规则，端口变化后不留旧规则
setup_ufw() {
    local p t="" proto
    if ! ufw_active; then return 0; fi
    ufw_remove_ours "$1"
    while read -r p; do
        [[ -n $p ]] || continue
        ufw allow "$p" comment "$UFW_TAG:$1" >/dev/null
        proto=${p#*/}
        UFW_OPENED+=("${proto^^} ${p%/*}")
        t+="${t:+、}${proto^^} ${p%/*}"
    done < <(ufw_ports "$1")
    if [[ -n $t ]]; then ok "本机 UFW 已放行：$t"; fi
}

# ------------------------------------------------------------------ 清理 ----
restore_policy() {
    if (( POLICY_ACTIVE )); then
        rm -f /usr/sbin/policy-rc.d || return 1
        if (( POLICY_HAD )); then cp -a "$WORK/policy-rc.d.saved" /usr/sbin/policy-rc.d || return 1; fi
        POLICY_ACTIVE=0
    fi
    return 0
}

on_exit() {
    local status=$?
    trap - ERR
    set +e
    if ! restore_policy; then
        printf '\n[错误] 临时服务启动策略未恢复，已保留工作目录：%s\n' "$WORK" >&2
        printf '请用其中的 policy-rc.d.saved 恢复 /usr/sbin/policy-rc.d（原先不存在时删除该文件）。\n' >&2
        exit "$status"
    fi
    if (( status != 0 && EXPORTED )); then
        note "已完成组件的导出文件：$EXPORT_ROOT（未完成的组件见 部署摘要.txt）"
    fi
    if [[ -n $WORK && -d $WORK ]]; then rm -rf -- "$WORK"; fi
    exit "$status"
}

fail_trap() {
    printf '%s 阶段「%s」在脚本第 %s 行出错（状态码 %s）。\n' "${RED}[错误]${NC}" "$PHASE" "$2" "$1" >&2
    printf '（为避免泄露密钥，不显示出错命令；请查看上方输出。）\n' >&2
    exit "$1"
}

# ------------------------------------------------------------------ APT ----
pkg_installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -qx 'install ok installed'; }

# 系统自动更新（apt-daily / unattended-upgrades）或其它 apt/dpkg 进程是否在运行
# （unattended-upgrades 由 apt-daily-upgrade.service 运行；不按进程名 unattended-upgr 判断，
#   因为常驻的 unattended-upgrade-shutdown 进程也叫这个名字，会导致一直等待）
apt_busy() {
    local u s
    for u in apt-daily.service apt-daily-upgrade.service; do
        s=$(systemctl show -p ActiveState --value "$u" 2>/dev/null || true)
        case $s in active|activating|deactivating|reloading) return 0 ;; esac
    done
    if command -v pgrep >/dev/null 2>&1 && pgrep -x 'apt|apt-get|dpkg' >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

wait_apt_idle() {
    local waited=0
    if ! apt_busy; then return 0; fi
    warn '系统自动更新（apt-daily / unattended-upgrades）或其它 apt 进程正在运行，等待结束。'
    while apt_busy; do
        sleep 10
        waited=$((waited + 10))
        if (( waited % 60 == 0 )); then note "已等待 $((waited / 60)) 分钟"; fi
        if (( waited % 900 == 0 )) && ! yesno '继续等待？' y; then return 1; fi
    done
    ok '其它 apt 进程已结束'
}

# apt 输出过滤：显示下载、安装与错误行；
# 下载超过 5 秒时，按 APT::Status-Fd 的 dlstatus 每 10% 或每 15 秒显示一次进度。
apt_filter() {
    local kind=$1 line st pct last=-1 t0=$SECONDS tl=$SECONDS
    local pat='^(Get:|Err:|E:|W:|Unpacking |Setting up |Processing triggers |dpkg: |Errors were )'
    if [[ $kind == update ]]; then pat='^(Err:|E:|W:)'; fi
    while IFS= read -r line || [[ -n $line ]]; do
        if [[ $line == *dlstatus:* ]]; then
            st=${line#*dlstatus:}
            line=${line%%dlstatus:*}
            pct=${st#*:}
            pct=${pct%%[.:]*}
            if [[ $pct =~ ^[0-9]+$ ]] && (( SECONDS - t0 >= 5 )) \
                && (( pct >= last + 10 || (SECONDS - tl >= 15 && pct < 100) || (pct == 100 && last >= 0 && last < 100) )); then
                printf '    下载进度 %s%%，已用 %s 秒\n' "$pct" "$((SECONDS - t0))"
                last=$pct
                tl=$SECONDS
            fi
            [[ -n $line ]] || continue
        fi
        if [[ $line =~ $pat ]]; then printf '    %s\n' "$line"; fi
    done
}

# run_apt update|install apt-get参数...：实时显示 apt 的下载进度、安装与错误输出
run_apt() {
    local kind=$1 rc
    shift
    if DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get "${APT_OPTS[@]}" -o APT::Status-Fd=3 "$@" \
        </dev/null 2>&1 3>&1 | tee "$WORK/apt.log" | apt_filter "$kind"; then
        rc=0
    else
        rc=${PIPESTATUS[0]}
    fi
    return "$rc"
}

apt_update() {
    if (( APT_UPDATED )) && [[ ${1-} != force ]]; then return 0; fi
    wait_apt_idle || return 1
    note '更新软件源（apt-get update）'
    run_apt update update --error-on=any || return 1
    APT_UPDATED=1
}

# 安装期间临时阻止软件包脚本自动启动/重启服务，结束后恢复。
policy_guard_on() {
    POLICY_HAD=0
    if [[ -e /usr/sbin/policy-rc.d || -L /usr/sbin/policy-rc.d ]]; then
        cp -a /usr/sbin/policy-rc.d "$WORK/policy-rc.d.saved" || return 1
        POLICY_HAD=1
    fi
    POLICY_ACTIVE=1
    printf '#!/bin/sh\n# deploy.sh temporary guard, restored on exit.\nexit 101\n' > "$WORK/policy-rc.d.new" || return 1
    chmod 755 "$WORK/policy-rc.d.new" || return 1
    rm -f /usr/sbin/policy-rc.d || return 1
    cp -p "$WORK/policy-rc.d.new" /usr/sbin/policy-rc.d
}

apt_install() {
    local rc=0
    apt_update || return 1
    wait_apt_idle || return 1
    policy_guard_on || { restore_policy; return 1; }
    run_apt install -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
        install -y --no-install-recommends "$@" || rc=$?
    restore_policy || return 1
    return "$rc"
}

# -------------------------------------------------------------- 下载与校验 ----
fetch() {
    local url=$1 out=$2 mode=${3-}
    # 60 秒内平均速度低于 1 KB/s 视为卡住，中止后重试
    local -a opts=(-fL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 3600
                   --speed-limit 1024 --speed-time 60
                   --proto '=https' --proto-redir '=https' -A 'deploy.sh' -o "$out")
    if [[ $mode == quiet ]]; then opts+=(-sS); else opts+=(--progress-bar); fi
    curl "${opts[@]}" "$url"
}

# fetch_big URL 输出文件：显示进度条，失败后询问是否重试
fetch_big() {
    local url=$1 out=$2
    while ! fetch "$url" "$out"; do
        warn "下载失败：$url"
        if ! yesno '重试？' y; then return 1; fi
    done
}

verify_sha256() {
    local file=$1 want=${2,,} got
    [[ $want =~ ^[0-9a-f]{64}$ ]] || die "缺少有效的 SHA256：${file##*/}"
    got=$(sha256sum -- "$file" | awk '{print $1}')
    [[ $got == "$want" ]] || die "SHA256 校验失败：${file##*/}（文件可能被篡改或下载不完整）"
    ok "SHA256 校验通过：${file##*/}"
}

# ---------------------------------------------------- frp 下载来源（公共服务）----
FRP_NJU=https://mirror.nju.edu.cn/github-release/fatedier/frp
FRP_SOURCES=(
    github  'GitHub 官方 github.com'
    nju     '南京大学开源镜像站 mirror.nju.edu.cn（仅最新版本）'
    ghfast  '公共加速 ghfast.top（第三方）'
    ghproxy '公共加速 gh-proxy.com（第三方）'
    custom  '自定义 GitHub 加速前缀'
)

set_frp_dl() {
    FRP_DL=$1; GH_PREFIX=""
    case $FRP_DL in
        ghfast)  GH_PREFIX='https://ghfast.top/' ;;
        ghproxy) GH_PREFIX='https://gh-proxy.com/' ;;
        custom)
            while :; do
                ask GH_PREFIX '加速前缀（https:// 开头、/ 结尾，会拼接在 https://github.com/... 前面）' ''
                if [[ $GH_PREFIX =~ ^https://[^[:space:]\'\"\\\`\$]+/$ ]]; then break; fi
                warn '格式不正确，例如 https://加速域名/'
            done
            ;;
    esac
    if [[ $FRP_DL != github ]]; then
        note '下载后用 api.github.com 公布的官方 SHA256 校验。'
    fi
}

frp_dl_desc() {
    case $FRP_DL in
        github)  printf 'GitHub 官方' ;;
        nju)     printf '南京大学开源镜像站' ;;
        ghfast)  printf '公共加速 ghfast.top' ;;
        ghproxy) printf '公共加速 gh-proxy.com' ;;
        custom)  printf '加速前缀 %s' "$GH_PREFIX" ;;
    esac
}

# frp_asset_url 版本 文件名
frp_asset_url() {
    if [[ $FRP_DL == nju ]]; then
        printf '%s/v%s/%s' "$FRP_NJU" "$1" "$2"
    else
        printf '%shttps://github.com/fatedier/frp/releases/download/v%s/%s' "$GH_PREFIX" "$1" "$2"
    fi
}

frp_latest_version() {
    local v="" dir=$WORK/frp
    # github.com/…/releases/latest 跳转到 …/releases/tag/v<版本>，不占用 api.github.com 的访问次数限制
    v=$(curl -fsS -I -L -o /dev/null -w '%{url_effective}' --connect-timeout 15 --max-time 30 \
            --proto '=https' --proto-redir '=https' -A 'deploy.sh' \
            "${GH_PREFIX}https://github.com/fatedier/frp/releases/latest" 2>/dev/null || true)
    v=${v##*/tag/}; v=${v#v}
    if [[ ! $v =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
        && fetch 'https://api.github.com/repos/fatedier/frp/releases/latest' "$dir/latest.json" quiet 2>/dev/null; then
        v=$(py gh-tag "$dir/latest.json" 2>/dev/null || true)
        v=${v#v}
    fi
    if [[ ! $v =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && $FRP_DL == nju ]] \
        && fetch "$FRP_NJU/LatestRelease/" "$dir/nju-latest.html" quiet 2>/dev/null; then
        v=$(sed -nE 's/.*frp_([0-9]+\.[0-9]+\.[0-9]+)_linux_.*/\1/p' "$dir/nju-latest.html" | head -n 1 || true)
    fi
    printf '%s' "$v"
}

# frp_download 版本 文件名 输出文件
frp_download() {
    local ver=$1 asset=$2 out=$3 json want=""
    json="$WORK/frp-release-v${ver}.json"
    if [[ ! -s $json ]]; then
        fetch "https://api.github.com/repos/fatedier/frp/releases/tags/v$ver" "$json" quiet 2>/dev/null || rm -f "$json"
    fi
    if [[ -s $json ]]; then want=$(py gh-digest "$json" "$asset" 2>/dev/null || true); fi
    note "下载 $asset（$(frp_dl_desc)）"
    fetch "$(frp_asset_url "$ver" "$asset")" "$out" \
        || die "下载失败：$asset。请检查网络或更换下载来源。"
    if [[ -z $want ]]; then
        warn '无法从 api.github.com 获取官方 SHA256，改用下载来源提供的校验文件。'
        fetch "$(frp_asset_url "$ver" frp_sha256_checksums.txt)" "$WORK/frp_sha256_checksums.txt" quiet \
            || die '下载校验文件 frp_sha256_checksums.txt 失败。'
        want=$(py checksum-get "$WORK/frp_sha256_checksums.txt" "$asset") || die "校验文件中没有 $asset。"
    fi
    verify_sha256 "$out" "$want"
}

# 客户端安装脚本的下载地址（目录，以 / 结尾），依次尝试：所选来源在前，最后是 GitHub 官方
frp_client_bases() {
    local gh="https://github.com/fatedier/frp/releases/download/v$FRP_VERSION/"
    case $FRP_DL in
        nju)    printf '%s/v%s/\n' "$FRP_NJU" "$FRP_VERSION" ;;
        github) ;;
        *)      printf '%s%s\n' "$GH_PREFIX" "$gh" ;;
    esac
    printf '%s\n' "$gh"
}

# 客户端安装包的官方 SHA256：优先取 api.github.com 公布的 digest，其次取官方校验文件
load_client_sha() {
    local a asset v json="$WORK/frp-release-v${FRP_VERSION}.json" sums="$WORK/frp_sha256_checksums.txt"
    if [[ ! -s $json ]]; then
        fetch "https://api.github.com/repos/fatedier/frp/releases/tags/v$FRP_VERSION" "$json" quiet 2>/dev/null || rm -f "$json"
    fi
    for a in "${CLIENT_ASSETS[@]}"; do
        asset="frp_${FRP_VERSION}_$a"; v=""
        if [[ -s $json ]]; then v=$(py gh-digest "$json" "$asset" 2>/dev/null || true); fi
        if [[ -z $v && ! -s $sums ]]; then
            fetch "$(frp_asset_url "$FRP_VERSION" frp_sha256_checksums.txt)" "$sums" quiet 2>/dev/null \
                || fetch "https://github.com/fatedier/frp/releases/download/v$FRP_VERSION/frp_sha256_checksums.txt" "$sums" quiet 2>/dev/null \
                || rm -f "$sums"
        fi
        if [[ -z $v && -s $sums ]]; then v=$(py checksum-get "$sums" "$asset" 2>/dev/null || true); fi
        CLIENT_SHA[${a%%.*}]=$v
    done
    if [[ -n ${CLIENT_SHA[windows_amd64]} && -n ${CLIENT_SHA[linux_amd64]} ]]; then
        ok '已取得客户端安装包的官方 SHA256'
        return 0
    fi
    warn "无法取得 frp $FRP_VERSION 客户端安装包的官方 SHA256（api.github.com 与校验文件都无法访问）。"
    warn '客户端将无法自动下载 frpc，需手动把同版本的 frpc.exe / frpc 放入客户端目录后再安装。'
    yesno '仍然继续？' y || die '已停止，系统未修改。'
}

check_version() {
    local out
    out=$(timeout 15 "$1" -v 2>/dev/null || true)
    out=${out//[$'\r\n ']/}
    [[ $out == "$2" ]] || die "$3 的版本（${out:-未知}）与安装包版本 $2 不一致。"
}

ensure_system_user() {
    getent passwd "$1" >/dev/null || adduser --system --group --no-create-home --quiet "$1"
}

cap_lines() {
    local p
    for p in "$@"; do
        if (( p < 1024 )); then
            printf 'CapabilityBoundingSet=CAP_NET_BIND_SERVICE\nAmbientCapabilities=CAP_NET_BIND_SERVICE\n'
            return 0
        fi
    done
    printf 'CapabilityBoundingSet=\nAmbientCapabilities=\n'
}

# -------------------------------------------------------- 内嵌 Python 工具 ----
py() { python3 "$HELPER" "$@"; }

make_helper() {
    HELPER="$WORK/helper.py"
    cat > "$HELPER" <<'PY'
import sys, re, json, tarfile, zipfile, pathlib, ipaddress, hashlib, base64, shutil, shlex

P = pathlib.Path
MAX_FILE = 512 * 1024 * 1024
MAX_TOTAL = 3 * 1024 * 1024 * 1024


def fail(msg):
    sys.stderr.write(msg + '\n')
    sys.exit(1)


def q(v):
    return json.dumps(str(v), ensure_ascii=False)


def flag(c, k):
    return str(c.get(k, '0')).strip().lower() in ('1', 'true', 'yes')


def read_fields():
    raw = sys.stdin.buffer.read().decode('utf-8')
    parts = raw.split('\0')
    if parts and parts[-1] == '':
        parts.pop()
    if len(parts) % 2:
        fail('内部字段流不完整')
    return dict(zip(parts[::2], parts[1::2]))


def public_v4(s):
    try:
        a = ipaddress.ip_address(s.strip())
    except ValueError:
        return False
    return a.version == 4 and a.is_global and not a.is_multicast


def clean_name(name):
    while name.startswith('./'):
        name = name[2:]
    if name in ('', '.'):
        return None
    p = pathlib.PurePosixPath(name)
    if p.is_absolute() or '..' in p.parts or '\\' in name:
        fail('安装包中包含不安全的路径：' + name)
    return str(p)


def write_text(path, text, bom=False, crlf=False):
    if crlf:
        text = text.replace('\r\n', '\n').replace('\n', '\r\n')
    P(path).write_bytes(text.encode('utf-8-sig' if bom else 'utf-8'))


# ---------- 解压：只取指定文件 ----------
def extract_files(archive, dest, specs):
    wanted = {}
    for s in specs:
        member, sep, out = s.partition('=')
        if not sep or not out or '/' in out:
            fail('内部参数错误')
        wanted[member] = out
    dest = P(dest)
    dest.mkdir(parents=True, exist_ok=True)
    found, total = set(), 0
    with tarfile.open(archive, 'r|*') as tf:
        for count, m in enumerate(tf, 1):
            if count > 50000:
                fail('安装包条目数量异常')
            name = clean_name(m.name)
            if name is None:
                continue
            total += max(m.size, 0)
            if m.size > MAX_FILE or total > MAX_TOTAL:
                fail('安装包解压尺寸异常')
            if name not in wanted:
                continue
            if not m.isfile():
                fail('目标不是普通文件：' + name)
            if name in found:
                fail('安装包含重复条目：' + name)
            src = tf.extractfile(m)
            if src is None:
                fail('读取失败：' + name)
            out = dest / wanted[name]
            with src, out.open('xb') as fh:
                shutil.copyfileobj(src, fh, 1 << 20)
            out.chmod(0o644 if out.suffix in ('.service', '.defaults') else 0o755)
            found.add(name)
    missing = [k for k in wanted if k not in found]
    if missing:
        fail('安装包中缺少：' + ', '.join(missing))


# ---------- 解压：完整目录树（Go），跳过链接与特殊文件 ----------
def extract_tree(archive, dest, top):
    dest = P(dest)
    dest.mkdir(parents=True, exist_ok=True)
    total, count = 0, 0
    with tarfile.open(archive, 'r:*') as tf:
        members = []
        for m in tf:
            count += 1
            if count > 100000:
                fail('安装包条目数量异常')
            name = clean_name(m.name)
            if name is None:
                continue
            if name != top and not name.startswith(top + '/'):
                fail('安装包目录结构异常：' + name)
            if not (m.isfile() or m.isdir()):
                continue
            total += max(m.size, 0)
            if m.size > MAX_FILE or total > MAX_TOTAL:
                fail('安装包解压尺寸异常')
            members.append((name, m))
        for name, m in members:
            out = dest / name
            if m.isdir():
                out.mkdir(parents=True, exist_ok=True)
                continue
            out.parent.mkdir(parents=True, exist_ok=True)
            src = tf.extractfile(m)
            if src is None:
                fail('读取失败：' + name)
            with src, out.open('xb') as fh:
                shutil.copyfileobj(src, fh, 1 << 20)
            out.chmod(0o755 if m.mode & 0o111 else 0o644)


def zip_extract(zpath, member, out):
    with zipfile.ZipFile(zpath) as z:
        try:
            info = z.getinfo(member)
        except KeyError:
            fail('压缩包中没有 ' + member)
        if info.file_size > 256 * 1024 * 1024:
            fail('压缩包内文件尺寸异常')
        data = z.read(info)
    if data[:2] != b'MZ':
        fail('frpc.exe 不是有效的 Windows 程序')
    P(out).write_bytes(data)


def elf_arch(path, arch):
    machine = {'amd64': 62, 'arm64': 183}[arch]
    with open(path, 'rb') as f:
        h = f.read(20)
    if len(h) != 20 or h[:6] != b'\x7fELF\x02\x01' or int.from_bytes(h[18:20], 'little') != machine:
        fail('不是匹配本机架构的 64 位 Linux 程序：' + path)


# ---------- frp 配置 ----------
RUN_BAT = r'''@echo off
rem Install / update frpc: downloads frpc.exe (same version as the server, SHA256 checked) and creates the autostart task. Administrator rights will be requested.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0install-task.ps1"
'''

UNINSTALL_BAT = r'''@echo off
rem Remove the frpc autostart task and stop frpc started from this folder. Administrator rights will be requested.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0install-task.ps1" -Uninstall
'''

# @键@ 占位符由 fill() 替换为已加引号的值
INSTALL_PS1 = r'''# frpc 安装 / 卸载脚本（Windows，由 deploy.sh 生成）
#   run.bat        安装或更新：下载与服务端同版本的 frpc.exe（校验官方 SHA256；本目录已有同版本时跳过），
#                  创建开机自启计划任务，以 LocalService（本地服务）身份在后台运行
#   uninstall.bat  卸载：删除计划任务，并结束从本目录启动的 frpc
param([switch]$Uninstall)

$ErrorActionPreference = 'Stop'
$TaskName = @TASK_NAME@
$TaskDesc = @TASK_DESC@
$Version  = @VERSION@
$Sha256   = @{ 'amd64' = @SHA_AMD64@; 'arm64' = @SHA_ARM64@ }
# 下载地址，依次尝试（部署时选择的来源在前，最后是 GitHub 官方）
$Bases    = @(@BASES@)
$Marker   = '由 deploy.sh 创建'
# 旧版本使用的计划任务名称（末尾带 -autostart），安装或卸载时一并删除
$LegacyName = $TaskName + '-autostart'

function Wait-Close([int]$Code) {
    Write-Host ''
    [void](Read-Host '按回车键关闭窗口')
    exit $Code
}

$current = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $current.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host '请求管理员权限。'
    try {
        $argsList = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $PSCommandPath))
        if ($Uninstall) { $argsList += '-Uninstall' }
        Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -Verb RunAs -ArgumentList $argsList | Out-Null
    } catch {
        Write-Host '没有获得管理员权限，已取消。' -ForegroundColor Red
        Wait-Close 1
    }
    exit 0
}

$Dir    = Split-Path -Parent $PSCommandPath
$Exe    = Join-Path $Dir 'frpc.exe'
$NewExe = Join-Path $Dir 'frpc-new.exe'

# 运行外部程序，返回退出码与输出（不因其写入 stderr 而中断）
function Invoke-Quiet([string]$Path, [string[]]$Arguments) {
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $Path @Arguments 2>&1 | Out-String
        $code = $LASTEXITCODE
    } catch {
        $out = $_.Exception.Message
        $code = 1
    } finally {
        $ErrorActionPreference = $saved
    }
    return @{ Code = $code; Output = ([string]$out).Trim() }
}

function Get-ExeVersion([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    $r = Invoke-Quiet $Path @('-v')
    if ($r.Code -ne 0) { return '' }
    return $r.Output
}

# 删除本脚本创建的计划任务（含旧版本名称 $LegacyName），并结束由它们及从本目录启动的 frpc；
# -Report 时逐个显示删除的任务（旧版本名称的任务总是显示）。返回是否找到计划任务
function Remove-FrpcTask([switch]$Report) {
    $found = $false
    foreach ($name in @($TaskName, $LegacyName)) {
        $old = Get-ScheduledTask -TaskName $name -TaskPath '\' -ErrorAction SilentlyContinue
        if ($null -eq $old) { continue }
        if ($old.Description -notlike ('*' + $Marker)) {
            if ($name -eq $TaskName) { throw ('已存在非本脚本创建的同名计划任务「' + $TaskName + '」，未修改。') }
            continue
        }
        $oldExe = [string]$old.Actions[0].Execute
        Stop-ScheduledTask -TaskName $name -TaskPath '\' -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $name -TaskPath '\' -Confirm:$false
        if ($oldExe) {
            Get-Process -Name 'frpc' -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $oldExe } | Stop-Process -Force -ErrorAction SilentlyContinue
        }
        if ($Report -or $name -ne $TaskName) { Write-Host ('已删除计划任务：' + $name) -ForegroundColor Green }
        $found = $true
    }
    Get-Process -Name 'frpc' -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $Exe } | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 1
    return $found
}

# 下载 frpc.exe 到 frpc-new.exe，并校验 SHA256 与版本
function Save-Frpc {
    $arch = $env:PROCESSOR_ARCHITEW6432
    if (-not $arch) { $arch = $env:PROCESSOR_ARCHITECTURE }
    switch ($arch) {
        'AMD64' { $a = 'amd64' }
        'ARM64' { $a = 'arm64' }
        default { throw ('不支持的 CPU 架构：' + $arch + '（frp 只提供 Windows x64 / ARM64 版本）') }
    }
    $name = 'frp_{0}_windows_{1}' -f $Version, $a
    $want = [string]$Sha256[$a]
    if ($want -notmatch '^[0-9a-f]{64}$') {
        throw ('部署时未取得 ' + $name + '.zip 的官方 SHA256，无法自动下载。请手动下载该文件，把其中的 frpc.exe 放到本目录后重新运行 run.bat。')
    }
    $zip  = Join-Path $Dir ($name + '.zip.part')
    $curl = Join-Path $env:SystemRoot 'System32\curl.exe'

    while ($true) {
        $ok = $false
        foreach ($base in $Bases) {
            $url = $base + $name + '.zip'
            Write-Host ('下载：' + $url)
            Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
            $done = $false
            $saved = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                if (Test-Path -LiteralPath $curl -PathType Leaf) {
                    # 内容由下方的 SHA256 保证完整与未被篡改；--ssl-no-revoke 避免证书吊销服务器不可达时失败
                    & $curl -fL --retry 2 --retry-delay 2 --connect-timeout 20 --speed-limit 1024 --speed-time 60 --ssl-no-revoke --proto '=https' --proto-redir '=https' -o $zip $url
                    $done = ($LASTEXITCODE -eq 0)
                } else {
                    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
                    $ProgressPreference = 'SilentlyContinue'
                    Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing -ErrorAction Stop
                    $done = $true
                }
            } catch {
                Write-Host $_.Exception.Message -ForegroundColor Yellow
            } finally {
                $ErrorActionPreference = $saved
            }
            if ($done -and (Test-Path -LiteralPath $zip -PathType Leaf)) {
                $got = (Get-FileHash -Algorithm SHA256 -LiteralPath $zip).Hash.ToLowerInvariant()
                if ($got -eq $want) { $ok = $true; break }
                Write-Host 'SHA256 校验失败（下载不完整或文件被篡改），已丢弃。' -ForegroundColor Red
            } else {
                Write-Host '下载失败。' -ForegroundColor Yellow
            }
        }
        if ($ok) { break }
        Write-Host '所有下载地址都失败了，请检查本机网络。' -ForegroundColor Red
        $reply = Read-Host '重试下载？[Y/n]'
        if ($reply -match '^\s*[nN]') {
            Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
            throw '已取消下载。'
        }
    }
    Write-Host 'SHA256 校验通过。' -ForegroundColor Green

    Remove-Item -LiteralPath $NewExe -Force -ErrorAction SilentlyContinue
    Add-Type -AssemblyName System.IO.Compression.FileSystem | Out-Null
    $z = [System.IO.Compression.ZipFile]::OpenRead($zip)
    try {
        $entry = $z.Entries | Where-Object { ($_.FullName -replace '\\', '/') -eq ($name + '/frpc.exe') } | Select-Object -First 1
        if ($null -eq $entry) { throw '压缩包中没有 frpc.exe。' }
        [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $NewExe, $true)
    } finally {
        $z.Dispose()
    }
    Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 1
    if (-not (Test-Path -LiteralPath $NewExe -PathType Leaf)) {
        throw 'frpc.exe 解压后消失，可能被杀毒软件（含 Windows Defender）删除，请为本文件夹添加排除项后重试。'
    }
    $v = Get-ExeVersion $NewExe
    if ($v -ne $Version) { throw ('下载的 frpc 版本（' + $v + '）与预期的 ' + $Version + ' 不一致。') }
}

function Install-Frpc {
    foreach ($name in @('frpc.toml', 'ca.crt')) {
        $path = Join-Path $Dir $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw ('缺少文件：' + $path) }
    }
    $candidate = $Exe
    if ((Get-ExeVersion $Exe) -eq $Version) {
        Write-Host ('本目录已有 frpc ' + $Version + '，跳过下载。')
    } else {
        Save-Frpc
        $candidate = $NewExe
    }

    # 校验配置（frpc.toml 中的 ./ca.crt 以本目录为准）
    Push-Location -LiteralPath $Dir
    try { $r = Invoke-Quiet $candidate @('verify', '-c', 'frpc.toml') } finally { Pop-Location }
    if ($r.Code -ne 0) { throw ('frpc.toml 校验失败：' + $r.Output) }

    # 替换旧的计划任务，并结束从本目录启动的残留 frpc 进程，避免同一配置重复运行
    [void](Remove-FrpcTask)
    if ($candidate -ne $Exe) { Move-Item -LiteralPath $NewExe -Destination $Exe -Force }

    # 允许 LocalService 读取本目录（不改动其它权限）
    $icacls = Join-Path $env:SystemRoot 'System32\icacls.exe'
    & $icacls $Dir /grant '*S-1-5-19:(OI)(CI)(RX)' /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw '无法为 LocalService 授予本目录的读取权限。' }

    $action    = New-ScheduledTaskAction -Execute $Exe -Argument '-c frpc.toml' -WorkingDirectory $Dir
    $trigger   = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-19' -LogonType ServiceAccount -RunLevel Limited
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -RestartCount 5 -RestartInterval (New-TimeSpan -Minutes 1)
    Register-ScheduledTask -TaskName $TaskName -TaskPath '\' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description $TaskDesc -Force | Out-Null
    Start-ScheduledTask -TaskName $TaskName -TaskPath '\'

    Start-Sleep -Seconds 3
    $running = Get-Process -Name 'frpc' -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $Exe }
    if ($running) {
        Write-Host ('完成：frpc ' + $Version + ' 已在后台运行，并设为开机自启。') -ForegroundColor Green
    } else {
        Write-Host '计划任务已创建，但未检测到 frpc 进程，请检查 frpc.exe 是否被杀毒软件拦截。' -ForegroundColor Yellow
    }
    Write-Host ('计划任务名称：' + $TaskName)
    Write-Host '移动文件夹或更新配置后，请重新运行 run.bat；卸载请运行 uninstall.bat。'
}

function Uninstall-Frpc {
    if (-not (Remove-FrpcTask -Report)) {
        Write-Host ('没有找到计划任务「' + $TaskName + '」。')
    }
    Write-Host '已结束从本目录启动的 frpc，现在可以删除本文件夹。'
}

try {
    if ($Uninstall) { Uninstall-Frpc } else { Install-Frpc }
    Wait-Close 0
} catch {
    Write-Host ('失败：' + $_.Exception.Message) -ForegroundColor Red
    Wait-Close 1
}
'''

INSTALL_SH = r'''#!/usr/bin/env bash
# frpc 安装 / 卸载脚本（Linux + systemd，由 deploy.sh 生成）
#   sudo bash install.sh               安装或更新：下载与服务端同版本的 frpc（校验官方 SHA256；
#                                      本目录已有同版本 frpc 时直接使用），安装为 systemd 服务并设为开机自启
#   sudo bash install.sh --uninstall   卸载
set -Eeuo pipefail
umask 022

ROLE=@ROLE@
VERSION=@VERSION@
SERVICE=@SERVICE@
DESC=@DESC@
LOW_PORT=@LOW_PORT@
# 下载地址，依次尝试（部署时选择的来源在前，最后是 GitHub 官方）
BASES=(@BASES@)
DEST="/opt/$SERVICE"
UNIT="/etc/systemd/system/$SERVICE.service"
SRC="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

sha_of() {
    case $1 in
        amd64)  printf '%s' @SHA_LINUX_AMD64@ ;;
        arm64)  printf '%s' @SHA_LINUX_ARM64@ ;;
        arm_hf) printf '%s' @SHA_LINUX_ARM_HF@ ;;
        arm)    printf '%s' @SHA_LINUX_ARM@ ;;
    esac
}

ok()   { printf '\033[0;32m[完成]\033[0m %s\n' "$*"; }
note() { printf '\033[0;34m[信息]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[注意]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[0;31m[错误]\033[0m %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die '请用 root 运行：sudo bash install.sh'
[[ -d /run/systemd/system ]] || die '需要由 systemd 管理的系统。'

if [[ $# -gt 0 && $1 == --uninstall ]]; then
    if [[ -f $UNIT ]] && ! grep -qF '(deploy.sh)' "$UNIT"; then die "$UNIT 不是本脚本创建的，未修改。"; fi
    systemctl disable --now "$SERVICE.service" >/dev/null 2>&1 || true
    rm -f -- "$UNIT"
    systemctl daemon-reload
    rm -rf -- "$DEST"
    ok "已卸载 $SERVICE（系统账户 frpc 保留，不再需要时可执行 userdel frpc）"
    exit 0
fi
[[ $# -eq 0 ]] || die '用法：sudo bash install.sh [--uninstall]'

for f in frpc.toml ca.crt; do [[ -f $SRC/$f ]] || die "缺少文件：$SRC/$f"; done
[[ ! -e $UNIT ]] || grep -qF '(deploy.sh)' "$UNIT" || die "$UNIT 不是本脚本创建的，未修改。"
for c in curl tar sha256sum awk; do
    command -v "$c" >/dev/null 2>&1 || die "缺少 $c，请先安装（Debian / Ubuntu：apt-get install -y curl tar coreutils gawk）。"
done
case $(uname -m) in
    x86_64|amd64)  A=amd64 ;;
    aarch64|arm64) A=arm64 ;;
    armv7*|armv8l) A=arm_hf ;;
    armv5*|armv6*) A=arm ;;
    *) die "不支持的 CPU 架构：$(uname -m)" ;;
esac

# 暂存目录放在 /var/tmp：部分系统的 /tmp 挂载为 noexec，无法运行下载的 frpc
TMP=$(mktemp -d /var/tmp/frpc-install.XXXXXXXX)
trap 'rm -rf -- "$TMP"' EXIT
ver_of() { if [[ -f $1 && ! -L $1 ]]; then timeout 15 "$1" -v 2>/dev/null || true; fi; }
BIN=""
if [[ $(ver_of "$DEST/frpc") == "$VERSION" ]]; then
    BIN=$DEST/frpc
    note "已安装 frpc $VERSION，跳过下载。"
elif [[ -f $SRC/frpc ]] && { install -m 755 "$SRC/frpc" "$TMP/frpc-local"; [[ $(ver_of "$TMP/frpc-local") == "$VERSION" ]]; }; then
    BIN=$TMP/frpc-local
    note "使用本目录的 frpc $VERSION，跳过下载。"
else
    WANT=$(sha_of "$A")
    NAME="frp_${VERSION}_linux_${A}"
    [[ $WANT =~ ^[0-9a-f]{64}$ ]] \
        || die "部署时未取得 ${NAME}.tar.gz 的官方 SHA256，无法自动下载。请手动下载该文件，把其中的 frpc 放到本目录后重试。"
    while :; do
        for base in "${BASES[@]}"; do
            note "下载：${base}${NAME}.tar.gz"
            if curl -fL --retry 2 --retry-delay 2 --connect-timeout 20 --speed-limit 1024 --speed-time 60 \
                   --proto '=https' --proto-redir '=https' --progress-bar -o "$TMP/frp.tar.gz" "${base}${NAME}.tar.gz"; then
                if [[ $(sha256sum "$TMP/frp.tar.gz" | awk '{print $1}') == "$WANT" ]]; then break 2; fi
                warn 'SHA256 校验失败（下载不完整或文件被篡改），已丢弃。'
            else
                warn '下载失败。'
            fi
        done
        warn '所有下载地址都失败了，请检查本机网络。'
        read -r -p $'\033[1m?\033[0m 重试？ [Y/n]: ' reply || reply=n
        if [[ $reply =~ ^[nN] ]]; then die '已取消。'; fi
    done
    ok 'SHA256 校验通过'
    tar -xzf "$TMP/frp.tar.gz" -C "$TMP" --no-same-owner "$NAME/frpc" || die '解压失败。'
    [[ -f $TMP/$NAME/frpc && ! -L $TMP/$NAME/frpc ]] || die '安装包中的 frpc 不是普通文件。'
    chmod 755 "$TMP/$NAME/frpc"
    [[ $(ver_of "$TMP/$NAME/frpc") == "$VERSION" ]] || die "下载的 frpc 版本与预期的 $VERSION 不一致。"
    BIN=$TMP/$NAME/frpc
fi

( cd "$SRC" && "$BIN" verify -c ./frpc.toml >/dev/null ) || die 'frpc.toml 校验失败。'

if ! getent passwd frpc >/dev/null; then
    if getent group frpc >/dev/null; then
        useradd --system --gid frpc --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin frpc
    else
        useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin frpc
    fi
fi
systemctl stop "$SERVICE.service" >/dev/null 2>&1 || true
install -d -m 750 -o root -g frpc "$DEST"
if [[ $BIN != "$DEST/frpc" ]]; then install -m 755 "$BIN" "$DEST/frpc"; fi
install -m 640 -o root -g frpc "$SRC/frpc.toml" "$DEST/frpc.toml"
install -m 644 -o root -g frpc "$SRC/ca.crt" "$DEST/ca.crt"

CAPS=$'CapabilityBoundingSet=\nAmbientCapabilities='
if [[ $LOW_PORT == 1 ]]; then
    CAPS=$'CapabilityBoundingSet=CAP_NET_BIND_SERVICE\nAmbientCapabilities=CAP_NET_BIND_SERVICE'
fi
cat > "$UNIT" <<UNIT_EOF
[Unit]
Description=$DESC
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=frpc
Group=frpc
WorkingDirectory=$DEST
ExecStart=$DEST/frpc -c $DEST/frpc.toml
Restart=always
RestartSec=5
TimeoutStopSec=15
UMask=0077
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
$CAPS

[Install]
WantedBy=multi-user.target
UNIT_EOF
chmod 644 "$UNIT"
systemctl daemon-reload
systemctl enable "$SERVICE.service" >/dev/null 2>&1
systemctl restart "$SERVICE.service"
sleep 3
if systemctl is-active --quiet "$SERVICE.service"; then
    ok "frpc $VERSION（$ROLE）已运行，并设为开机自启：$SERVICE.service"
    note "查看日志：journalctl -u $SERVICE -f"
else
    journalctl -u "$SERVICE.service" -n 20 --no-pager >&2 || true
    die "$SERVICE 启动失败（见上方日志）。"
fi
'''

PROJECT_RE = r'[A-Za-z0-9](?:[A-Za-z0-9.-]{0,38}[A-Za-z0-9])?'
CLIENT_SHA_KEYS = ('windows_amd64', 'windows_arm64', 'linux_amd64', 'linux_arm64', 'linux_arm_hf', 'linux_arm')


def client_name(project, role):
    """客户端的 Windows 计划任务与 Linux 服务名称（两者相同）；含角色，同一台电脑上 TARGET / VISITOR 可以并存"""
    return 'frpc-%s-%s' % (project, role.lower())


def ps_str(s):
    return "'" + s.replace("'", "''") + "'"


def fill(tpl, **vals):
    """替换模板中的 @键@；值须已按目标语言加好引号"""
    out = re.sub(r'@([A-Z][A-Z0-9_]*)@', lambda m: vals[m.group(1)], tpl)
    if re.search(r'@[A-Z][A-Z0-9_]*@', out):
        fail('内部错误：模板中有未替换的占位符')
    return out


def client_doc(role, c, mode_text, has_exe):
    name = client_name(c['project'], role)
    tp, vp, ver = c['target_port'], c['visitor_port'], c['version']
    if role == 'TARGET':
        head = ['frp 客户端 —— 被访问端（TARGET）', '=' * 46, '',
                '作用：把本机 TCP %d 端口（例如远程桌面 3389）提供给访问端（VISITOR）。' % tp]
        tail = ['- 被访问端须开启对应服务（例如远程桌面），并使用强密码；远程桌面建议开启网络级别身份验证（NLA）。']
    else:
        head = ['frp 客户端 —— 访问端（VISITOR）', '=' * 46, '',
                '作用：在本机监听 127.0.0.1:%d，连接它即到达被访问端电脑的 TCP %d 端口。' % (vp, tp),
                '      例如远程桌面：运行 mstsc，「计算机」填写 127.0.0.1:%d。' % vp]
        tail = ['- 127.0.0.1:%d 只有本机可以连接。' % vp,
                '- ' + ('流量全部经服务器中转，速度受服务器带宽限制。' if c['mode'] == 'stcp'
                        else '首次连接需数秒建立点对点通道；打不通时自动改走服务器中转。')]
    body = [
        '连接方式：' + mode_text,
        '服务器：%s:%d（TLS 加密，用本目录的 ca.crt 校验服务器证书）' % (c['ip'], c['frps_port']),
        '项目名称：%s；frp 版本：%s（安装时自动下载，并校验官方 SHA256）' % (c['project'], ver),
        '',
        '【Windows】',
        '1. 把整个文件夹放到固定位置，例如 C:\\frpc\\%s-%s（安装后不要移动或删除）。' % (c['project'], role.lower()),
        '2. 双击 run.bat，在授权窗口中选择「是」。脚本会：',
        '   - 下载 frpc.exe 并校验 SHA256（本目录已有同版本 frpc.exe 时跳过）；',
        '   - 创建开机自启计划任务「%s」，以 LocalService 身份在后台运行。' % name,
        '3. 移动文件夹或替换 frpc.toml / ca.crt 后，需重新运行 run.bat。',
        '卸载：双击 uninstall.bat，然后删除文件夹。',
        '',
        '【Linux（systemd）】',
        '1. 把整个文件夹复制到电脑上，在文件夹中执行：sudo bash install.sh',
        '   frpc 安装到 /opt/%s，服务名称 %s.service。' % (name, name),
        '2. 查看状态：systemctl status %s    查看日志：journalctl -u %s -f' % (name, name),
        '卸载：sudo bash install.sh --uninstall',
        '',
        '注意事项：',
        '- frpc.toml 内含认证密钥与访问密钥，请勿公开或上传到网上。',
        '- 安装时需能访问 %s；下载失败可按提示重试。' % ('GitHub' if len(c['bases']) == 1 else '部署时选择的下载来源或 GitHub'),
        '  无法联网时：手动下载 frp_%s_windows_amd64.zip（Linux 为 frp_%s_linux_amd64.tar.gz），' % (ver, ver),
        '  把其中的 frpc.exe（Windows）或 frpc（Linux）放到本目录后再安装。',
        '- 杀毒软件（含 Windows Defender）可能误删 frpc.exe，必要时为该文件夹添加排除项。',
        '- 本机端口无需放行；服务器需放行 TCP %d。' % c['frps_port'],
    ]
    if has_exe:
        body.append('- 本目录已附带 Windows 版 frpc.exe，安装时不再下载。')
    return '\n'.join(head + body + tail) + '\n'


FRP_MODES = {
    # 连接方式: 使用的通道类型（TARGET 的 proxies 与 VISITOR 的 visitors 一一对应）
    'fallback': ('xtcp', 'stcp'),
    'stcp': ('stcp',),
}


def build_frp(root, c):
    import tomllib
    root = P(root)
    mode = c.get('mode', '')
    if mode not in FRP_MODES:
        fail('未知的 frp 连接方式：' + mode)
    project, ver = c.get('project', ''), c.get('version', '')
    if not re.fullmatch(PROJECT_RE, project):
        fail('项目名称格式不正确：' + project)
    if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', ver):
        fail('frp 版本号格式不正确')
    for k in ('frps_port', 'web_port', 'target_port', 'visitor_port', 'timeout'):
        c[k] = int(c[k])
    use_xtcp = mode == 'fallback'
    web, keep = flag(c, 'web'), flag(c, 'keep_tunnel')
    ip = c['ip']

    s = [
        '# frps 服务端配置（由 deploy.sh 生成，含认证密钥，请勿公开）',
        'bindAddr = "0.0.0.0"',
        f'bindPort = {c["frps_port"]}',
        '# 客户端如果额外创建了端口映射，只监听本机回环地址，不对外暴露',
        'proxyBindAddr = "127.0.0.1"',
        'detailedErrorsToClient = false',
        'auth.method = "token"',
        f'auth.token = {q(c["token"])}',
        'auth.additionalScopes = ["HeartBeats", "NewWorkConns"]',
        'transport.tls.force = true',
        'transport.tls.certFile = "/etc/frp/server.crt"',
        'transport.tls.keyFile = "/etc/frp/server.key"',
    ]
    if web:
        s += [
            '# WebUI 管理面板（HTTPS，与控制端口使用同一张证书）',
            'webServer.addr = "0.0.0.0"',
            f'webServer.port = {c["web_port"]}',
            f'webServer.user = {q(c["web_user"])}',
            f'webServer.password = {q(c["web_password"])}',
            'webServer.tls.certFile = "/etc/frp/server.crt"',
            'webServer.tls.keyFile = "/etc/frp/server.key"',
            'webServer.pprofEnable = false',
        ]
    s += ['log.to = "console"', 'log.level = "warn"', '']
    frps = '\n'.join(s)

    common = [
        f'serverAddr = {q(ip)}',
        f'serverPort = {c["frps_port"]}',
        'loginFailExit = false',
        'auth.method = "token"',
        f'auth.token = {q(c["token"])}',
        'auth.additionalScopes = ["HeartBeats", "NewWorkConns"]',
        'transport.protocol = "tcp"',
        'transport.tls.enable = true',
        'transport.tls.trustedCaFile = "./ca.crt"',
        f'transport.tls.serverName = {q(ip)}',
        '# info：连上服务器时输出 login to server success，便于排查',
        'log.to = "console"',
        'log.level = "info"',
    ]
    if use_xtcp and c.get('stun'):
        common.append(f'natHoleStunServer = {q(c["stun"])}')

    def proxy(kind, key):
        return [
            '',
            '[[proxies]]',
            f'name = "target_{kind}"',
            f'type = "{kind}"',
            f'secretKey = {q(c[key])}',
            'localIP = "127.0.0.1"',
            f'localPort = {c["target_port"]}',
            'transport.useEncryption = true',
            'transport.useCompression = false',
        ]

    target = ['# frpc 配置 —— 被访问端 TARGET（由 deploy.sh 生成，含认证密钥，请勿公开）'] + common
    visitor = ['# frpc 配置 —— 访问端 VISITOR（由 deploy.sh 生成，含认证密钥，请勿公开）'] + common
    if use_xtcp:
        target += proxy('xtcp', 'xtcp_key')
    target += proxy('stcp', 'stcp_key')
    # fallback：STCP 只作为 XTCP 失败时的备用，不单独监听；stcp：STCP 直接监听本机端口
    visitor += [
        '',
        '# STCP 中转通道：只作为 XTCP 失败时的备用，不单独监听本机端口' if use_xtcp
        else '# 强制中转（STCP）：本机 127.0.0.1:%d → VPS → TARGET 的 TCP %d，不打洞' % (c['visitor_port'], c['target_port']),
        '[[visitors]]',
        'name = "target_stcp_visitor"',
        'type = "stcp"',
        'serverName = "target_stcp"',
        f'secretKey = {q(c["stcp_key"])}',
        'bindAddr = "127.0.0.1"',
        'bindPort = %d' % (-1 if use_xtcp else c['visitor_port']),
        'transport.useEncryption = true',
        'transport.useCompression = false',
    ]
    if use_xtcp:
        visitor += [
            '',
            '[[visitors]]',
            'name = "target_xtcp_visitor"',
            'type = "xtcp"',
            'serverName = "target_xtcp"',
            f'secretKey = {q(c["xtcp_key"])}',
            'bindAddr = "127.0.0.1"',
            f'bindPort = {c["visitor_port"]}',
            f'protocol = {q(c["protocol"])}',
            f'keepTunnelOpen = {"true" if keep else "false"}',
            'transport.useEncryption = true',
            'transport.useCompression = false',
            'fallbackTo = "target_stcp_visitor"',
            f'fallbackTimeoutMs = {c["timeout"]}',
        ]

    root.mkdir(parents=True, exist_ok=True)
    write_text(root / 'frps.toml', frps)
    wait_text = ('%d 秒' % (c['timeout'] // 1000)) if c['timeout'] % 1000 == 0 else ('%d 毫秒' % c['timeout'])
    mode_text = {
        'fallback': 'P2P 打洞（XTCP）优先，%s未连通则改走 VPS 中转（STCP）' % wait_text,
        'stcp': '强制经 VPS 中转（STCP），不打洞',
    }[mode]

    # 客户端安装脚本：下载地址与官方 SHA256
    c['bases'] = [b for b in c.get('bases', '').split('\n') if b]
    if not c['bases'] or not all(re.fullmatch(r'https://[^\s\'"\\`$]+/', b) for b in c['bases']):
        fail('客户端下载地址格式不正确')
    sha = {k: c.get('sha_' + k, '').lower() for k in CLIENT_SHA_KEYS}
    for k, v in sha.items():
        if v and not re.fullmatch(r'[0-9a-f]{64}', v):
            fail('SHA256 格式不正确：' + k)
    has_exe = flag(c, 'has_exe')
    sq = shlex.quote
    for role, body in (('TARGET', target), ('VISITOR', visitor)):
        d = root / 'clients' / role
        d.mkdir(parents=True, exist_ok=True)
        name = client_name(project, role)
        desc = 'frpc %s：项目 %s（%s:%d），由 deploy.sh 创建' % (role, project, ip, c['frps_port'])
        ps1 = fill(INSTALL_PS1, TASK_NAME=ps_str(name), TASK_DESC=ps_str(desc), VERSION=ps_str(ver),
                   SHA_AMD64=ps_str(sha['windows_amd64']), SHA_ARM64=ps_str(sha['windows_arm64']),
                   BASES=', '.join(ps_str(b) for b in c['bases']))
        low = role == 'VISITOR' and c['visitor_port'] < 1024
        sh = fill(INSTALL_SH, ROLE=sq(role), VERSION=sq(ver), SERVICE=sq(name),
                  DESC=sq('frpc %s for %s (%s:%d) (deploy.sh)' % (role, project, ip, c['frps_port'])),
                  LOW_PORT=sq('1' if low else '0'), BASES=' '.join(sq(b) for b in c['bases']),
                  SHA_LINUX_AMD64=sq(sha['linux_amd64']), SHA_LINUX_ARM64=sq(sha['linux_arm64']),
                  SHA_LINUX_ARM_HF=sq(sha['linux_arm_hf']), SHA_LINUX_ARM=sq(sha['linux_arm']))
        write_text(d / 'frpc.toml', '\n'.join(body) + '\n')
        write_text(d / 'run.bat', RUN_BAT, crlf=True)
        write_text(d / 'uninstall.bat', UNINSTALL_BAT, crlf=True)
        write_text(d / 'install-task.ps1', ps1, bom=True, crlf=True)
        write_text(d / 'install.sh', sh)
        (d / 'install.sh').chmod(0o755)
        write_text(d / '使用说明.txt', client_doc(role, c, mode_text, has_exe), bom=True, crlf=True)
    for f in [root / 'frps.toml', *root.glob('clients/*/frpc.toml')]:
        tomllib.loads(f.read_text(encoding='utf-8'))
    check_frp(root, mode)


def check_frp(root, mode):
    """按连接方式核对 TARGET / VISITOR 的代理与访问者是否一一对应"""
    import tomllib
    root = P(root)
    t, v = (tomllib.loads((root / 'clients' / r / 'frpc.toml').read_text(encoding='utf-8'))
            for r in ('TARGET', 'VISITOR'))
    want = sorted(FRP_MODES[mode])
    proxies = {p['type']: p for p in t.get('proxies', [])}
    visitors = {x['type']: x for x in v.get('visitors', [])}
    if sorted(proxies) != want or sorted(visitors) != want or v.get('proxies') or t.get('visitors'):
        fail('%s：代理类型不正确' % mode)
    for kind, p in proxies.items():
        x = visitors[kind]
        if x['serverName'] != p['name'] or x['secretKey'] != p['secretKey']:
            fail('%s：%s 的名称或访问密钥不匹配' % (mode, kind))
    entry = visitors['xtcp' if mode == 'fallback' else 'stcp']
    if not 1 <= entry['bindPort'] <= 65535 or entry['bindAddr'] != '127.0.0.1':
        fail('%s：访问端监听地址不正确' % mode)
    if mode == 'fallback':
        if visitors['stcp']['bindPort'] != -1 or entry.get('fallbackTo') != visitors['stcp']['name']:
            fail('fallback：STCP 备用通道配置不正确')
    elif 'fallbackTo' in entry:
        fail('%s：不应配置 fallbackTo' % mode)
    if mode == 'stcp' and ('natHoleStunServer' in t or 'natHoleStunServer' in v):
        fail('stcp：配置中出现了打洞（STUN）设置')


# ---------- Tailscale ACL ----------
def strip_hujson(text):
    return '\n'.join(l for l in text.splitlines() if not l.lstrip().startswith('//'))


RELAY_TAG = 'tag:relay'
TEST_PORTS = (22, 445, 3389, 5900)


def derp_region_lines(c, ind):
    """自建 DERP 区域 "RegionID": {...}，每行缩进 ind 个制表符；节点名称即 RegionID"""
    rid = int(c['region_id'])
    t = '\t' * ind
    return [
        t + '"%d": {' % rid,
        t + '\t"RegionID":   %d,' % rid,
        t + '\t"RegionCode": %s,' % q(c['region_code']),
        t + '\t"RegionName": %s,' % q(c['region_name']),
        t + '\t"Nodes": [',
        t + '\t\t{',
        t + '\t\t\t"Name":     %s,' % q(str(rid)),
        t + '\t\t\t"RegionID": %d,' % rid,
        t + '\t\t\t"HostName": %s,' % q(c['server_ip']),
        t + '\t\t\t"IPv4":     %s,' % q(c['server_ip']),
        t + '\t\t\t"IPv6":     %s,' % q(c.get('server_ip6') or 'none'),
        t + '\t\t\t"DERPPort": %d,' % int(c['derp_port']),
        t + '\t\t\t"STUNPort": %d,' % int(c['stun_port']),
        t + '\t\t\t"CertName": %s' % q(c['cert_name']),
        t + '\t\t}',
        t + '\t]',
        t + '}',
    ]


def check_region(region, rid):
    node = region['Nodes'][0]
    assert region['RegionID'] == rid and len(region['Nodes']) == 1
    assert node['Name'] == str(rid) and node['RegionID'] == rid
    assert re.fullmatch(r'sha256-raw:[0-9a-f]{64}', node['CertName'])


def build_acl(out, c):
    relay, derp = flag(c, 'relay'), flag(c, 'derp')
    owner = c.get('owner', '')
    if owner and not re.fullmatch(r'[^\s"\\:,]+@[^\s"\\:,]+', owner):
        fail('登录账号格式不正确')
    L = []
    a = L.append
    a('// Tailscale 访问控制策略（Policy file）')
    a('// 由 deploy.sh 生成于 %s。本机：%s（Tailscale IP %s，标签 %s）' % (c['date'], c['hostname'], c['ts_ip'], RELAY_TAG))
    a('//')
    a('// 格式：HuJSON（允许 // 注释的 JSON）。')
    a('// 使用：在 https://login.tailscale.com/admin/acls 的 JSON editor 中整份替换后保存。')
    if derp:
        a('// 多台 VPS：只粘贴第一台的本文件；其余各台把各自的 derp-region-<RegionID>.txt 合并到 derpMap → Regions。')
    a('{')
    sections = []
    sections.append([
        '\t// 标签：%s 标记部署 Peer Relay / DERP 的公网 VPS，只有管理员可以分配' % RELAY_TAG,
        '\t"tagOwners": {',
        '\t\t%s: ["autogroup:admin"]' % q(RELAY_TAG),
        '\t}',
    ])
    g = [
        '\t"grants": [',
        '\t\t// 本人名下的设备之间互通；带标签的 VPS 不在其中',
        '\t\t{',
        '\t\t\t"src": ["autogroup:member"],',
        '\t\t\t"dst": ["autogroup:member"],',
        '\t\t\t"ip":  ["*"]',
        '\t\t},',
        '\t\t// 本人设备可经 tailnet 连接 VPS 的 SSH（备用管理通道），VPS 也因此能识别本人设备',
        '\t\t//（自建 DERP 的 --verify-clients 依赖这一点）。VPS 不能主动连接本人设备。',
        '\t\t{',
        '\t\t\t"src": ["autogroup:member"],',
        '\t\t\t"dst": [%s],' % q(RELAY_TAG),
        '\t\t\t"ip":  ["tcp:22"]',
        '\t\t}' + (',' if relay else ''),
    ]
    if relay:
        g += [
            '\t\t// Peer Relay：本人设备可经 %s 的 VPS 中继流量（端到端加密，VPS 无法解密）' % RELAY_TAG,
            '\t\t{',
            '\t\t\t"src": ["autogroup:member"],',
            '\t\t\t"dst": [%s],' % q(RELAY_TAG),
            '\t\t\t"app": {',
            '\t\t\t\t"tailscale.com/cap/relay": []',
            '\t\t\t}',
            '\t\t}',
        ]
    g.append('\t]')
    sections.append(g)
    sections.append([
        '\t// Tailscale SSH（官方默认规则）：本人可登录本人名下开启了 Tailscale SSH 的设备，',
        '\t// 登录前需在浏览器确认身份（check）。带标签的 VPS 不在其中。',
        '\t"ssh": [',
        '\t\t{',
        '\t\t\t"action": "check",',
        '\t\t\t"src":    ["autogroup:member"],',
        '\t\t\t"dst":    ["autogroup:self"],',
        '\t\t\t"users":  ["autogroup:nonroot", "root"]',
        '\t\t}',
        '\t]',
    ])
    if derp:
        rid = int(c['region_id'])
        sections.append([
            '\t// 自建 DERP：CertName 固定自签证书的 SHA256 指纹，客户端据此校验服务器。证书到期后需更新。',
            '\t"derpMap": {',
            '\t\t// false：保留官方 DERP 作为备用；true：只使用自建 DERP',
            '\t\t"OmitDefaultRegions": %s,' % ('true' if flag(c, 'omit') else 'false'),
            '\t\t"Regions": {',
        ] + derp_region_lines(c, 3) + [
            '\t\t}',
            '\t}',
        ])
    tests = [
        '\t"tests": [',
        '\t\t{',
        '\t\t\t"src":  %s,' % q(RELAY_TAG),
        '\t\t\t"deny": [%s]' % ', '.join(q('%s:%d' % (owner or '<登录账号>', n)) for n in TEST_PORTS),
        '\t\t}',
        '\t]',
    ]
    test_note = '\t// 测试：保存策略时检查；VPS 能连接本人设备的下列端口时，后台拒绝保存'
    if owner:
        sections.append([test_note] + tests)
    for i, sec in enumerate(sections):
        if i:
            a('')
        if i < len(sections) - 1 or not owner:
            sec[-1] += ','      # HuJSON 允许末尾逗号；未识别账号时为取消注释 tests 预留
        L.extend(sec)
    if not owner:
        a('')
        a(test_note)
        a('\t// 未能识别 Tailscale 登录账号：将 <登录账号> 换成登录账号后取消注释')
        L.extend('\t// ' + l[1:] for l in tests)
    a('}')
    text = '\n'.join(L) + '\n'
    data = json.loads(re.sub(r',(\s*[}\]])', r'\1', strip_hujson(text)))
    assert data['tagOwners'] == {RELAY_TAG: ['autogroup:admin']}
    assert data['grants'][0] == {'src': ['autogroup:member'], 'dst': ['autogroup:member'], 'ip': ['*']}
    assert all(set(x['src']) == {'autogroup:member'} for x in data['grants'])
    if relay:
        assert data['grants'][2]['app'] == {'tailscale.com/cap/relay': []}
    if derp:
        check_region(data['derpMap']['Regions'][str(rid)], rid)
    assert data['ssh'] == [{'action': 'check', 'src': ['autogroup:member'], 'dst': ['autogroup:self'],
                            'users': ['autogroup:nonroot', 'root']}]
    assert ('tests' in data) == bool(owner)
    write_text(out, text)


def build_derp_region(out, c):
    rid = int(c['region_id'])
    L = [
        '// 自建 DERP 区域 %d（%s），由 deploy.sh 生成于 %s。' % (rid, c['region_name'], c['date']),
        '// 合并：把下面整段粘贴到策略文件 derpMap → Regions 中，与已有区域之间用逗号分隔；RegionID 不能重复。',
    ] + derp_region_lines(c, 0)
    text = '\n'.join(L) + '\n'
    check_region(json.loads('{' + strip_hujson(text) + '}')[str(rid)], rid)
    write_text(out, text)


# ---------- hosts ----------
def hosts(src, dest, name):
    text = P(src).read_text(encoding='utf-8') if P(src).exists() else ''
    result, done, has_localhost = [], False, False
    for line in text.splitlines():
        head, sep, comment = line.partition('#')
        tokens = head.split()
        if tokens and tokens[0] == '127.0.0.1' and 'localhost' in tokens[1:]:
            has_localhost = True
        if tokens and tokens[0] == '127.0.1.1':
            names = [name] + [t for t in tokens[1:] if t != name]
            line = '127.0.1.1\t' + ' '.join(dict.fromkeys(names))
            if sep:
                line += '  #' + comment
            done = True
        result.append(line)
    if not has_localhost:
        result.insert(0, '127.0.0.1\tlocalhost')
    if not done:
        result.append('127.0.1.1\t' + name)
    write_text(dest, '\n'.join(result) + '\n')


def set_env(path, key, value):
    p = P(path)
    lines = p.read_text(encoding='utf-8').splitlines() if p.exists() else []
    pat = re.compile(r'^\s*' + re.escape(key) + r'\s*=')
    new, found = [], False
    for line in lines:
        if pat.match(line) and not found:
            found = True
            new.append('%s="%s"' % (key, value))
        else:
            new.append(line)
    if not found:
        new.append('%s="%s"' % (key, value))
    write_text(p, '\n'.join(new) + '\n')


def main():
    a = sys.argv[1:]
    if not a:
        fail('缺少子命令')
    cmd, args = a[0], a[1:]
    if cmd == 'ipv4':
        sys.exit(0 if public_v4(args[0]) else 1)
    elif cmd == 'ipv6':
        try:
            a6 = ipaddress.IPv6Address(args[0].strip())
        except ValueError:
            sys.exit(1)
        sys.exit(0 if a6.is_global and not a6.is_multicast and not a6.ipv4_mapped else 1)
    elif cmd == 'ts-self':
        # tailscale status --json → 第一行：本机是否带指定标签（1/0）；第二行：唯一的登录账号（无法确定时为空）
        try:
            d = json.loads(sys.stdin.read())
        except ValueError:
            sys.exit(1)
        tags = (d.get('Self') or {}).get('Tags') or []
        names = set()
        for u in (d.get('User') or {}).values():
            n = str((u or {}).get('LoginName', ''))
            if re.fullmatch(r'[^\s"\\:,]+@[^\s"\\:,]+', n):
                names.add(n)
        print('1' if args[0] in tags else '0')
        print(names.pop() if len(names) == 1 else '')
    elif cmd == 'client-name':
        print(client_name(args[0], args[1]))
    elif cmd == 'hostname-valid':
        sys.exit(0 if re.fullmatch(r'[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?', args[0]) else 1)
    elif cmd == 'stun-valid':
        m = re.fullmatch(r'([A-Za-z0-9.-]+):([0-9]{1,5})', args[0])
        sys.exit(0 if m and 1 <= int(m[2]) <= 65535 else 1)
    elif cmd == 'extract-files':
        extract_files(args[0], args[1], args[2:])
    elif cmd == 'extract-tree':
        extract_tree(args[0], args[1], args[2])
    elif cmd == 'zip-extract':
        zip_extract(args[0], args[1], args[2])
    elif cmd == 'elf-arch':
        elf_arch(args[0], args[1])
    elif cmd == 'gh-tag':
        tag = json.loads(P(args[0]).read_text(encoding='utf-8')).get('tag_name', '')
        if not isinstance(tag, str) or not re.fullmatch(r'v?[0-9]+\.[0-9]+\.[0-9]+', tag):
            fail('无法识别版本号')
        print(tag)
    elif cmd == 'gh-digest':
        d = json.loads(P(args[0]).read_text(encoding='utf-8'))
        for asset in d.get('assets', []):
            if asset.get('name') == args[1]:
                v = str(asset.get('digest') or '')
                if v.startswith('sha256:') and re.fullmatch(r'[0-9a-fA-F]{64}', v[7:]):
                    print(v[7:].lower())
                    return
        fail('没有 digest')
    elif cmd == 'checksum-get':
        for line in P(args[0]).read_text(encoding='utf-8', errors='replace').splitlines():
            parts = line.split()
            if len(parts) >= 2 and parts[-1].lstrip('*') == args[1] and re.fullmatch(r'[0-9a-fA-F]{64}', parts[0]):
                print(parts[0].lower())
                return
        fail('没有找到')
    elif cmd == 'first-hex':
        m = re.search(r'\b[0-9a-fA-F]{64}\b', P(args[0]).read_text(encoding='utf-8', errors='replace'))
        if not m:
            fail('没有 SHA256')
        print(m.group(0).lower())
    elif cmd == 'go-latest':
        data = json.loads(P(args[0]).read_text(encoding='utf-8'))
        for rel in data:
            if not rel.get('stable'):
                continue
            for f in rel.get('files', []):
                if f.get('os') == args[1] and f.get('arch') == args[2] and f.get('kind') == 'archive' \
                        and str(f.get('filename', '')).endswith('.tar.gz') \
                        and re.fullmatch(r'[0-9a-f]{64}', str(f.get('sha256', ''))) \
                        and re.fullmatch(r'go[0-9][0-9A-Za-z.]*\.%s-%s\.tar\.gz' % (args[1], args[2]), f['filename']):
                    print(rel['version'], f['filename'], f['sha256'])
                    return
        fail('没有找到匹配的 Go 安装包')
    elif cmd == 'ts-json-version':
        d = json.loads(P(args[0]).read_text(encoding='utf-8'))
        v = str(d.get('TarballsVersion') or d.get('Version') or '')
        if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', v):
            fail('无法识别版本号')
        print(v)
    elif cmd == 'deb-latest':
        # APT 软件源 Packages 索引中指定软件包的最高版本：版本 路径 大小 SHA256
        best = None
        text = P(args[0]).read_text(encoding='utf-8', errors='replace')
        for block in re.split(r'\n\s*\n', text):
            f = {}
            for line in block.splitlines():
                k, sep, v = line.partition(':')
                if sep and not line[:1].isspace():
                    f[k.strip()] = v.strip()
            ver, fn, size, sha = (f.get(k, '') for k in ('Version', 'Filename', 'Size', 'SHA256'))
            if f.get('Package') != args[1] or not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', ver):
                continue
            if not re.fullmatch(r'pool/[A-Za-z0-9._+~-]+\.deb', fn) or not size.isdigit() \
                    or not re.fullmatch(r'[0-9a-fA-F]{64}', sha):
                continue
            key = tuple(int(x) for x in ver.split('.'))
            if best is None or key > best[0]:
                best = (key, ver, fn, size, sha.lower())
        if best is None:
            fail('索引中没有 %s' % args[1])
        print(*best[1:])
    elif cmd == 'pgp-check':
        b = P(args[0]).read_bytes()
        sys.exit(0 if len(b) > 100 and b[0] in (0x98, 0x99, 0x9a, 0xc6) else 1)
    elif cmd == 'cert-sha256':
        text = P(args[0]).read_text(encoding='ascii')
        m = re.search(r'-----BEGIN CERTIFICATE-----(.+?)-----END CERTIFICATE-----', text, re.S)
        if not m:
            fail('不是 PEM 证书')
        print(hashlib.sha256(base64.b64decode(''.join(m.group(1).split()))).hexdigest())
    elif cmd == 'set-env':
        set_env(args[0], args[1], args[2])
    elif cmd == 'hosts':
        hosts(args[0], args[1], args[2])
    elif cmd == 'build-frp':
        build_frp(args[0], read_fields())
    elif cmd == 'frp-check':
        check_frp(args[0], args[1])
    elif cmd == 'build-acl':
        build_acl(args[0], read_fields())
    elif cmd == 'build-derp-region':
        build_derp_region(args[0], read_fields())
    elif cmd == 'zip':
        root, out = P(args[0]), P(args[1])
        with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED) as z:
            for p in sorted(root.rglob('*')):
                if not p.is_symlink() and (p.is_file() or p.is_dir()):
                    z.write(p, p.relative_to(root).as_posix())
    elif cmd == 'zip-check':
        with zipfile.ZipFile(args[0]) as z:
            if z.testzip() is not None:
                fail('ZIP 校验失败')
            names = set(z.namelist())
        for need in args[1:]:
            if need not in names:
                fail('ZIP 中缺少 ' + need)
        if any(n.endswith(('.key', '.csr')) for n in names):
            fail('私钥不得放入客户端包')
    else:
        fail('未知子命令：' + cmd)


if __name__ == '__main__':
    main()
PY
}

# ------------------------------------------------------------------ 预检 ----
preflight() {
    local os_id os_ver
    [[ $EUID -eq 0 ]] || die '请以 root 身份运行。'
    [[ -t 0 && -t 1 ]] || die '请在交互式终端中运行（不支持管道或重定向输入）。'
    [[ -r /etc/os-release ]] || die '无法识别操作系统（缺少 /etc/os-release）。'
    os_id=$(. /etc/os-release && printf '%s' "${ID-}")
    os_ver=$(. /etc/os-release && printf '%s' "${VERSION_ID-}")
    OS_NAME=$(. /etc/os-release && printf '%s' "${PRETTY_NAME-}")
    CODENAME=$(. /etc/os-release && printf '%s' "${VERSION_CODENAME-}")
    if [[ $os_id != debian ]] || [[ $os_ver != 12 && $os_ver != 13 ]]; then
        die "只支持 Debian 12 / 13，当前系统：${OS_NAME:-未知}。"
    fi
    [[ $CODENAME =~ ^[a-z]+$ ]] || die '无法识别 Debian 版本代号。'
    [[ -d /run/systemd/system ]] || die '需要由 systemd 管理的系统（不支持普通容器或 chroot）。'
    case $(uname -m) in
        x86_64) ARCH=amd64 ;;
        aarch64|arm64) ARCH=arm64 ;;
        *) die "只支持 amd64 / arm64，当前为 $(uname -m)。" ;;
    esac
    command -v flock >/dev/null 2>&1 || die '缺少 flock（util-linux），请先安装。'
    exec 9>"$LOCK_FILE"
    flock -n 9 || die '另一个部署脚本正在运行。'
}

# 启动后先更新软件源（只刷新软件包索引，不升级系统）
update_sources() {
    PHASE='更新软件源'
    if apt_update; then
        ok '软件源已更新'
        return 0
    fi
    warn '软件源更新失败（见上方 apt 输出）。'
    if ! yesno '仍然继续？（使用现有软件包索引）' n; then die '已退出，系统未修改。'; fi
    APT_UPDATED=1
}

ensure_base_deps() {
    local p
    local -a need=(curl ca-certificates openssl python3 tar gzip iproute2 util-linux adduser procps) missing=()
    PHASE='安装基础依赖'
    for p in "${need[@]}"; do
        if ! pkg_installed "$p"; then missing+=("$p"); fi
    done
    if (( ${#missing[@]} == 0 )); then
        ok '基础依赖已就绪'
        return 0
    fi
    note "安装基础依赖：${missing[*]}"
    apt_install "${missing[@]}" || die '基础依赖安装失败（见上方 apt 输出）。'
    ok '基础依赖已安装'
}

list_files() {
    local -n __arr=$1
    local __pat=$2 __f
    __arr=()
    while IFS= read -r -d '' __f; do __arr+=("$__f"); done \
        < <(find "$SCRIPT_DIR" -maxdepth 1 -type f -name "$__pat" -print0 | sort -zV)
}

scan_offline() {
    local -a all=()
    list_files OFF_FRP_LINUX "frp_*_linux_${ARCH}.tar.gz"
    list_files OFF_FRP_WIN 'frp_*_windows_*.zip'
    list_files OFF_TS "tailscale_*_${ARCH}.tgz"
    list_files OFF_GO "go*.linux-${ARCH}.tar.gz"
    all=("${OFF_FRP_LINUX[@]}" "${OFF_FRP_WIN[@]}" "${OFF_TS[@]}" "${OFF_GO[@]}")
    if (( ${#all[@]} )); then
        note "离线包（$SCRIPT_DIR）："
        printf '         %s\n' "${all[@]##*/}"
    else
        note '未找到离线包，安装包将在线下载。'
    fi
    if [[ -n ${SSH_CONNECTION:-} && -z ${TMUX:-} && ${TERM:-} != screen* ]]; then
        note '建议在 tmux / screen 中运行，防止 SSH 断线中断部署。'
    fi
}

# -------------------------------------------------------------- 交互收集 ----
# label_clean 文本：转成只含字母、数字、点、连字符的名称（最多 40 位）
label_clean() {
    local s
    s=$(printf '%s' "${1:0:80}" | LC_ALL=C sed -E 's/[^A-Za-z0-9.-]+/-/g; s/^[.-]+//')
    s=${s:0:40}
    while [[ $s == *[.-] ]]; do s=${s%?}; done
    printf '%s' "${s:-server}"
}

label_valid() { [[ $1 =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,38}[A-Za-z0-9])?$ ]]; }

# project_dir_free 名称 [上级目录]：<上级目录>/<名称>（默认 /root）不存在，或是本脚本先前创建的导出目录
project_dir_free() {
    local d=${2:-/root}/$1
    [[ ! -e $d && ! -L $d ]] || [[ -d $d && ! -L $d && -f $d/$EXPORT_MARK ]]
}

collect_project() {
    local def
    step '项目名称'
    def=$(label_clean "$(hostnamectl --static 2>/dev/null || hostname 2>/dev/null || true)")
    hint "项目名称用于导出目录 /root/<项目名称>、客户端包文件名和客户端的计划任务 / 服务名称（例如 frpc-${def}-target）。"
    hint '多台 VPS 使用不同的项目名称，客户端可在同一台电脑上并存。'
    while :; do
        ask PROJECT '项目名称（字母、数字、点、连字符，最多 40 位）' "$def"
        if ! label_valid "$PROJECT"; then
            warn '格式不正确：只能包含字母、数字、点、连字符，且首尾须为字母或数字。'
            continue
        fi
        if ! project_dir_free "$PROJECT"; then
            warn "/root/$PROJECT 已存在，且不是本脚本的导出目录；请换一个项目名称。"
            continue
        fi
        break
    done
    EXPORT_ROOT=/root/$PROJECT
    if [[ -d $EXPORT_ROOT ]]; then note "导出目录 $EXPORT_ROOT 已存在（先前部署），同名文件将被覆盖。"; fi
}

collect_hostname() {
    step '系统主机名'
    CURRENT_HOST=$(hostnamectl --static 2>/dev/null || true)
    if [[ -z $CURRENT_HOST ]]; then CURRENT_HOST=$(hostname); fi
    NEW_HOST=$CURRENT_HOST
    note "当前主机名：$CURRENT_HOST"
    if yesno '是否修改系统主机名？' n; then
        while :; do
            ask NEW_HOST '新主机名（字母、数字、连字符，1～63 位，不能以连字符开头或结尾）' ''
            if py hostname-valid "$NEW_HOST"; then break; fi
            warn '主机名格式不正确。'
        done
        if [[ $NEW_HOST != "$CURRENT_HOST" ]]; then CHANGE_HOST=1; fi
        if (( CHANGE_HOST )) && { [[ -d /etc/cloud ]] || command -v cloud-init >/dev/null 2>&1; }; then
            PRESERVE_CLOUD=1
            note '检测到 cloud-init，将设置 preserve_hostname，防止重启后主机名被还原。'
        fi
    fi
}

collect_components() {
    step '选择要部署的组件'
    if yesno '部署 frp 服务端（含 Windows / Linux 客户端包 TARGET / VISITOR）？' y; then WANT_FRP=1; fi
    if yesno '部署 Tailscale 节点（默认开启 Peer Relay）？' y; then WANT_TS=1; fi
    if yesno '部署自建 DERP 中继（derper）？' y; then WANT_DERP=1; fi
    if (( WANT_DERP && ! WANT_TS )); then
        note '自建 DERP 依赖本机 Tailscale 验证客户端（--verify-clients），已加入 Tailscale。'
        WANT_TS=1
    fi
    if (( ! WANT_FRP && ! WANT_TS && ! CHANGE_HOST )); then
        die '未选择任何组件。'
    fi
}

# ensure_server_ip [inline]：inline 表示在当前步骤内询问，不另起一步
ensure_server_ip() {
    local cand="" a v url
    if [[ -n $SERVER_IP ]]; then return 0; fi
    if [[ ${1-} == inline ]]; then sub '服务器公网 IPv4'; else step '服务器公网 IPv4'; fi
    while read -r a; do
        if py ipv4 "$a"; then cand=$a; break; fi
    done < <({ ip -4 -o addr show scope global 2>/dev/null || true; } | awk '{split($4, p, "/"); print p[1]}')
    if [[ -n $cand ]]; then
        note "网卡上找到公网地址：$cand"
    else
        note '网卡上无公网 IPv4（1:1 NAT），查询出口地址。'
        # 多个来源依次尝试；4.ipw.cn、myip.ipip.net 在中国大陆可用
        for url in https://api.ipify.org https://4.ipw.cn https://myip.ipip.net https://ipv4.icanhazip.com; do
            v=$(curl --noproxy '*' -4 -fsS --connect-timeout 3 --max-time 5 "$url" 2>/dev/null \
                | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -n 1 || true)
            if [[ -n $v ]] && py ipv4 "$v"; then cand=$v; break; fi
        done
        if [[ -n $cand ]]; then note "查询结果：$cand"; else warn '查询失败，请手动输入。'; fi
    fi
    while :; do
        ask SERVER_IP '服务器公网 IPv4（请与主机商控制台核对）' "$cand"
        if py ipv4 "$SERVER_IP"; then break; fi
        warn '请输入有效的公网 IPv4 地址。'
    done
}

collect_frp() {
    local def base sel
    local -a args=()
    step 'frp 服务端与客户端'
    FW_COMP=frp

    sub '安装包'
    FRP_DL=""; GH_PREFIX=""; FRP_VERSION=""; FRP_LOCAL=""
    def=github
    if (( ${#OFF_FRP_LINUX[@]} )); then args+=(local "脚本目录下的离线包（${#OFF_FRP_LINUX[@]} 个）"); def=local; fi
    args+=("${FRP_SOURCES[@]}")
    choose_key FRP_SRC 'frp 服务端安装包来源（在线下载均为最新版本）：' "$def" "${args[@]}"
    if [[ $FRP_SRC == local ]]; then
        pick_file FRP_LOCAL '请选择 frp 离线包：' "${OFF_FRP_LINUX[@]}"
        base=${FRP_LOCAL##*/}
        if [[ $base =~ ^frp_([0-9]+\.[0-9]+\.[0-9]+)_linux_${ARCH}\.tar\.gz$ ]]; then
            FRP_VERSION=${BASH_REMATCH[1]}
        else
            die "无法从文件名识别 frp 版本：$base"
        fi
    else
        set_frp_dl "$FRP_SRC"
        FRP_SRC=online
    fi

    sub '客户端'
    hint '客户端包内含 Windows / Linux 安装脚本，在两端电脑上运行即可安装。'
    hint '安装脚本自动下载与服务端同版本的 frpc（校验官方 SHA256），并设为开机自启。'
    if [[ -z $FRP_DL ]]; then
        choose_key sel '客户端下载 frpc 的来源（失败时改用 GitHub 官方）：' github "${FRP_SOURCES[@]}"
        set_frp_dl "$sel"
    else
        if [[ $FRP_DL == github ]]; then
            note '客户端同样从 GitHub 官方下载。'
        else
            note "客户端使用同一下载来源（$(frp_dl_desc)），失败时改用 GitHub 官方。"
        fi
    fi
    FRP_WIN_SRC=download; FRP_WIN_LOCAL=""; FRP_WIN_VERSION=""
    if (( ${#OFF_FRP_WIN[@]} )); then
        choose_key FRP_WIN_SRC 'Windows 版 frpc.exe：' download \
            download '安装时由客户端电脑下载（推荐）' \
            local    "附带脚本目录下的 Windows 离线包（客户端电脑无法联网时用，${#OFF_FRP_WIN[@]} 个）"
    fi
    if [[ $FRP_WIN_SRC == local ]]; then
        pick_file FRP_WIN_LOCAL '请选择 Windows 包：' "${OFF_FRP_WIN[@]}"
        base=${FRP_WIN_LOCAL##*/}
        if [[ $base =~ ^frp_([0-9]+\.[0-9]+\.[0-9]+)_windows_(amd64|arm64)\.zip$ ]]; then
            FRP_WIN_VERSION=${BASH_REMATCH[1]}; FRP_WIN_ARCH=${BASH_REMATCH[2]}
        else
            die "无法识别 Windows 包文件名：$base"
        fi
        if [[ -n $FRP_VERSION && $FRP_WIN_VERSION != "$FRP_VERSION" ]]; then
            warn "Windows 包版本 $FRP_WIN_VERSION 与服务端 $FRP_VERSION 不同，不附带；客户端安装时将自行下载 $FRP_VERSION。"
            FRP_WIN_SRC=download; FRP_WIN_LOCAL=""; FRP_WIN_VERSION=""
        fi
    fi

    sub '端口'
    ask_port FRPS_PORT 'frps 服务端口' 7500 TCP open
    FRP_WEB=0
    if yesno '启用 frp WebUI 管理面板（HTTPS）？' y; then
        FRP_WEB=1
        ask_port FRP_WEB_PORT 'frp WebUI 端口' 8000 TCP suggest
        while :; do
            ask FRP_WEB_USER 'WebUI 用户名' admin
            if [[ -n $FRP_WEB_USER && ! $FRP_WEB_USER =~ [[:cntrl:][:space:]] ]]; then break; fi
            warn '用户名不能为空或含空格。'
        done
        while :; do
            read_q FRP_WEB_PASSWORD 'WebUI 密码（留空自动生成）: '
            if [[ -z $FRP_WEB_PASSWORD ]]; then FRP_WEB_PASSWORD=$(openssl rand -hex 12); note '已生成，见部署摘要。'; break; fi
            if (( ${#FRP_WEB_PASSWORD} >= 8 )) && [[ ! $FRP_WEB_PASSWORD =~ [[:cntrl:]] ]]; then break; fi
            warn '密码至少 8 个字符。'
        done
    fi
    ask_port FRP_TARGET_PORT 'TARGET（被访问端）共享的本机端口' 3389 TCP client
    ask_port FRP_VISITOR_PORT 'VISITOR（访问端）本机监听端口' 9969 TCP client

    sub '连接方式'
    hint 'P2P 打洞：两端电脑直接连接，速度快、不占服务器带宽，但部分网络（如对称型 NAT）打不通。'
    hint 'VPS 中转：流量全部经服务器转发，任何网络都能连，速度受服务器带宽限制。'
    choose_key FRP_MODE 'frp 连接方式：' fallback \
        fallback 'P2P 打洞优先，打不通时自动改走 VPS 中转（推荐）' \
        stcp     '强制经 VPS 中转（不打洞）'

    sub '连接参数'
    FRP_TIMEOUT=10000; FRP_PROTOCOL=quic; FRP_KEEP=1; FRP_STUN=""; FRP_CERT_DAYS=3650
    if [[ $FRP_MODE == fallback ]]; then
        recommend '10 秒未打通改走中转；QUIC；预建隧道；frp 内置 STUN；证书 3650 天'
    else
        recommend '证书 3650 天'
    fi
    if ! yesno '使用推荐的连接参数？' y; then
        if [[ $FRP_MODE == fallback ]]; then
            ask_int FRP_TIMEOUT 'P2P 超时后改走中转（毫秒）' 10000 500 60000
            choose_key FRP_PROTOCOL 'P2P（XTCP）隧道协议：' quic quic 'QUIC（推荐）' kcp 'KCP'
            FRP_KEEP=0
            if yesno '预先建立并保持 P2P 隧道？' y; then FRP_KEEP=1; fi
            if yesno '自定义 P2P 打洞的 STUN 服务器？' n; then
                warn 'STUN 服务器须支持 RFC 5780（返回 OTHER-ADDRESS）；Tailscale DERP 的 STUN 不支持，不能填写 derper 地址。'
                while :; do
                    ask FRP_STUN 'STUN 地址（主机:端口，例如 stun.example.com:3478）' ''
                    if py stun-valid "$FRP_STUN"; then break; fi
                    warn '格式应为 主机:端口。'
                done
            fi
        fi
        ask_int FRP_CERT_DAYS 'frp TLS 证书有效天数' 3650 30 36500
    fi

    sub '密钥'
    FRP_XTCP_KEY=""; FRP_STCP_KEY=""
    if yesno '自动生成 Token 与访问密钥？' y; then
        FRP_TOKEN=$(openssl rand -hex 32)
        FRP_STCP_KEY=$(openssl rand -hex 32)
        if [[ $FRP_MODE == fallback ]]; then FRP_XTCP_KEY=$(openssl rand -hex 32); fi
        note '已生成随机密钥。'
    else
        ask_secret FRP_TOKEN 'frps 认证 Token'
        if [[ $FRP_MODE == fallback ]]; then
            ask_secret FRP_XTCP_KEY 'P2P（XTCP）访问密钥'
            while [[ $FRP_XTCP_KEY == "$FRP_TOKEN" ]]; do
                warn '访问密钥不能与 Token 相同。'
                ask_secret FRP_XTCP_KEY 'P2P（XTCP）访问密钥'
            done
        fi
        ask_secret FRP_STCP_KEY '中转（STCP）访问密钥'
        while [[ $FRP_STCP_KEY == "$FRP_TOKEN" || $FRP_STCP_KEY == "$FRP_XTCP_KEY" ]]; do
            warn '访问密钥不能与其它密钥相同。'
            ask_secret FRP_STCP_KEY '中转（STCP）访问密钥'
        done
    fi
}

frp_mode_desc() {
    case $FRP_MODE in
        fallback)
            if (( FRP_TIMEOUT % 1000 == 0 )); then
                printf 'P2P 打洞优先，%s 秒未打通改走 VPS 中转' "$((FRP_TIMEOUT / 1000))"
            else
                printf 'P2P 打洞优先，%s 毫秒未打通改走 VPS 中转' "$FRP_TIMEOUT"
            fi
            ;;
        stcp)     printf '强制经 VPS 中转（不打洞）' ;;
    esac
}

ts_installed_version() {
    if ! command -v tailscale >/dev/null 2>&1; then return 0; fi
    { tailscale version 2>/dev/null || true; } | head -n 1 | sed -nE 's/^([0-9]+\.[0-9]+\.[0-9]+).*/\1/p'
}

collect_tailscale() {
    local base other
    local -a args=()
    step 'Tailscale 节点'
    FW_COMP=ts

    sub '安装'
    args+=(apt '官方 APT 软件源 pkgs.tailscale.com（推荐）')
    if (( ${#OFF_TS[@]} )); then args+=(local "脚本目录下的离线静态包（${#OFF_TS[@]} 个）"); fi
    args+=(static '官方静态包 pkgs.tailscale.com')
    choose_key TS_SRC 'Tailscale 安装方式：' apt "${args[@]}"
    TS_VER_HINT=""
    case $TS_SRC in
        local)
            pick_file TS_LOCAL '请选择 Tailscale 离线包：' "${OFF_TS[@]}"
            base=${TS_LOCAL##*/}
            if [[ $base =~ ^tailscale_([0-9]+\.[0-9]+\.[0-9]+)_${ARCH}\.tgz$ ]]; then
                TS_VER_HINT=${BASH_REMATCH[1]}
            else
                die "无法从文件名识别 Tailscale 版本：$base"
            fi
            ;;
    esac
    if [[ -n $TS_VER_HINT ]] && ! ver_ge "$TS_VER_HINT" "$TS_MIN_RELAY"; then
        warn "Tailscale $TS_VER_HINT 低于 $TS_MIN_RELAY，不支持 Peer Relay。"
    fi
    ask_port TS_PORT 'tailscaled 直连端口' 41641 UDP suggest

    sub '登录'
    hint "本机以标签 $TS_TAG 登录；登录前须在 tailnet 策略的 tagOwners 中定义 $TS_TAG（见 README）。"
    TS_LOGIN=url; TS_AUTHKEY=""
    choose_key TS_LOGIN '登录方式：' url \
        url '浏览器登录（显示登录链接）' \
        key 'auth key（管理后台 Settings → Keys 生成）'
    if [[ $TS_LOGIN == key ]]; then ask_ts_authkey; fi
    while :; do
        ask TS_HOSTNAME '本机在 tailnet 中的名称' "$NEW_HOST"
        if py hostname-valid "$TS_HOSTNAME"; then break; fi
        warn '名称格式不正确（字母、数字、连字符）。'
    done

    sub 'Peer Relay 中继'
    RELAY_ENABLE=0; RELAY_PORT=0; RELAY_STATIC=0
    if yesno '开启 Peer Relay？' y; then
        RELAY_ENABLE=1
        ask_port RELAY_PORT 'Peer Relay 端口' 40000 UDP open
    fi

    sub '其它设置'
    TS_ACCEPT_DNS=0; TS_SSH=0
    other='不接受 tailnet DNS；不开启 Tailscale SSH'
    if (( RELAY_ENABLE )); then other+='；Peer Relay 自动发现公网地址'; fi
    recommend "$other"
    if ! yesno '使用推荐的其它设置？' y; then
        if yesno '接受 tailnet DNS（MagicDNS）？' n; then TS_ACCEPT_DNS=1; fi
        if yesno '开启 Tailscale SSH？' n; then TS_SSH=1; fi
        if (( RELAY_ENABLE )) && yesno 'Peer Relay 通告静态地址（公网IP:端口）？' n; then
            ensure_server_ip inline
            RELAY_STATIC=1
        fi
    fi
}

ask_ts_authkey() {
    while :; do
        ask_hidden TS_AUTHKEY 'auth key（输入不显示）'
        if [[ $TS_AUTHKEY =~ ^tskey-[A-Za-z0-9_-]+$ ]]; then break; fi
        warn 'auth key 格式不正确，应以 tskey- 开头。'
    done
}

collect_derp() {
    local def code sel v6
    local -a args=()
    step '自建 DERP 中继'
    FW_COMP=derp
    hint 'derper 在本机编译（与 Tailscale 同版本），需要下载 Go 与 Go 模块。'

    sub 'Go 编译环境'
    GO_SRC=online; GO_BASE=""; GO_LOCAL=""; KEEP_GO=0
    def=godev
    if (( ${#OFF_GO[@]} )); then args+=(local "脚本目录下的 Go 离线包（${#OFF_GO[@]} 个）"); def=local; fi
    args+=(godev  '在线下载：go.dev（Go 官方）'
           google '在线下载：golang.google.cn（Go 官方中国站点）'
           ustc   '在线下载：mirrors.ustc.edu.cn/golang（中国科学技术大学镜像）'
           nju    '在线下载：mirror.nju.edu.cn/golang（南京大学镜像）'
           custom '在线下载：自定义镜像地址')
    choose_key sel 'Go 来源（在线下载均校验官方 SHA256）：' "$def" "${args[@]}"
    case $sel in
        local)  GO_SRC=local; pick_file GO_LOCAL '请选择 Go 离线包：' "${OFF_GO[@]}" ;;
        google) GO_BASE=https://golang.google.cn/dl/ ;;
        ustc)   GO_BASE=https://mirrors.ustc.edu.cn/golang/ ;;
        nju)    GO_BASE=https://mirror.nju.edu.cn/golang/ ;;
        godev)  GO_BASE=https://go.dev/dl/ ;;
        custom)
            while :; do
                ask GO_BASE '镜像目录地址（https:// 开头、/ 结尾，其下直接是 go*.linux-*.tar.gz）' ''
                if [[ $GO_BASE =~ ^https://[^[:space:]]+/$ ]]; then break; fi
                warn '格式不正确。'
            done
            ;;
    esac
    hint 'Go 模块是编译 derper 需要的依赖；无论选哪种下载方式，都经 Go 官方校验数据库校验。'
    choose_key sel 'Go 模块下载方式（GOPROXY）：' official \
        official  '默认：proxy.golang.org（Go 官方，不做任何设置时 Go 就用它）' \
        direct    '不经代理：直接从各依赖的源码仓库下载（需要 git，较慢）' \
        goproxycn '经 https://goproxy.cn 下载（第三方，中国大陆可用）' \
        goproxyio '经 https://goproxy.io 下载（第三方）' \
        custom    '自定义代理地址'
    GO_SUMDB=sum.golang.org
    case $sel in
        official)  GOPROXY_URL='https://proxy.golang.org,direct' ;;
        direct)    GOPROXY_URL=direct ;;
        goproxycn) GOPROXY_URL='https://goproxy.cn,direct'; GO_SUMDB=sum.golang.google.cn ;;
        goproxyio) GOPROXY_URL='https://goproxy.io,direct'; GO_SUMDB=sum.golang.google.cn ;;
        custom)
            while :; do
                ask GOPROXY_URL 'GOPROXY 值（例如 https://example.com/goproxy/,direct）' ''
                if [[ $GOPROXY_URL =~ ^https://[^[:space:]]+$ ]]; then break; fi
                warn '需要以 https:// 开头。'
            done
            ;;
    esac

    sub '端口'
    ask_port DERP_PORT 'DERP HTTPS 端口' 8443 TCP open
    ask_port STUN_PORT 'DERP STUN 端口' 3478 UDP open
    DERP_IPV6=none
    v6=$(detect_ipv6)
    if [[ -n $v6 ]]; then
        note "检测到公网 IPv6：$v6"
        if yesno 'DERP 同时使用该 IPv6 地址？（上述端口需在主机商防火墙/安全组同样放行 IPv6）' y; then DERP_IPV6=$v6; fi
    fi

    sub '区域'
    code=${NEW_HOST,,}
    if [[ ! $code =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]]; then code=""; fi
    ask_int DERP_REGION_ID 'RegionID（900～999，多台 VPS 不能重复）' 900 900 999
    while :; do
        ask DERP_REGION_CODE 'RegionCode（小写字母、数字、连字符，最多 32 位）' "$code"
        if [[ $DERP_REGION_CODE =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]]; then break; fi
        warn '格式不正确。'
    done
    while :; do
        ask DERP_REGION_NAME 'RegionName（显示于 tailscale netcheck）' "$NEW_HOST"
        if [[ -n $DERP_REGION_NAME && ${#DERP_REGION_NAME} -le 64 && ! $DERP_REGION_NAME =~ [[:cntrl:]] ]]; then break; fi
        warn '名称不能为空，最多 64 个字符。'
    done

    sub '其它设置'
    DERP_CERT_DAYS=3650; DERP_OMIT=0
    recommend '证书 3650 天；保留官方 DERP；编译后不保留 Go'
    if ! yesno '使用推荐的其它设置？' y; then
        ask_int DERP_CERT_DAYS 'DERP 自签证书有效天数' 3650 30 36500
        if yesno '只使用自建 DERP（不使用官方 DERP）？' n; then DERP_OMIT=1; fi
        if yesno '编译后保留 Go 到 /usr/local/go？' n; then KEEP_GO=1; fi
    fi
}

show_summary() {
    local frp_desc win_desc ts_desc go_desc web_desc login_desc relay_desc
    frame_open '配置摘要'
    case $FRP_SRC in
        local) frp_desc="离线包 ${FRP_LOCAL##*/}" ;;
        *)     frp_desc="在线下载最新版本（$(frp_dl_desc)）" ;;
    esac
    win_desc="安装时自行下载（$(frp_dl_desc)）"
    if [[ $FRP_DL != github ]]; then win_desc="安装时自行下载（$(frp_dl_desc)，失败时改用 GitHub 官方）"; fi
    if [[ $FRP_WIN_SRC == local ]]; then win_desc="Windows 附带离线包 ${FRP_WIN_LOCAL##*/}；Linux 安装时自行下载"; fi
    case $TS_SRC in
        apt)   ts_desc='官方 APT 软件源' ;;
        local) ts_desc="离线静态包 ${TS_LOCAL##*/}" ;;
        *)     ts_desc='在线下载官方静态包' ;;
    esac
    case $GO_SRC in
        local)  go_desc="Go 离线包 ${GO_LOCAL##*/}" ;;
        *)      go_desc="在线下载 Go（$GO_BASE）" ;;
    esac
    web_desc='不启用'
    if (( FRP_WEB )); then web_desc="TCP $FRP_WEB_PORT（用户 $FRP_WEB_USER）"; fi
    login_desc='浏览器登录链接'
    if [[ $TS_LOGIN == key ]]; then login_desc='auth key'; fi
    relay_desc='不开启'
    if (( RELAY_ENABLE )); then relay_desc="开启，UDP $RELAY_PORT"; fi

    sub '系统'
    printf '  项目名称     : %s；导出目录：%s\n' "$PROJECT" "$EXPORT_ROOT"
    if (( CHANGE_HOST )); then
        printf '  主机名       : %s → %s\n' "$CURRENT_HOST" "$NEW_HOST"
    else
        printf '  主机名       : %s（不修改）\n' "$CURRENT_HOST"
    fi
    if [[ -n $SERVER_IP ]]; then printf '  公网 IPv4    : %s\n' "$SERVER_IP"; fi
    if (( WANT_FRP )); then
        sub 'frp'
        printf '  服务端安装包 : %s\n' "$frp_desc"
        printf '  客户端 frpc  : %s\n' "$win_desc"
        printf '  frps         : TCP %s；WebUI：%s\n' "$FRPS_PORT" "$web_desc"
        printf '  端口映射     : TARGET 本机 TCP %s → VISITOR 本机 127.0.0.1:%s\n' "$FRP_TARGET_PORT" "$FRP_VISITOR_PORT"
        printf '  连接方式     : %s\n' "$(frp_mode_desc)"
        if [[ $FRP_MODE == stcp ]]; then
            printf '  证书         : %s 天\n' "$FRP_CERT_DAYS"
        else
            printf '  P2P 协议     : %s；预建隧道：%s；证书：%s 天\n' "${FRP_PROTOCOL^^}" "$(yn "$FRP_KEEP")" "$FRP_CERT_DAYS"
        fi
    fi
    if (( WANT_TS )); then
        sub 'Tailscale'
        printf '  安装方式     : %s；直连端口：UDP %s\n' "$ts_desc" "$TS_PORT"
        printf '  登录         : %s；tailnet 名称：%s；标签：%s\n' "$login_desc" "$TS_HOSTNAME" "$TS_TAG"
        printf '  Peer Relay   : %s；接受 DNS：%s；Tailscale SSH：%s\n' "$relay_desc" "$(yn "$TS_ACCEPT_DNS")" "$(yn "$TS_SSH")"
    fi
    if (( WANT_DERP )); then
        sub 'DERP'
        printf '  derper       : 本机编译；%s；Go 模块：%s；校验数据库 %s\n' "$go_desc" \
            "$( if [[ $GOPROXY_URL == direct ]]; then printf '不经代理（direct）'; else printf 'GOPROXY %s' "$GOPROXY_URL"; fi )" "$GO_SUMDB"
        printf '  HTTPS        : TCP %s；STUN：UDP %s；IPv6：%s；证书：%s 天\n' "$DERP_PORT" "$STUN_PORT" \
            "$( if [[ $DERP_IPV6 == none ]]; then printf '不使用'; else printf '%s' "$DERP_IPV6"; fi )" "$DERP_CERT_DAYS"
        printf '  DERP 区域    : %s / %s / %s；只用自建：%s\n' "$DERP_REGION_ID" "$DERP_REGION_CODE" "$DERP_REGION_NAME" "$(yn "$DERP_OMIT")"
    fi
    frame_close
    printf '\n'
    firewall_text
    detect_local_firewall
}

# ------------------------------------------------------- 证书与配置生成 ----
make_frp_pki() {
    local d=$1
    install -d -m 700 "$d"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -sha256 \
        -days "$((FRP_CERT_DAYS + 365))" -subj '/CN=frp private CA' \
        -addext 'basicConstraints=critical,CA:TRUE,pathlen:0' \
        -addext 'keyUsage=critical,keyCertSign,cRLSign' \
        -addext 'subjectKeyIdentifier=hash' \
        -keyout "$d/ca.key" -out "$d/ca.crt" 2>/dev/null
    openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -sha256 \
        -subj "/CN=$SERVER_IP" -keyout "$d/server.key" -out "$d/server.csr" 2>/dev/null
    cat > "$d/server.ext" <<EOF
subjectAltName=IP:$SERVER_IP
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=serverAuth
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid,issuer
EOF
    openssl x509 -req -in "$d/server.csr" -CA "$d/ca.crt" -CAkey "$d/ca.key" \
        -set_serial "0x$(openssl rand -hex 16)" -days "$FRP_CERT_DAYS" -sha256 \
        -extfile "$d/server.ext" -out "$d/server.crt" 2>/dev/null
    openssl verify -CAfile "$d/ca.crt" -purpose sslserver -verify_ip "$SERVER_IP" "$d/server.crt" >/dev/null \
        || die 'frp 服务器证书校验失败。'
    # CA 签发私钥只在本次运行中使用，签发后立即删除，不保存、不导出。
    rm -f -- "$d/ca.key" "$d/server.csr" "$d/server.ext"
}

# build_frp_files 是否附带frpc.exe(0|1) 输出目录
build_frp_files() {
    local a
    local -a sha=()
    for a in "${CLIENT_ASSETS[@]}"; do sha+=("sha_${a%%.*}" "${CLIENT_SHA[${a%%.*}]-}"); done
    printf '%s\0' \
        ip "$SERVER_IP" frps_port "$FRPS_PORT" web "$FRP_WEB" web_port "$FRP_WEB_PORT" \
        web_user "$FRP_WEB_USER" web_password "$FRP_WEB_PASSWORD" \
        target_port "$FRP_TARGET_PORT" visitor_port "$FRP_VISITOR_PORT" \
        mode "$FRP_MODE" timeout "$FRP_TIMEOUT" protocol "$FRP_PROTOCOL" keep_tunnel "$FRP_KEEP" \
        stun "$FRP_STUN" token "$FRP_TOKEN" xtcp_key "$FRP_XTCP_KEY" stcp_key "$FRP_STCP_KEY" \
        version "$FRP_VERSION" has_exe "$1" project "$PROJECT" bases "$(frp_client_bases)" "${sha[@]}" \
        | py build-frp "$2"
}

# client_name TARGET|VISITOR：客户端的 Windows 计划任务与 Linux 服务名称（两者相同）
client_name() { py client-name "$PROJECT" "$1"; }

client_zip_name() { printf 'frpc-%s.zip' "$PROJECT"; }

make_derp_cert() {
    local d=$1 crt key san
    crt="$d/$SERVER_IP.crt"; key="$d/$SERVER_IP.key"
    install -d -m 700 "$d"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -sha256 \
        -days "$DERP_CERT_DAYS" -subj "/CN=$SERVER_IP" \
        -addext "subjectAltName=IP:$SERVER_IP" \
        -addext 'basicConstraints=critical,CA:FALSE' \
        -addext 'keyUsage=critical,digitalSignature' \
        -addext 'extendedKeyUsage=serverAuth' \
        -keyout "$key" -out "$crt" 2>/dev/null
    san=$(openssl x509 -in "$crt" -noout -ext subjectAltName 2>/dev/null || true)
    [[ $san == *"IP Address:$SERVER_IP"* ]] || die 'DERP 证书缺少 IP SAN。'
    DERP_CERTNAME="sha256-raw:$(openssl x509 -in "$crt" -outform DER | sha256sum | awk '{print $1}')"
}

# acl_fields：生成 ACL 与 DERP 区域片段共用的字段
acl_fields() {
    printf '%s\0' \
        date "$(date '+%Y-%m-%d %H:%M')" hostname "$TS_HOSTNAME" ts_ip "$TS_IP4" owner "$TS_OWNER" \
        relay "$RELAY_ENABLE" derp "$WANT_DERP" omit "$DERP_OMIT" \
        region_id "$DERP_REGION_ID" region_code "$DERP_REGION_CODE" region_name "$DERP_REGION_NAME" \
        server_ip "$SERVER_IP" server_ip6 "$DERP_IPV6" derp_port "$DERP_PORT" stun_port "$STUN_PORT" \
        cert_name "$DERP_CERTNAME"
}

render_acl() { acl_fields | py build-acl "$1"; }
render_region() { acl_fields | py build-derp-region "$1"; }

# 第一个公网 IPv6 地址（网卡上 scope global，排除临时、未就绪地址与内网地址）
detect_ipv6() {
    local a
    while read -r a; do
        a=${a%%/*}
        if py ipv6 "$a"; then printf '%s' "$a"; return 0; fi
    done < <(ip -6 -o addr show scope global -deprecated -tentative 2>/dev/null | awk '{print $4}' || true)
    return 0
}

# ------------------------------------------------- 下载阶段（不修改系统）----
stage_frp() {
    local dir=$WORK/frp top asset r has_exe=0
    install -d -m 700 "$dir" "$dir/bin"
    if [[ $FRP_SRC == local ]]; then
        FRP_TGZ=$FRP_LOCAL
        note "使用离线包 ${FRP_TGZ##*/}（未联网校验来源）"
    else
        FRP_VERSION=$(frp_latest_version)
        if [[ ! $FRP_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            warn '无法获取 frp 最新版本号（github.com 与 api.github.com 都无法访问），请手动输入。'
            while :; do
                ask FRP_VERSION 'frp 版本号（例如 0.72.0）' ''
                FRP_VERSION=${FRP_VERSION#v}
                if [[ $FRP_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then break; fi
                warn '格式应为 主版本.次版本.修订号，例如 0.72.0。'
            done
        fi
        note "frp 版本：$FRP_VERSION"
        asset="frp_${FRP_VERSION}_linux_${ARCH}.tar.gz"
        FRP_TGZ="$dir/$asset"
        frp_download "$FRP_VERSION" "$asset" "$FRP_TGZ"
    fi
    top="frp_${FRP_VERSION}_linux_${ARCH}"
    py extract-files "$FRP_TGZ" "$dir/bin" "$top/frps=frps" "$top/frpc=frpc"
    py elf-arch "$dir/bin/frps" "$ARCH"
    py elf-arch "$dir/bin/frpc" "$ARCH"
    check_version "$dir/bin/frps" "$FRP_VERSION" frps
    check_version "$dir/bin/frpc" "$FRP_VERSION" frpc

    # Windows 离线包只在与服务端同版本时附带（客户端安装脚本按版本判断是否需要下载）
    if [[ $FRP_WIN_SRC == local ]]; then
        if [[ $FRP_WIN_VERSION == "$FRP_VERSION" ]]; then
            py zip-extract "$FRP_WIN_LOCAL" "frp_${FRP_WIN_VERSION}_windows_${FRP_WIN_ARCH}/frpc.exe" "$dir/frpc.exe"
            has_exe=1
        else
            warn "Windows 离线包版本 $FRP_WIN_VERSION 与服务端 $FRP_VERSION 不同，不附带；客户端安装时将自行下载。"
        fi
    fi
    load_client_sha

    make_frp_pki "$dir/pki"
    build_frp_files "$has_exe" "$dir/stage"
    for r in TARGET VISITOR; do
        cp "$dir/pki/ca.crt" "$dir/stage/clients/$r/ca.crt"
        if (( has_exe )); then cp "$dir/frpc.exe" "$dir/stage/clients/$r/frpc.exe"; fi
        ( cd "$dir/stage/clients/$r" && "$dir/bin/frpc" verify -c ./frpc.toml >/dev/null ) \
            || die "$r 的 frpc.toml 未通过 frpc 官方校验。"
    done
    ok "frp $FRP_VERSION 安装包、证书与客户端配置已准备好"
}

stage_tailscale() {
    local dir=$WORK/ts tgz ver top file size sum
    install -d -m 700 "$dir"
    TS_TARGET_VER=""
    case $TS_SRC in
        apt)
            fetch "https://pkgs.tailscale.com/stable/debian/${CODENAME}.noarmor.gpg" "$dir/keyring.gpg" quiet \
                || die '下载 Tailscale 软件源签名密钥失败（请检查本机能否访问 pkgs.tailscale.com）。'
            py pgp-check "$dir/keyring.gpg" || die '下载到的 Tailscale 软件源签名密钥格式不正确。'
            # 安装包在此预先下载（显示进度），安装阶段由 apt 按签名索引核对后直接使用
            fetch "https://pkgs.tailscale.com/stable/debian/dists/${CODENAME}/main/binary-${ARCH}/Packages" "$dir/Packages" quiet \
                || die '下载 Tailscale 软件源索引失败（请检查本机能否访问 pkgs.tailscale.com）。'
            read -r ver file size sum < <(py deb-latest "$dir/Packages" tailscale) \
                || die '无法从 Tailscale 软件源索引识别版本。'
            TS_DEB="$dir/tailscale_${ver}_${ARCH}.deb"
            note "下载 Tailscale $ver（约 $(( (size + 500000) / 1000000 )) MB，pkgs.tailscale.com）"
            fetch_big "https://pkgs.tailscale.com/stable/debian/$file" "$TS_DEB" \
                || die '已停止，系统未修改。'
            [[ $(stat -c %s "$TS_DEB") == "$size" ]] || die 'Tailscale 安装包大小与软件源索引不符。'
            verify_sha256 "$TS_DEB" "$sum"
            TS_DEB_VER=$ver; TS_DEB_SHA=$sum; TS_TARGET_VER=$ver
            ;;
        local|static)
            if [[ $TS_SRC == local ]]; then
                tgz=$TS_LOCAL; ver=$TS_VER_HINT
                note "使用离线包 ${tgz##*/}（未联网校验来源）"
            else
                fetch 'https://pkgs.tailscale.com/stable/?mode=json' "$dir/pkgs.json" quiet \
                    || die '无法获取 Tailscale 最新版本信息（请检查本机能否访问 pkgs.tailscale.com）。'
                ver=$(py ts-json-version "$dir/pkgs.json") || die '无法识别 Tailscale 版本号。'
                tgz="$dir/tailscale_${ver}_${ARCH}.tgz"
                note "下载 Tailscale $ver 静态包（pkgs.tailscale.com）"
                fetch_big "https://pkgs.tailscale.com/stable/tailscale_${ver}_${ARCH}.tgz" "$tgz" \
                    || die '已停止，系统未修改。'
                fetch "https://pkgs.tailscale.com/stable/tailscale_${ver}_${ARCH}.tgz.sha256" "$dir/tgz.sha256" quiet \
                    || die '下载 Tailscale 校验文件失败。'
                verify_sha256 "$tgz" "$(py first-hex "$dir/tgz.sha256")"
            fi
            top="tailscale_${ver}_${ARCH}"
            py extract-files "$tgz" "$dir" "$top/tailscale=tailscale" "$top/tailscaled=tailscaled" \
                "$top/systemd/tailscaled.service=tailscaled.service" "$top/systemd/tailscaled.defaults=tailscaled.defaults"
            py elf-arch "$dir/tailscale" "$ARCH"
            py elf-arch "$dir/tailscaled" "$ARCH"
            TS_TARGET_VER=$ver
            ;;
    esac
    if [[ ! $TS_TARGET_VER =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then TS_TARGET_VER=""; fi
    ok 'Tailscale 安装文件已准备好'
}

prepare_go() {
    local json ver file sum
    case $GO_SRC in
        local)
            note "解压 ${GO_LOCAL##*/}（未联网校验来源）"
            py extract-tree "$GO_LOCAL" "$WORK/goroot" go
            GO_BIN=$WORK/goroot/go/bin/go
            ;;
        online)
            # 版本与 SHA256 取自 Go 官方：选 go.dev / 自定义时先查 go.dev，选中国站点或镜像时先查 golang.google.cn
            json=$WORK/go-dl.json
            local -a info=(https://go.dev/dl/?mode=json https://golang.google.cn/dl/?mode=json)
            case $GO_BASE in
                https://golang.google.cn/*|https://mirrors.ustc.edu.cn/*|https://mirror.nju.edu.cn/*)
                    info=("${info[1]}" "${info[0]}") ;;
            esac
            if ! fetch "${info[0]}" "$json" quiet 2>/dev/null; then
                fetch "${info[1]}" "$json" quiet \
                    || die '无法获取 Go 版本信息（go.dev 与 golang.google.cn 都无法访问，可改用 Go 离线包）。'
            fi
            read -r ver file sum < <(py go-latest "$json" linux "$ARCH") || die '无法识别最新 Go 版本。'
            note "下载 $file（$GO_BASE）"
            fetch_big "${GO_BASE}${file}" "$WORK/$file" || die "下载 Go 失败：${GO_BASE}${file}"
            verify_sha256 "$WORK/$file" "$sum"
            py extract-tree "$WORK/$file" "$WORK/goroot" go
            GO_BIN=$WORK/goroot/go/bin/go
            ;;
    esac
    "$GO_BIN" version >/dev/null 2>&1 || die "Go 无法运行：$GO_BIN"
    note "Go：$("$GO_BIN" version)"
}

build_derper() {
    local mod=tailscale.com/cmd/derper@latest
    local -a envs
    if [[ -n $TS_TARGET_VER ]]; then mod="tailscale.com/cmd/derper@v$TS_TARGET_VER"; fi
    install -d -m 700 "$WORK/gohome" "$WORK/derp"
    envs=(HOME="$WORK/gohome" PATH="$(dirname "$GO_BIN"):/usr/local/bin:/usr/bin:/bin"
          GOPATH="$WORK/gopath" GOMODCACHE="$WORK/gopath/pkg/mod" GOCACHE="$WORK/gocache"
          GOBIN="$WORK/derp" GOPROXY="$GOPROXY_URL" GOSUMDB="$GO_SUMDB"
          GOTOOLCHAIN=auto GOFLAGS=-modcacherw CGO_ENABLED=0)
    while :; do
        note "编译 $mod（需下载依赖，约数分钟）"
        if env -i "${envs[@]}" "$GO_BIN" install -trimpath -ldflags='-s -w' "$mod"; then break; fi
        if [[ $mod != *@latest ]] && yesno '编译失败，改用 derper@latest 重试？' y; then
            mod=tailscale.com/cmd/derper@latest
            continue
        fi
        if yesno '编译失败，重试？' y; then continue; fi
        die 'derper 编译失败，请检查 Go 模块下载方式（GOPROXY）是否可访问；中国大陆服务器可改选 goproxy.cn。'
    done
    [[ -x $WORK/derp/derper ]] || die '未找到编译生成的 derper。'
    py elf-arch "$WORK/derp/derper" "$ARCH"
}

stage_derp() {
    prepare_go
    # 不经代理（direct）时，Go 直接从源码仓库拉取依赖，需要 git
    if [[ $GOPROXY_URL == direct ]] && ! command -v git >/dev/null 2>&1; then
        note '安装 git（不经代理下载 Go 模块需要）'
        apt_install git || die 'git 安装失败（见上方 apt 输出）。'
    fi
    build_derper
    make_derp_cert "$WORK/derp/cert"
    ok 'derper 程序与自签证书已准备好'
}

stage_all() {
    PHASE='下载并校验安装包'
    step '下载并校验安装包'
    if (( WANT_FRP )); then stage_frp; fi
    if (( WANT_TS )); then stage_tailscale; fi
    if (( WANT_DERP )); then stage_derp; fi
    return 0
}

# ----------------------------------------------------------- 安装阶段 ----
apply_hostname() {
    if (( ! CHANGE_HOST )); then return 0; fi
    PHASE='修改主机名'
    step '修改主机名'
    py hosts /etc/hosts "$WORK/hosts.new" "$NEW_HOST"
    # 通过原文件写入，保留 /etc/hosts 的权限与可能存在的挂载
    cat "$WORK/hosts.new" > /etc/hosts
    hostnamectl set-hostname "$NEW_HOST"
    [[ $(hostnamectl --static) == "$NEW_HOST" ]] || die '主机名修改后与输入不一致，请检查 hostnamectl。'
    if (( PRESERVE_CLOUD )); then
        install -d -m 755 /etc/cloud/cloud.cfg.d
        printf '# Written by deploy.sh: keep the manually set hostname across reboots.\npreserve_hostname: true\nmanage_etc_hosts: false\n' \
            > /etc/cloud/cloud.cfg.d/99-deploy-preserve-hostname.cfg
        chmod 644 /etc/cloud/cloud.cfg.d/99-deploy-preserve-hostname.cfg
    fi
    ok "主机名已改为 $NEW_HOST"
}

ts_login() {
    local -a args
    # --reset：本机已登录过时（重新部署），按本次选择的设置覆盖，未列出的 up 参数恢复默认
    args=(up --reset "--hostname=$TS_HOSTNAME" "--advertise-tags=$TS_TAG" "--accept-dns=$(tf "$TS_ACCEPT_DNS")"
          "--ssh=$(tf "$TS_SSH")" --timeout=10m)
    if [[ $TS_LOGIN == key ]]; then
        printf '%s' "$TS_AUTHKEY" > "$WORK/ts-authkey"
        chmod 600 "$WORK/ts-authkey"
        args+=("--auth-key=file:$WORK/ts-authkey")
    else
        note '请在 10 分钟内用浏览器打开下方链接完成登录。'
    fi
    while ! tailscale "${args[@]}"; do
        warn "Tailscale 登录未完成。提示 tags invalid or not permitted 时，先在 tailnet 策略的 tagOwners 中定义 $TS_TAG。"
        if ! yesno '重试？' y; then die 'Tailscale 未登录，部署已停止。'; fi
        if [[ $TS_LOGIN == key ]] && yesno '重新输入 auth key？' n; then
            ask_ts_authkey
            printf '%s' "$TS_AUTHKEY" > "$WORK/ts-authkey"
        fi
    done
    rm -f -- "$WORK/ts-authkey"
    TS_AUTHKEY=""
}

ts_relay() {
    local v
    v=$(ts_installed_version)
    if (( ! RELAY_ENABLE )); then
        # 重新部署时关闭先前开启的 Peer Relay（该设置由 tailscale set 保存，up --reset 不会清除）
        if [[ -z $v ]] || ver_ge "$v" "$TS_MIN_RELAY"; then
            tailscale set --relay-server-port= >/dev/null 2>&1 || true
        fi
        return 0
    fi
    if [[ -n $v ]] && ! ver_ge "$v" "$TS_MIN_RELAY"; then
        warn "当前 Tailscale $v 不支持 Peer Relay（需要 $TS_MIN_RELAY 及以上），已跳过。"
        RELAY_ENABLE=0
        return 0
    fi
    tailscale set "--relay-server-port=$RELAY_PORT" || die '开启 Peer Relay 失败。'
    if (( RELAY_STATIC )); then
        tailscale set "--relay-server-static-endpoints=$SERVER_IP:$RELAY_PORT" || die '设置 Peer Relay 静态地址失败。'
    else
        # 清除先前部署可能设置的静态地址；旧版本没有该参数时忽略
        tailscale set --relay-server-static-endpoints= >/dev/null 2>&1 || true
    fi
    ok "Peer Relay 已开启：UDP $RELAY_PORT"
}

# 预先下载的安装包与 apt 已验证签名的索引核对 SHA256，一致则放入 apt 缓存（apt 按大小识别缓存，不重复下载）
ts_cache_deb() {
    local want dir=/var/cache/apt/archives/ D=""
    [[ -n $TS_DEB && -f $TS_DEB ]] || return 1
    want=$(apt-cache show "tailscale=$TS_DEB_VER" 2>/dev/null | sed -n 's/^SHA256: *//p' | head -n 1 || true)
    if [[ ${want,,} != "$TS_DEB_SHA" ]]; then
        warn '已下载的 Tailscale 安装包与软件源签名索引不一致，改由 apt 下载。'
        return 1
    fi
    eval "$(apt-config shell D Dir::Cache::Archives/d 2>/dev/null || true)"
    if [[ -n $D && -d $D ]]; then dir=${D%/}/; fi
    install -m 644 "$TS_DEB" "${dir}tailscale_${TS_DEB_VER}_${ARCH}.deb" || return 1
}

install_tailscale() {
    local i
    PHASE='安装 Tailscale'
    step '安装并登录 Tailscale'
    case $TS_SRC in
        apt)
            install -m 644 "$WORK/ts/keyring.gpg" /usr/share/keyrings/tailscale-archive-keyring.gpg
            printf 'deb [signed-by=/usr/share/keyrings/tailscale-archive-keyring.gpg] https://pkgs.tailscale.com/stable/debian %s main\n' \
                "$CODENAME" > /etc/apt/sources.list.d/tailscale.list
            chmod 644 /etc/apt/sources.list.d/tailscale.list
            apt_update force || warn '部分软件源更新失败（见上方输出），继续安装 Tailscale。'
            if ts_cache_deb; then
                note "安装 Tailscale ${TS_DEB_VER}（使用已下载的安装包）"
                apt_install "tailscale=$TS_DEB_VER" || die 'Tailscale 安装失败（见上方 apt 输出）。'
            else
                note '安装 Tailscale（由 apt 下载）'
                apt_install tailscale || die 'Tailscale 安装失败（见上方 apt 输出）。'
            fi
            ;;
        local|static)
            install -m 755 "$WORK/ts/tailscaled" /usr/sbin/tailscaled
            install -m 755 "$WORK/ts/tailscale" /usr/bin/tailscale
            install -m 644 "$WORK/ts/tailscaled.service" /etc/systemd/system/tailscaled.service
            install -m 644 "$WORK/ts/tailscaled.defaults" /etc/default/tailscaled
            ;;
    esac
    py set-env /etc/default/tailscaled PORT "$TS_PORT"
    systemctl daemon-reload
    systemctl enable tailscaled.service >/dev/null 2>&1 || warn '无法设置 tailscaled 开机自启，请检查 systemctl status tailscaled。'
    systemctl restart tailscaled.service || die 'tailscaled 启动失败，请查看 journalctl -u tailscaled。'
    for i in $(seq 1 30); do
        if [[ -S /run/tailscale/tailscaled.sock ]] && tailscale version >/dev/null 2>&1; then break; fi
        sleep 1
    done
    TS_INSTALLED_VER=$(ts_installed_version)
    note "Tailscale 版本：${TS_INSTALLED_VER:-未知}"
    ts_login
    ts_relay
    TS_IP4=""
    for i in $(seq 1 20); do
        TS_IP4=$(tailscale ip -4 2>/dev/null | head -n 1 || true)
        if [[ $TS_IP4 =~ ^100\.[0-9.]+$ ]]; then break; fi
        TS_IP4=""
        sleep 1
    done
    [[ -n $TS_IP4 ]] || die '无法获取本机的 Tailscale IPv4 地址。'
    ts_self_info
    ok "Tailscale 已登录：$TS_HOSTNAME（$TS_IP4）"
}

# 本机是否带 $TS_TAG 标签，以及 tailnet 的登录账号（写入 ACL tests）
ts_self_info() {
    local info
    TS_TAGGED=0; TS_OWNER=""
    info=$(tailscale status --json 2>/dev/null | py ts-self "$TS_TAG" 2>/dev/null || true)
    if [[ ${info%%$'\n'*} == 1 ]]; then TS_TAGGED=1; fi
    if [[ $info == *$'\n'* ]]; then TS_OWNER=${info#*$'\n'}; fi
    if (( ! TS_TAGGED )); then
        warn "本机未带标签 $TS_TAG，导出的 ACL 规则不会作用于本机；请在后台 Machines 页为本机添加该标签。"
    fi
    if [[ -z $TS_OWNER ]]; then
        warn '未能识别 tailnet 登录账号，导出的 ACL 中 tests 段为注释状态。'
    fi
}

write_derper_unit() {
    local user_lines="" caps=""
    if [[ $DERP_USER == derper ]]; then
        user_lines=$'User=derper\nGroup=derper'
        caps=$(cap_lines "$DERP_PORT")
    fi
    cat <<EOF
[Unit]
Description=Tailscale DERP relay server (deploy.sh)
Wants=network-online.target tailscaled.service
After=network-online.target tailscaled.service

[Service]
Type=simple
${user_lines}
Environment=HOME=/var/lib/derper
StateDirectory=derper
StateDirectoryMode=0700
ExecStart=/usr/local/bin/derper -c /var/lib/derper/derper.key -a :${DERP_PORT} -http-port -1 -stun-port ${STUN_PORT} -hostname ${SERVER_IP} -certmode manual -certdir /etc/derper/certs -verify-clients
Restart=on-failure
RestartSec=5
TimeoutStopSec=15
UMask=0077
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadOnlyPaths=/etc/derper
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
${caps}

[Install]
WantedBy=multi-user.target
EOF
}

derp_selfcheck() {
    local i got page
    for i in $(seq 1 20); do
        if systemctl is-active --quiet derper.service; then
            got=$(timeout 5 openssl s_client -connect "127.0.0.1:$DERP_PORT" </dev/null 2>/dev/null \
                  | openssl x509 -outform DER 2>/dev/null | sha256sum | awk '{print $1}' || true)
            page=$(curl --noproxy '*' -fsk --max-time 5 "https://127.0.0.1:$DERP_PORT/" 2>/dev/null || true)
            if [[ "sha256-raw:$got" == "$DERP_CERTNAME" && $page == *DERP* ]]; then return 0; fi
        fi
        sleep 1
    done
    return 1
}

install_derper() {
    local crt=/etc/derper/certs/$SERVER_IP.crt key=/etc/derper/certs/$SERVER_IP.key
    PHASE='安装 DERP 中继'
    step '安装自建 DERP 中继'
    ensure_system_user derper
    install -d -o root -g derper -m 750 /etc/derper /etc/derper/certs
    install -m 755 "$WORK/derp/derper" /usr/local/bin/derper
    install -o root -g derper -m 644 "$WORK/derp/cert/$SERVER_IP.crt" "$crt"
    install -o root -g derper -m 640 "$WORK/derp/cert/$SERVER_IP.key" "$key"
    DERP_USER=derper
    if ! runuser -u derper -- tailscale status --json >/dev/null 2>&1; then
        warn 'derper 账户无法访问 tailscaled（--verify-clients 需要），改为以 root 运行。'
        DERP_USER=root
    fi
    write_derper_unit > "$WORK/derper.service"
    install -m 644 "$WORK/derper.service" /etc/systemd/system/derper.service
    systemctl daemon-reload
    # restart：重新部署时让已在运行的 derper 加载新程序与新证书
    systemctl restart derper.service || die 'derper 启动失败，请查看 journalctl -u derper。'
    if ! derp_selfcheck; then
        journalctl -u derper.service -n 20 --no-pager >&2 || true
        die 'DERP 自检失败（HTTPS 没有响应，或证书指纹与预期不符）。'
    fi
    systemctl enable derper.service >/dev/null 2>&1
    ok "DERP 已运行：HTTPS TCP $DERP_PORT，STUN UDP $STUN_PORT（运行身份：$DERP_USER）"
}

write_frps_unit() {
    local -a ports=("$FRPS_PORT")
    if (( FRP_WEB )); then ports+=("$FRP_WEB_PORT"); fi
    cat <<EOF
[Unit]
Description=frp server (deploy.sh)
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=frp
Group=frp
ExecStart=/usr/local/bin/frps -c /etc/frp/frps.toml
Restart=on-failure
RestartSec=5
TimeoutStopSec=15
UMask=0077
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadOnlyPaths=/etc/frp
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
$(cap_lines "${ports[@]}")

[Install]
WantedBy=multi-user.target
EOF
}

wait_tls() {
    local port=$1 i
    for i in $(seq 1 20); do
        if timeout 5 openssl s_client -connect "127.0.0.1:$port" -CAfile /etc/frp/ca.crt \
               -verify_ip "$SERVER_IP" -verify_return_error </dev/null >"$WORK/tls-test.log" 2>&1; then
            return 0
        fi
        sleep 1
    done
    tail -n 5 "$WORK/tls-test.log" >&2 || true
    return 1
}

install_frps() {
    PHASE='安装 frps'
    step '安装 frp 服务端'
    ensure_system_user frp
    install -d -o root -g frp -m 750 /etc/frp
    install -m 755 "$WORK/frp/bin/frps" /usr/local/bin/frps
    install -o root -g frp -m 640 "$WORK/frp/stage/frps.toml" /etc/frp/frps.toml
    install -o root -g frp -m 644 "$WORK/frp/pki/server.crt" /etc/frp/server.crt
    install -o root -g frp -m 640 "$WORK/frp/pki/server.key" /etc/frp/server.key
    install -o root -g frp -m 644 "$WORK/frp/pki/ca.crt" /etc/frp/ca.crt
    write_frps_unit > "$WORK/frps.service"
    install -m 644 "$WORK/frps.service" /etc/systemd/system/frps.service
    runuser -u frp -- /usr/local/bin/frps verify -c /etc/frp/frps.toml >/dev/null || die 'frps 配置未通过官方校验。'
    systemctl daemon-reload
    # restart：重新部署时让已在运行的 frps 加载新程序与新配置
    systemctl restart frps.service || die 'frps 启动失败，请查看 journalctl -u frps。'
    wait_tls "$FRPS_PORT" || die 'frps 本机 TLS 自检失败。'
    if (( FRP_WEB )); then wait_tls "$FRP_WEB_PORT" || die 'frp WebUI 本机 TLS 自检失败。'; fi
    systemctl enable frps.service >/dev/null 2>&1
    ok "frps 已运行：TCP $FRPS_PORT$( if (( FRP_WEB )); then printf '，WebUI TCP %s' "$FRP_WEB_PORT"; fi )"
}

keep_go_install() {
    if (( ! KEEP_GO )); then return 0; fi
    if [[ -e /usr/local/go ]]; then
        warn '/usr/local/go 已存在，未覆盖，本次编译用的 Go 不保留。'
        return 0
    fi
    mv "$WORK/goroot/go" /usr/local/go
    # 解压时目录按 umask 077 建为 0700，放开读取与进入权限，其它用户才能使用 Go
    chmod -R go=rX /usr/local/go
    printf 'export PATH="$PATH:/usr/local/go/bin"\n' > /etc/profile.d/go-path.sh
    chmod 644 /etc/profile.d/go-path.sh
    ok 'Go 已保留到 /usr/local/go（重新登录后生效）'
}

# ------------------------------------------------------------ 导出与报告 ----
# 每个组件部署完成后立即导出对应文件，并刷新部署摘要
export_dir() {
    if (( ! EXPORTED )); then
        project_dir_free "$PROJECT" || die "$EXPORT_ROOT 已被其它程序占用（不是本脚本的导出目录），未写入。"
        install -d -m 700 "$EXPORT_ROOT"
        printf '由 deploy.sh 创建的导出目录（含密钥）。\n' > "$EXPORT_ROOT/$EXPORT_MARK"
    fi
    EXPORTED=1
}

export_frp() {
    local r f out tmp
    local -a need=()
    out="$EXPORT_ROOT/$(client_zip_name)"; tmp="$EXPORT_ROOT/.$(client_zip_name).tmp"
    PHASE='导出 frp 客户端'
    export_dir
    for r in TARGET VISITOR; do
        for f in frpc.toml ca.crt run.bat uninstall.bat install-task.ps1 install.sh 使用说明.txt; do need+=("$r/$f"); done
    done
    rm -f -- "$tmp"
    py zip "$WORK/frp/stage/clients" "$tmp"
    py zip-check "$tmp" "${need[@]}"
    chmod 600 "$tmp"
    mv -f -- "$tmp" "$out"
    # 旧版本的客户端包名称；其中是旧密钥，删除以免误用
    rm -f -- "$EXPORT_ROOT/frp-clients-$PROJECT.zip"
    ok "已导出：$out"
}

export_acl() {
    PHASE='导出 Tailscale ACL'
    export_dir
    render_acl "$EXPORT_ROOT/tailscale-acl.json"
    chmod 600 "$EXPORT_ROOT/tailscale-acl.json"
    ok "已导出：$EXPORT_ROOT/tailscale-acl.json"
    if (( DONE_DERP )); then
        render_region "$EXPORT_ROOT/derp-region-$DERP_REGION_ID.txt"
        chmod 600 "$EXPORT_ROOT/derp-region-$DERP_REGION_ID.txt"
        ok "已导出：$EXPORT_ROOT/derp-region-$DERP_REGION_ID.txt"
    fi
}

svc_state() { systemctl is-active "$1" 2>/dev/null || true; }

write_summary_file() {
    local f="$EXPORT_ROOT/部署摘要.txt" n=1
    local -a pending=()
    export_dir
    if (( WANT_TS && ! DONE_TS )); then pending+=(Tailscale); fi
    if (( WANT_DERP && ! DONE_DERP )); then pending+=(DERP); fi
    if (( WANT_FRP && ! DONE_FRP )); then pending+=(frp); fi
    {
        printf '部署摘要（%s）\n' "$(date '+%Y-%m-%d %H:%M:%S')"
        printf '==================================================\n'
        printf '  项目名称     : %s\n' "$PROJECT"
        printf '  主机名       : %s\n' "$NEW_HOST"
        if [[ -n $SERVER_IP ]]; then printf '  公网 IPv4    : %s\n' "$SERVER_IP"; fi
        if (( DONE_FRP )); then
            printf '\n[frp %s] 服务状态：%s\n' "$FRP_VERSION" "$(svc_state frps.service)"
            printf '  服务端口     : %s:%s（TCP，TLS）\n' "$SERVER_IP" "$FRPS_PORT"
            if (( FRP_WEB )); then
                printf '  WebUI        : https://%s:%s；用户名：%s；密码：%s\n' "$SERVER_IP" "$FRP_WEB_PORT" "$FRP_WEB_USER" "$FRP_WEB_PASSWORD"
                printf '                 证书由私有 CA 签发，浏览器会提示不受信任；可导入客户端包中的 ca.crt。\n'
            fi
            printf '  端口映射     : TARGET 本机 TCP %s → VISITOR 本机 127.0.0.1:%s\n' "$FRP_TARGET_PORT" "$FRP_VISITOR_PORT"
            printf '  连接方式     : %s\n' "$(frp_mode_desc)"
            printf '  客户端包     : %s/%s（Windows / Linux）\n' "$EXPORT_ROOT" "$(client_zip_name)"
        fi
        if (( DONE_TS )); then
            printf '\n[Tailscale %s] 服务状态：%s\n' "$TS_INSTALLED_VER" "$(svc_state tailscaled.service)"
            printf '  tailnet 名称 : %s；Tailscale IP：%s；标签：%s\n' "$TS_HOSTNAME" "$TS_IP4" \
                "$( if (( TS_TAGGED )); then printf '%s' "$TS_TAG"; else printf '无（需在后台添加 %s）' "$TS_TAG"; fi )"
            printf '  直连端口     : UDP %s；Peer Relay：%s\n' "$TS_PORT" "$( if (( RELAY_ENABLE )); then printf 'UDP %s' "$RELAY_PORT"; else printf '未开启'; fi )"
            if [[ -f $EXPORT_ROOT/tailscale-acl.json ]]; then printf '  ACL 策略文件 : %s/tailscale-acl.json\n' "$EXPORT_ROOT"; fi
        fi
        if (( DONE_DERP )); then
            printf '\n[DERP] 服务状态：%s（运行身份：%s）\n' "$(svc_state derper.service)" "$DERP_USER"
            printf '  HTTPS        : %s:%s（TCP）；STUN：%s:%s（UDP）\n' "$SERVER_IP" "$DERP_PORT" "$SERVER_IP" "$STUN_PORT"
            if [[ $DERP_IPV6 != none ]]; then printf '  IPv6         : %s\n' "$DERP_IPV6"; fi
            printf '  RegionID     : %s；证书指纹：%s\n' "$DERP_REGION_ID" "$DERP_CERTNAME"
            printf '  区域片段     : %s/derp-region-%s.txt（多台 VPS 合并 derpMap 用）\n' "$EXPORT_ROOT" "$DERP_REGION_ID"
        fi
        if (( ${#UFW_OPENED[@]} )); then
            printf '\n  本机 UFW     : 已放行 %s' "${UFW_OPENED[0]}"
            if (( ${#UFW_OPENED[@]} > 1 )); then printf '、%s' "${UFW_OPENED[@]:1}"; fi
            printf '\n'
        fi
        if (( ${#pending[@]} )); then printf '\n尚未完成：%s\n' "${pending[*]}"; fi
        printf '\n'
        firewall_text
        printf '\n下一步：\n'
        printf '  %d. 在主机商防火墙 / 安全组按上表放行入站端口。\n' "$((n++))"
        printf '  %d. 用 scp / SFTP / WinSCP 下载 %s 中的文件。\n' "$((n++))" "$EXPORT_ROOT"
        if (( DONE_FRP )); then
            printf '  %d. frp：解压 %s，TARGET 目录放到被访问的电脑，VISITOR 目录放到访问的电脑：\n' "$((n++))" "$(client_zip_name)"
            printf '       Windows : 双击 run.bat（自动下载 frpc.exe，创建开机自启计划任务 %s / %s）\n' \
                "$(client_name TARGET)" "$(client_name VISITOR)"
            printf '       Linux   : sudo bash install.sh（自动下载 frpc，安装为服务 %s / %s）\n' \
                "$(client_name TARGET)" "$(client_name VISITOR)"
            printf '     详见各目录中的 使用说明.txt。\n'
        fi
        if (( DONE_TS && ! TS_TAGGED )); then
            printf '  %d. Tailscale：在 https://login.tailscale.com/admin/machines 为 %s 添加标签 %s，并选择 Disable key expiry。\n' "$((n++))" "$TS_HOSTNAME" "$TS_TAG"
        fi
        if [[ -f $EXPORT_ROOT/tailscale-acl.json ]] && (( DONE_TS )); then
            printf '  %d. Tailscale：打开 https://login.tailscale.com/admin/acls ，用 tailscale-acl.json 的内容整份替换并保存。\n' "$((n++))"
            if (( DONE_DERP )); then
                printf '     已有其它 VPS 的策略时，不整份替换，只把 derp-region-%s.txt 合并到 derpMap → Regions。\n' "$DERP_REGION_ID"
            fi
            if [[ -z $TS_OWNER ]]; then
                printf '     未能识别登录账号，tests 段为注释状态，按文件中的说明填写后启用。\n'
            fi
        fi
        if (( DONE_TS )); then
            printf '  %d. 在 tailnet 内其它设备上验证：\n' "$((n++))"
            if (( DONE_DERP )); then printf '       tailscale netcheck                   # 应列出 %s 及延迟\n' "$DERP_REGION_NAME"; fi
            printf '       tailscale ping %s\n' "$TS_HOSTNAME"
            if (( RELAY_ENABLE )); then printf '       tailscale status | grep peer-relay   # 经本机中继时可见\n'; fi
        fi
        printf '  %d. %s 含密钥，下载后删除：rm -rf %s\n' "$((n++))" "$EXPORT_ROOT" "$EXPORT_ROOT"
    } > "$f"
    chmod 600 "$f"
}

# ----------------------------------------------------------------- 自检 ----
self_test() {
    local r d a gh name
    set -Eeuo pipefail
    umask 077
    command -v python3 >/dev/null 2>&1 || die '自检需要 python3（3.11 及以上）。'
    command -v openssl >/dev/null 2>&1 || die '自检需要 openssl。'
    WORK=$(mktemp -d)
    trap on_exit EXIT
    trap 'fail_trap "$?" "$LINENO"' ERR
    make_helper
    python3 -c 'import sys, tomllib; sys.exit(0 if sys.version_info >= (3, 11) else 1)' || die '需要 Python 3.11 及以上。'
    PHASE='自检'
    SERVER_IP=203.0.113.10; ARCH=amd64; NEW_HOST=test-server; PROJECT=test-proj
    FRPS_PORT=7500; FRP_WEB=1; FRP_WEB_PORT=8000; FRP_WEB_USER=admin
    FRP_WEB_PASSWORD='p@ss "quoted" \ backslash'
    FRP_TARGET_PORT=3389; FRP_VISITOR_PORT=9969; FRP_MODE=fallback; FRP_TIMEOUT=10000
    FRP_PROTOCOL=quic; FRP_KEEP=1; FRP_STUN=''; FRP_CERT_DAYS=3650; FRP_VERSION=0.72.0
    FRP_TOKEN='token with "quotes" and \ backslash 1234567890'
    FRP_XTCP_KEY=$(openssl rand -hex 32); FRP_STCP_KEY=$(openssl rand -hex 32)
    FRP_DL=ghfast; GH_PREFIX='https://ghfast.top/'
    for a in "${CLIENT_ASSETS[@]}"; do CLIENT_SHA[${a%%.*}]=$(openssl rand -hex 32); done
    gh="https://github.com/fatedier/frp/releases/download/v$FRP_VERSION/"

    make_frp_pki "$WORK/frp/pki"
    if openssl verify -CAfile "$WORK/frp/pki/ca.crt" -verify_ip 203.0.113.11 "$WORK/frp/pki/server.crt" >/dev/null 2>&1; then
        die '自检异常：错误的 IP 通过了证书校验。'
    fi
    [[ ! -e $WORK/frp/pki/ca.key ]] || die '自检异常：CA 私钥没有被删除。'
    build_frp_files 0 "$WORK/frp/stage"
    for r in TARGET VISITOR; do
        d=$WORK/frp/stage/clients/$r
        cp "$WORK/frp/pki/ca.crt" "$d/ca.crt"
        for f in frpc.toml run.bat uninstall.bat install-task.ps1 install.sh 使用说明.txt ca.crt; do
            [[ -s $d/$f ]] || die "自检异常：缺少 $r/$f"
        done
        bash -n "$d/install.sh" || die "自检异常：$r/install.sh 语法错误。"
        name=$(client_name "$r")
        [[ $name == "frpc-test-proj-${r,,}" ]] || die "自检异常：$r 的计划任务 / 服务名称不正确。"
        grep -qF "\$LegacyName = \$TaskName + '-autostart'" "$d/install-task.ps1" || die "自检异常：$r/install-task.ps1 缺少旧任务清理。"
        grep -qF "\$TaskName = '$name'" "$d/install-task.ps1" || die "自检异常：$r/install-task.ps1 计划任务名称不正确。"
        grep -qF "\$TaskDesc = 'frpc $r：项目 test-proj（" "$d/install-task.ps1" || die "自检异常：$r/install-task.ps1 计划任务描述不正确。"
        grep -qF "\$Version  = '$FRP_VERSION'" "$d/install-task.ps1" || die "自检异常：$r/install-task.ps1 版本不正确。"
        grep -qF "'amd64' = '${CLIENT_SHA[windows_amd64]}'; 'arm64' = '${CLIENT_SHA[windows_arm64]}'" "$d/install-task.ps1" \
            || die "自检异常：$r/install-task.ps1 缺少 SHA256。"
        grep -qF "\$Bases    = @('${GH_PREFIX}${gh}', '$gh')" "$d/install-task.ps1" || die "自检异常：$r/install-task.ps1 下载地址不正确。"
        grep -qxF "SERVICE=$name" "$d/install.sh" || die "自检异常：$r/install.sh 服务名称不正确。"
        grep -qxF "BASES=(${GH_PREFIX}${gh} $gh)" "$d/install.sh" || die "自检异常：$r/install.sh 下载地址不正确。"
        grep -qF "amd64)  printf '%s' ${CLIENT_SHA[linux_amd64]} ;;" "$d/install.sh" || die "自检异常：$r/install.sh 缺少 SHA256。"
        grep -qF "计划任务「$name」" "$d/使用说明.txt" || die "自检异常：$r/使用说明.txt 未写入计划任务名称。"
        grep -qF "C:\\frpc\\test-proj-${r,,}" "$d/使用说明.txt" || die "自检异常：$r/使用说明.txt 中的 Windows 路径不正确。"
    done
    grep -qxF 'LOW_PORT=0' "$WORK/frp/stage/clients/VISITOR/install.sh" || die '自检异常：VISITOR 低端口标记不正确。'
    # 编码与换行：PowerShell 与说明文件为 UTF-8 BOM + CRLF；bat 为纯 ASCII + CRLF；install.sh 为 LF
    python3 - "$WORK/frp/stage" <<'PY_CHECK'
import pathlib, sys
root = pathlib.Path(sys.argv[1])
for role in ('TARGET', 'VISITOR'):
    d = root / 'clients' / role
    for name in ('install-task.ps1', '使用说明.txt'):
        if not (d / name).read_bytes().startswith(b'\xef\xbb\xbf'):
            sys.exit('自检异常：%s/%s 缺少 UTF-8 BOM' % (role, name))
    for name in ('install-task.ps1', 'run.bat', 'uninstall.bat', '使用说明.txt'):
        b = (d / name).read_bytes()
        if b.count(b'\n') != b.count(b'\r\n'):
            sys.exit('自检异常：%s/%s 不是 CRLF 换行' % (role, name))
    for name in ('run.bat', 'uninstall.bat'):
        (d / name).read_bytes().decode('ascii')
    if b'\r' in (d / 'install.sh').read_bytes():
        sys.exit('自检异常：%s/install.sh 含 CR' % role)
PY_CHECK
    py zip "$WORK/frp/stage/clients" "$WORK/clients.zip"
    py zip-check "$WORK/clients.zip" TARGET/install.sh VISITOR/install.sh TARGET/install-task.ps1 VISITOR/使用说明.txt
    python3 -c 'import sys, zipfile; z = zipfile.ZipFile(sys.argv[1]); sys.exit(0 if (z.getinfo("TARGET/install.sh").external_attr >> 16) & 0o111 else 1)' \
        "$WORK/clients.zip" || die '自检异常：ZIP 中的 install.sh 没有执行权限。'
    [[ $(client_zip_name) == frpc-test-proj.zip ]] || die '自检异常：客户端包文件名不正确。'

    # 下载地址：所选来源在前，GitHub 官方兜底
    FRP_DL=github; GH_PREFIX=''
    [[ $(frp_client_bases) == "$gh" ]] || die '自检异常：GitHub 下载地址不正确。'
    FRP_DL=nju
    [[ $(frp_client_bases) == "$FRP_NJU/v$FRP_VERSION/"$'\n'"$gh" ]] || die '自检异常：南京大学镜像下载地址不正确。'
    # 未取得官方 SHA256 时仍可生成（安装脚本提示手动放入 frpc）
    for a in "${CLIENT_ASSETS[@]}"; do CLIENT_SHA[${a%%.*}]=''; done
    build_frp_files 0 "$WORK/frp/nosha"
    grep -qF "'amd64' = ''" "$WORK/frp/nosha/clients/TARGET/install-task.ps1" || die '自检异常：缺少 SHA256 时的安装脚本不正确。'
    bash -n "$WORK/frp/nosha/clients/TARGET/install.sh" || die '自检异常：缺少 SHA256 时 install.sh 语法错误。'
    ! printf '%s\0' mode stcp project 'bad name' | py build-frp "$WORK/frp/bad" 2>/dev/null || die '自检异常：非法项目名称被接受。'

    # 项目名称与导出目录
    [[ $(label_clean 'My VPS_01!') == My-VPS-01 ]] || die '自检异常：项目名称清理不正确。'
    [[ $(label_clean '...') == server ]] || die '自检异常：空项目名称未使用默认值。'
    label_valid node-01 || die '自检异常：合法项目名称被拒绝。'
    ! label_valid 'bad;name' || die '自检异常：非法项目名称被接受。'
    ! label_valid '-bad' || die '自检异常：以连字符开头的项目名称被接受。'
    install -d "$WORK/root/mine" "$WORK/root/other"
    : > "$WORK/root/mine/$EXPORT_MARK"
    project_dir_free new "$WORK/root" || die '自检异常：不存在的导出目录被拒绝。'
    project_dir_free mine "$WORK/root" || die '自检异常：本脚本的导出目录被拒绝。'
    ! project_dir_free other "$WORK/root" || die '自检异常：其它程序的目录被当成导出目录。'

    # 两种连接方式：build-frp 内部按模式核对代理与访问者；另核对错配时会被拒绝
    FRP_STUN='stun.example.com:3478'
    for FRP_MODE in fallback stcp; do
        build_frp_files 0 "$WORK/frp/mode-$FRP_MODE"
    done
    FRP_MODE=fallback; FRP_STUN=''
    ! py frp-check "$WORK/frp/mode-fallback" stcp 2>/dev/null || die '自检异常：fallback 配置被当成 stcp 通过。'
    ! py frp-check "$WORK/frp/mode-stcp" fallback 2>/dev/null || die '自检异常：stcp 配置被当成 fallback 通过。'
    ! printf '%s\0' mode xtcp | py build-frp "$WORK/frp/mode-bad" 2>/dev/null || die '自检异常：未知连接方式被接受。'
    grep -q 'bindPort = 9969' "$WORK/frp/mode-stcp/clients/VISITOR/frpc.toml" || die '自检异常：stcp 访问端未监听本机端口。'
    grep -q '强制经 VPS 中转' "$WORK/frp/mode-stcp/clients/VISITOR/使用说明.txt" || die '自检异常：stcp 使用说明未写入连接方式。'

    DERP_CERT_DAYS=3650
    make_derp_cert "$WORK/derp/cert"
    [[ $DERP_CERTNAME == "sha256-raw:$(py cert-sha256 "$WORK/derp/cert/$SERVER_IP.crt")" ]] || die '自检异常：证书指纹不一致。'

    TS_HOSTNAME=test-server; TS_IP4=100.64.0.1; RELAY_ENABLE=1; WANT_DERP=1; DERP_OMIT=0
    DERP_REGION_ID=901; DERP_REGION_CODE=test; DERP_REGION_NAME='Test DERP'; DERP_PORT=8443; STUN_PORT=3478
    DERP_IPV6=2001:db8::10; TS_OWNER=owner@example.com
    render_acl "$WORK/acl.json"
    render_region "$WORK/derp-region-901.txt"
    grep -q '"owner@example.com:3389"' "$WORK/acl.json" || die '自检异常：ACL 缺少 tests。'
    RELAY_ENABLE=0; WANT_DERP=0; DERP_IPV6=none; TS_OWNER=''
    render_acl "$WORK/acl-min.json"
    grep -q '^	// "tests": \[' "$WORK/acl-min.json" || die '自检异常：未识别登录账号时 tests 应为注释。'
    py ipv6 2001:4860:4860::8888 || die '自检异常：公网 IPv6 校验失败。'
    ! py ipv6 fd00::1 || die '自检异常：内网 IPv6 被当成公网地址。'
    [[ $(printf '{"Self":{"Tags":["tag:relay"],"UserID":2},"User":{"1":{"LoginName":"owner@example.com"},"2":{"LoginName":"tagged-devices"}}}' \
        | py ts-self tag:relay) == $'1\nowner@example.com' ]] || die '自检异常：标签与登录账号识别不正确。'

    printf '127.0.0.1 localhost\n127.0.1.1 oldhost alias\n::1 localhost ip6-localhost\n10.0.0.2 keep-me # custom\n' > "$WORK/hosts.in"
    py hosts "$WORK/hosts.in" "$WORK/hosts.out" newhost
    grep -q $'^127.0.1.1\tnewhost oldhost alias$' "$WORK/hosts.out" || die '自检异常：hosts 处理结果不正确。'
    grep -q '10.0.0.2 keep-me # custom' "$WORK/hosts.out" || die '自检异常：hosts 丢失了自定义条目。'
    ! py ipv4 10.0.0.1 || die '自检异常：私有地址被当成公网地址。'
    ! py ipv4 100.64.0.1 || die '自检异常：CGNAT 地址被当成公网地址。'
    py ipv4 8.8.8.8 || die '自检异常：公网地址校验失败。'
    py hostname-valid 'node-01' || die '自检异常：合法主机名被拒绝。'
    ! py hostname-valid 'bad;name' || die '自检异常：非法主机名被接受。'
    py stun-valid 'stun.example.com:3478' || die '自检异常：STUN 地址校验失败。'
    ok '自检通过：frp 证书与两种连接方式的配置、Windows / Linux 客户端安装脚本、项目名称与导出目录、DERP 证书指纹、Tailscale ACL、hosts 与输入校验。'
    printf '自检不修改系统，不测试网络连通性。\n'
}

# ------------------------------------------------------------------ 主流程 ----
usage() {
    printf '用法：\n'
    printf '  bash deploy.sh               交互式部署 frp / Tailscale（Peer Relay、DERP）\n'
    printf '  bash deploy.sh --self-test   在临时目录生成配置并自检，不修改系统\n'
    printf '  bash deploy.sh --help        显示本帮助\n'
    printf '支持 Debian 12 / 13（amd64、arm64），需要 root 在交互式终端运行。\n'
    printf '离线包放在脚本同一目录即可识别，详见 README.md。\n'
}

main() {
    set -Eeuo pipefail
    umask 077
    preflight
    WORK=$(mktemp -d /root/.deploy-work.XXXXXXXX)
    trap on_exit EXIT
    trap 'fail_trap "$?" "$LINENO"' ERR
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP

    banner 'frp + Tailscale 一键部署'

    step '准备工作'
    note "系统：${OS_NAME:-Debian} / $ARCH"
    update_sources
    ensure_base_deps
    python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)' || die '需要 Python 3.11 及以上（Debian 12 / 13 自带）。'
    make_helper
    scan_offline

    PHASE='收集部署选项'
    collect_project
    collect_hostname
    collect_components
    if (( WANT_FRP || WANT_DERP )); then ensure_server_ip; fi
    if (( WANT_FRP )); then collect_frp; fi
    if (( WANT_TS )); then collect_tailscale; fi
    if (( WANT_DERP )); then collect_derp; fi

    show_summary
    if ! yesno '开始部署？' y; then
        note '已取消，未部署任何组件。'
        exit 0
    fi

    stage_all

    PHASE='安装系统组件'
    apply_hostname
    if (( WANT_TS )); then
        install_tailscale
        setup_ufw ts
        DONE_TS=1
        if (( ! WANT_DERP )); then export_acl; fi
        write_summary_file
    fi
    if (( WANT_DERP )); then
        install_derper
        setup_ufw derp
        DONE_DERP=1
        export_acl
        write_summary_file
    fi
    if (( WANT_FRP )); then
        install_frps
        setup_ufw frp
        DONE_FRP=1
        export_frp
        write_summary_file
    fi
    if (( WANT_DERP )); then keep_go_install; fi
    write_summary_file

    PHASE='完成'
    frame_open '部署完成' "$GREEN$BOLD"
    tail -n +3 "$EXPORT_ROOT/部署摘要.txt"
    frame_close "$GREEN$BOLD"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    case ${1-} in
        '') main ;;
        --self-test) self_test ;;
        -h|--help) usage ;;
        *) usage; exit 2 ;;
    esac
fi
