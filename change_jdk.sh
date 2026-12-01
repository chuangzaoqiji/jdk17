#!/usr/bin/env bash
# =============================================================================
# 用途：把 sxpservice 所在服务器的 JDK 切换到 17.0.21.1
#
# 执行身份：app 登录用户直接执行（无需 root）；脚本内 ~ 即当前用户家目录
#
# 处理范围：
#   1) 从内网下载 JDK 并解压到 /home/app/jdk-17.0.21.1
#      - 安装包已存在且完整时跳过下载；目标目录已存在时跳过解压
#      - 旧 JDK 目录一律保留，不删除
#   2) 修改 /home/app/sxpservice/bin/start.sh 中的 JAVA_HOME
#   3) 修改 ~/.bashrc 中的 JAVA_HOME，并确保 PATH 包含 $JAVA_HOME/bin
#      （只改 JAVA_HOME 不改 PATH 时，命令行 java -version 仍会命中旧 JDK）
#   4) 验证：新 JDK 自身版本、新登录 shell 的环境变量、运行中进程的 JDK
#      按约定脚本不重启服务，因此运行中进程在重启前仍是旧 JDK，属预期
#
# 幂等：可重复执行；仅当配置内容需要变化时才做带时间戳的备份
# 回滚：把 .bak.<时间戳> 备份文件拷回原文件，再 source / 重启即可
#
# 编写日期：2026-11-26
# =============================================================================
set -euo pipefail

# ------------------------------- 配置区 --------------------------------------
JDK_VERSION="17.0.21.1"
APP_ROOT="/home/app"
JDK_HOME="${APP_ROOT}/jdk-${JDK_VERSION}"
JDK_TAR_NAME="jdk-${JDK_VERSION}_linux-x64_bin.tar.gz"
JDK_TAR="${APP_ROOT}/${JDK_TAR_NAME}"
JDK_URL="https://github.com/chuangzaoqiji/jdk17/releases/download/v17.0.21/${JDK_TAR_NAME}"
START_SH="${APP_ROOT}/sxpservice/bin/start.sh"
BASHRC="${HOME}/.bashrc"
BASH_PROFILE="${HOME}/.bash_profile"
TIMESTAMP="$(date +%Y%m%d%H%M%S)"

# 记录本次执行产生的备份，供结束摘要与回滚提示使用
BACKUPS=()

# ------------------------------- 工具函数 ------------------------------------

# 统一日志格式，带时间戳便于和部署记录对齐
log() {
    printf '[%s] %s\n' "$(date '+%F %T')" "$*"
}

# 致命错误：打印原因后退出，避免半配置状态被误认为成功
die() {
    printf '[%s] [ERROR] %s\n' "$(date '+%F %T')" "$*" >&2
    exit 1
}

# 备份被修改的配置文件：带时间戳且保留原权限，回滚只需 cp 回去
backup_file() {
    local file="$1"
    local bak="${file}.bak.${TIMESTAMP}"
    cp -p "${file}" "${bak}" || die "备份失败：${file}"
    BACKUPS+=("${bak}")
    log "已备份 ${file} -> ${bak}"
}

# 定位 sxpservice 进程：优先按服务名匹配；匹配不到时退回当前用户的 java -jar 进程
# 用 sed -n '1p' 而非 head，避免多进程时 pgrep 收到 SIGPIPE 导致 pipefail 报错
find_service_pid() {
    local pid
    pid="$(pgrep -f '[s]xpservice' 2>/dev/null | sed -n '1p' || true)"
    if [ -z "${pid}" ]; then
        pid="$(pgrep -u "$(id -u)" -f '[j]ava .*\.jar' 2>/dev/null | sed -n '1p' || true)"
    fi
    printf '%s' "${pid}"
}

# ------------------------------- 各步骤实现 ----------------------------------

# 前置检查：路径与写权限不满足时立即失败，避免改到一半
precheck() {
    log "目标 JDK：${JDK_HOME}"
    [ -d "${APP_ROOT}" ] || die "目录不存在：${APP_ROOT}"
    [ -w "${APP_ROOT}" ] || die "当前用户对 ${APP_ROOT} 无写权限"
    [ -f "${START_SH}" ] || die "启动脚本不存在：${START_SH}"
    [ -w "${START_SH}" ] || die "当前用户对 ${START_SH} 无写权限，请用文件属主身份执行"
    # .bashrc 不存在时创建空文件，后续统一按"追加"逻辑处理
    [ -f "${BASHRC}" ] || touch "${BASHRC}"
}

# 下载安装包：已存在且 tar 校验通过则跳过；先写 .tmp 再 mv，避免半包被当成有效包
download_jdk() {
    if [ -f "${JDK_TAR}" ] && tar -tzf "${JDK_TAR}" >/dev/null 2>&1; then
        log "安装包已存在且完整，跳过下载：${JDK_TAR}"
        return 0
    fi

    log "开始下载：${JDK_URL}"
    if command -v curl >/dev/null 2>&1; then
        curl -fL --connect-timeout 10 --retry 2 --retry-delay 2 \
            -o "${JDK_TAR}.tmp" "${JDK_URL}" \
            || die "下载失败，请确认服务器可访问 172.16.132.241"
    elif command -v wget >/dev/null 2>&1; then
        wget --timeout=10 --tries=3 -O "${JDK_TAR}.tmp" "${JDK_URL}" \
            || die "下载失败，请确认服务器可访问 172.16.132.241"
    else
        die "系统未安装 curl 或 wget，无法下载"
    fi

    tar -tzf "${JDK_TAR}.tmp" >/dev/null 2>&1 \
        || { rm -f "${JDK_TAR}.tmp"; die "安装包校验失败（下载不完整或不是 tar.gz）"; }
    mv "${JDK_TAR}.tmp" "${JDK_TAR}"
    log "下载完成：${JDK_TAR}"
}

# 解压 JDK：以最终可执行的 bin/java 作为成功判据，而不是只看目录存在
install_jdk() {
    if [ -x "${JDK_HOME}/bin/java" ]; then
        log "目标 JDK 已就绪，跳过解压：${JDK_HOME}"
        return 0
    fi

    local top_dir
    top_dir="$(tar -tzf "${JDK_TAR}" | sed -n '1p' | cut -d/ -f1)"
    log "解压 ${JDK_TAR} 到 ${APP_ROOT}（包内顶层目录：${top_dir}）"
    tar -zxf "${JDK_TAR}" -C "${APP_ROOT}"

    if [ ! -x "${JDK_HOME}/bin/java" ]; then
        die "解压后未找到 ${JDK_HOME}/bin/java（包内顶层目录为 ${top_dir}），请确认安装包版本"
    fi
    log "JDK 解压完成：${JDK_HOME}"
}

# 修改 start.sh：存在 JAVA_HOME 行则原地替换（顺带去掉可能的行尾 CR）；
# 不存在则插入到 shebang 之后，保证后续命令读取时已定义
update_start_sh() {
    local target="${JDK_HOME}"

    if grep -Fxq "export JAVA_HOME=${target}" "${START_SH}" \
        || grep -Fxq "JAVA_HOME=${target}" "${START_SH}"; then
        log "start.sh 中 JAVA_HOME 已是 ${target}，跳过"
        return 0
    fi

    backup_file "${START_SH}"
    if grep -Eq '^[[:space:]]*(export[[:space:]]+)?JAVA_HOME=' "${START_SH}"; then
        # .* 会一并匹配行尾 \r，替换后该行恢复为纯 LF，避免 CRLF 环境下的脏值
        sed -i -E "s#^[[:space:]]*(export[[:space:]]+)?JAVA_HOME=.*#export JAVA_HOME=${target}#" "${START_SH}"
    elif sed -n '1p' "${START_SH}" | grep -q '^#!'; then
        sed -i "1a export JAVA_HOME=${target}" "${START_SH}"
    else
        sed -i "1i export JAVA_HOME=${target}" "${START_SH}"
    fi

    grep -Eq "^[[:space:]]*(export[[:space:]]+)?JAVA_HOME=${target}[[:space:]]*$" "${START_SH}" \
        || die "start.sh 更新后校验失败，请检查同目录下的 .bak.${TIMESTAMP} 备份"
    log "start.sh 已更新：export JAVA_HOME=${target}"
}

# 修改 ~/.bashrc：
#   - 已有 JAVA_HOME 行：替换为新 JDK
#   - 没有：追加 export JAVA_HOME
#   - PATH 中若不存在 $JAVA_HOME/bin，追加一行；否则 java -version 仍解析到旧版本
# 只在确有修改时备份一次，避免重复执行产生成堆备份
update_bashrc() {
    local target="${JDK_HOME}"
    local java_home_ok=0
    local path_ok=0

    if grep -Fxq "export JAVA_HOME=${target}" "${BASHRC}" \
        || grep -Fxq "JAVA_HOME=${target}" "${BASHRC}"; then
        java_home_ok=1
    fi
    if grep -q 'JAVA_HOME/bin' "${BASHRC}"; then
        path_ok=1
    fi

    if [ "${java_home_ok}" -eq 1 ] && [ "${path_ok}" -eq 1 ]; then
        log "~/.bashrc 已配置 JAVA_HOME 与 PATH，跳过"
        return 0
    fi

    backup_file "${BASHRC}"

    if [ "${java_home_ok}" -eq 0 ]; then
        if grep -Eq '^[[:space:]]*(export[[:space:]]+)?JAVA_HOME=' "${BASHRC}"; then
            sed -i -E "s#^[[:space:]]*(export[[:space:]]+)?JAVA_HOME=.*#export JAVA_HOME=${target}#" "${BASHRC}"
        else
            {
                printf '\n# %s 服务 JDK 切换到 %s（脚本自动追加）\n' "$(date '+%F')" "${JDK_VERSION}"
                printf 'export JAVA_HOME=%s\n' "${target}"
            } >>"${BASHRC}"
        fi
    fi

    if [ "${path_ok}" -eq 0 ]; then
        printf 'export PATH="$JAVA_HOME/bin:$PATH"\n' >>"${BASHRC}"
    fi

    log "~/.bashrc 已更新：JAVA_HOME=${target}"
}

# 登录 shell 读的是 ~/.bash_profile 而非 ~/.bashrc；
# 若 .bash_profile 存在却未加载 .bashrc，追加一行确保 JAVA_HOME 对登录会话生效
ensure_login_shell_loads_bashrc() {
    [ -f "${BASH_PROFILE}" ] || return 0

    if grep -Eq '(^|[[:space:]])(\.|source)[[:space:]]+[^#]*\.bashrc' "${BASH_PROFILE}"; then
        log ".bash_profile 已加载 ~/.bashrc，跳过"
        return 0
    fi

    backup_file "${BASH_PROFILE}"
    {
        printf '\n# %s 确保登录 shell 加载 ~/.bashrc（JAVA_HOME 生效）\n' "$(date '+%F')"
        printf '[ -f ~/.bashrc ] && . ~/.bashrc\n'
    } >>"${BASH_PROFILE}"
    log ".bash_profile 已追加加载 ~/.bashrc"
}

# 验证三件事：
#   1) 解压出的新 JDK 可用且版本正确
#   2) 新开的交互 shell（读取 ~/.bashrc 后）JAVA_HOME 与 java 命令指向新 JDK
#      （脚本进程内的 source 不会影响外部会话，必须用新 shell 验证）
#   3) 运行中进程的实际 java 二进制；服务未重启时应仍指向旧 JDK
verify() {
    echo
    log "==================== 验证 ===================="

    log "[1/3] 新 JDK 自身版本"
    "${JDK_HOME}/bin/java" -version 2>&1 | sed 's/^/    /'

    log "[2/3] 新交互 shell 中的环境变量（读取 ~/.bashrc 生效）"
    local env_out
    env_out="$(bash -ic 'echo "JAVA_HOME=${JAVA_HOME}"; java -version 2>&1 | sed -n "1p"' 2>/dev/null || true)"
    printf '%s\n' "${env_out}" | sed 's/^/    /'

    log "[3/3] 运行中 sxpservice 进程的实际 JDK"
    local pid exe
    pid="$(find_service_pid)"
    if [ -z "${pid}" ]; then
        echo "    未发现 sxpservice 运行进程（服务可能未启动）"
        return 0
    fi
    echo "    pid=${pid}"
    exe="$(readlink -f "/proc/${pid}/exe" 2>/dev/null || echo 'unknown')"
    echo "    exe=${exe}"
    "/proc/${pid}/exe" -version 2>&1 | sed -n '1p' | sed 's/^/    /'

    if printf '%s' "${exe}" | grep -q "jdk-${JDK_VERSION}"; then
        log "运行中进程已使用 ${JDK_VERSION}"
    else
        log "注意：服务尚未重启，运行时仍是旧 JDK；人工重启后才会切到 ${JDK_VERSION}"
    fi
}

# 结束摘要：列出备份、后续人工步骤与回滚方法
print_summary() {
    echo
    log "==================== 执行完成 ===================="
    echo "已完成："
    echo "  1. JDK 已就绪：${JDK_HOME}"
    echo "  2. ${START_SH} 的 JAVA_HOME 已指向新 JDK"
    echo "  3. ${BASHRC} 的 JAVA_HOME 已指向新 JDK，且 PATH 已包含 \$JAVA_HOME/bin"
    echo "  4. 旧 JDK 目录均未删除"
    echo
    echo "本次备份文件："
    if [ "${#BACKUPS[@]}" -gt 0 ]; then
        local b
        for b in "${BACKUPS[@]}"; do
            echo "    ${b}"
        done
    else
        echo "    （配置已是最新，本次未产生备份）"
    fi
    echo
    echo "后续人工步骤（按约定脚本不重启服务）："
    echo "  1. 刷新当前 shell：  source ~/.bashrc"
    echo "  2. 重启服务：        ${START_SH}   （或按现有部署流程）"
    echo "  3. 重启后验证：      pid=\$(pgrep -f sxpservice | sed -n '1p'); readlink -f /proc/\$pid/exe; /proc/\$pid/exe -version"
    echo
    echo "回滚方法："
    echo "  把上面对应的 .bak.<时间戳> 文件拷回原文件，再 source ~/.bashrc / 重启服务"
}

main() {
    log "开始切换 JDK：${JDK_HOME}"
    precheck
    download_jdk
    install_jdk
    update_start_sh
    update_bashrc
    ensure_login_shell_loads_bashrc
    verify
    print_summary
}

main "$@"
