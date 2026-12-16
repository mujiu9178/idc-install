#!/usr/bin/env bash
# Download only the launcher over HTTPS. The application stays in its private repo.
set -euo pipefail

fail() {
    printf '\n安装中止：%s\n' "$*" >&2
    exit 1
}

# APT waits for dpkg, but its lists and archives locks can still fail immediately.
run_apt() {
    local deadline=$((SECONDS + 600)) log rc
    log=$(mktemp)
    while :; do
        if LC_ALL=C apt-get -o Acquire::Retries=3 -o DPkg::Lock::Timeout=15 "$@" 2>&1 | tee "$log"; then
            rm -f "$log"
            return 0
        else
            rc=$?
        fi
        if ! grep -Eq '^E: (Could not get lock |Unable to acquire the dpkg .*lock|Unable to lock directory )' "$log"; then
            rm -f "$log"
            return "$rc"
        fi
        if (( SECONDS + 5 >= deadline )); then
            rm -f "$log"
            echo '等待软件包管理器超过 10 分钟。请等系统更新结束后重跑安装命令，不要删除锁文件。' >&2
            return "$rc"
        fi
        echo '系统正在更新或安装其他软件包，5 秒后自动重试。请勿删除锁文件。' >&2
        sleep 5
    done
}

dependencies() {
    if command -v git >/dev/null && command -v ssh >/dev/null && command -v ssh-keygen >/dev/null && command -v flock >/dev/null; then
        return
    fi
    if command -v apt-get >/dev/null; then
        export DEBIAN_FRONTEND=noninteractive
        run_apt update
        run_apt install -y --no-remove git openssh-client ca-certificates util-linux
    elif command -v dnf >/dev/null; then
        dnf install -y git openssh-clients ca-certificates util-linux
    else
        fail '请先安装 git、OpenSSH 客户端和 flock 后重试。'
    fi
}

check_target() {
    [[ ! -L "$dest" ]] || fail "$dest 是符号链接，请检查安装目录。"
    if [[ ! -e "$dest" ]]; then return; fi
    [[ -d "$dest" && -O "$dest" ]] || fail "$dest 必须是 root 所有的目录。"
    if [[ -z "$(ls -A "$dest")" ]]; then return; fi
    [[ -d "$dest/.git" && ! -L "$dest/.git" ]] || fail "$dest 已有其他文件，已保留原目录。"
    case "$(git -C "$dest" config --get remote.origin.url)" in
        "$repo"|"https://github.com/$project.git") ;;
        *) fail "$dest 的仓库来源不符，已保留原目录。" ;;
    esac
    [[ ! -e "$dest/.update-lock" ]] || fail '面板有其他部署任务，请待其结束后重试。'
    [[ "$(git -C "$dest" branch --show-current)" == main ]] || fail '原目录不在 main 分支，已停止。'
    git -C "$dest" diff --quiet HEAD -- || fail '检测到本地代码修改，请先保存修改。'
    if [[ -f "$dest/.env" ]] && grep -q '^MYSQL_ROOT_PASSWORD=' "$dest/.env" && grep -qx 'DB_HOST=db' "$dest/.env"; then
        fail "旧版使用内置数据库，请先迁移到 aaPanel。https://github.com/$project#readme"
    fi
}

authorize() {
    printf '\n请在浏览器打开 https://github.com/%s/settings/keys/new\n' "$project"
    printf 'Title 填本机的名称，Key 粘贴下面一整行公钥，保持 Allow write access 未勾选，然后点 Add key。\n\n%s\n\n' "$public_key"
    printf '添加完成后按回车继续，或稍后重新执行安装命令。\n'
    if ! ( : </dev/tty ) 2>/dev/null || ! IFS= read -r _ </dev/tty; then
        fail '未检测到交互终端。添加公钥后，请重新运行同一条命令。'
    fi
}

probe() {
    local endpoint
    for endpoint in '-o HostName=github.com -p 22' '-o HostName=ssh.github.com -p 443'; do
        transport="$ssh_base $endpoint"
        if git -c core.sshCommand="$transport" ls-remote --exit-code "$repo" refs/heads/main > /dev/null 2>"$work/error"; then
            return 0
        fi
        cat "$work/error" >&2
        if grep -Eqi 'Permission denied|Repository not found|access denied' "$work/error"; then
            return 1
        fi
        if [[ "$endpoint" == *' 22' ]]; then
            printf 'GitHub SSH 端口 22 连接失败，改试 ssh.github.com:443。\n' >&2
        fi
    done
    fail '连接 GitHub 失败，请检查 DNS、出站 SSH 和上方主机密钥校验信息。'
}

setup_ssh() {
    local fresh=0 public_key ssh_base
    [[ -d /root/.ssh ]] || install -d -m 0700 /root/.ssh
    [[ ! -L "$key" && ! -L "$hosts" ]] || fail '部署密钥或主机校验文件是符号链接。'
    if [[ ! -e "$key" ]]; then
        [[ ! -e "$key.pub" ]] || fail "仅发现 $key.pub，请先恢复对应的私钥。"
        ssh-keygen -q -t ed25519 -N '' -C idc-panel-deploy -f "$key"
        fresh=1
    fi
    chmod 600 "$key"
    public_key=$(ssh-keygen -y -P '' -f "$key") || fail "无法读取 $key，请检查私钥格式和口令。"
    # Pin GitHub's published Ed25519 host key for both SSH endpoints.
    # https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints
    printf '%s\n' 'github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl' > "$hosts"
    ssh_base="ssh -F /dev/null -i $key -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 -o HostKeyAlias=github.com -o UserKnownHostsFile=$hosts -o GlobalKnownHostsFile=/dev/null -o StrictHostKeyChecking=yes -o HostKeyAlgorithms=ssh-ed25519"
    if (( fresh )); then
        authorize
    elif probe; then
        return
    else
        printf '已有密钥尚未获得面板仓库的读取权限。\n' >&2
        authorize
    fi
    probe || fail 'GitHub 未授权该公钥，请核对仓库和公钥后重新运行。'
}

checkout_panel() {
    if [[ -d "$dest/.git" ]]; then
        git -C "$dest" -c core.sshCommand="$transport" fetch "$repo" refs/heads/main:refs/remotes/origin/main
        git -C "$dest" merge-base --is-ancestor HEAD FETCH_HEAD || fail '本地有独立提交，已停止自动升级。'
        git -C "$dest" merge --ff-only FETCH_HEAD
        git -C "$dest" remote set-url origin "$repo"
        git -C "$dest" config core.sshCommand "$transport"
    else
        git clone -c core.sshCommand="$transport" --branch main "$repo" "$work/panel"
        chmod 0700 "$work/panel"
        mv -T "$work/panel" "$dest"
    fi
}

main() {
    [[ "$(uname -s)" == Linux ]] || fail '请在 Linux 服务器的 SSH 终端执行。'
    [[ $EUID == 0 ]] || fail '请切换为 root 后再执行安装命令。'
    umask 022
    export LC_ALL=C GIT_TERMINAL_PROMPT=0
    unset GIT_SSH GIT_SSH_COMMAND GIT_DIR GIT_WORK_TREE
    project=mujiu9178/idc-panel
    repo="git@github.com:$project.git"
    dest=/opt/idc-panel
    key=/root/.ssh/idc-panel-deploy
    hosts=/root/.ssh/idc-panel-github
    step='检查安装环境'
    trap 'printf "\n%s失败（第 %s 行），请检查上面的错误并重新执行安装命令。\n" "$step" "$LINENO" >&2' ERR
    set -E
    printf '[1/4] %s\n' "$step"
    dependencies
    mkdir -p /opt
    exec 9>/run/idc-panel-bootstrap.lock
    flock -n 9 || fail '已有安装程序在运行。'
    check_target
    work=$(mktemp -d /opt/.idc-install.XXXXXXXX)
    trap 'rm -rf -- "$work"' EXIT
    step='验证 GitHub 只读部署密钥'
    printf '[2/4] %s\n' "$step"
    setup_ssh
    step='下载私有面板代码'
    printf '[3/4] %s\n' "$step"
    checkout_panel
    step='安装并启动面板'
    printf '[4/4] %s\n' "$step"
    bash "$dest/scripts/install.sh"
}

# Only start after Bash has received the complete function definitions.
main "$@" </dev/null
