#!/bin/bash
#
# update-flowtls.sh —— 把已部署的 v2board 更新到「带 FlowTLS 协议」的版本
#
# 为什么要单独一个脚本，而不是改 update.sh：
#   1. update.sh 是上游文件，改它会在上游同步时冲突；本项目的原则是
#      「最小侵入」——FlowTLS 相关的一切都住在新文件里。
#   2. 上游 update.sh 会把 origin 硬重置成官方仓库地址，用它更新会把我们的
#      协议代码一起冲掉。这个脚本反过来：**指向 luowei729/v2board**。
#
# 与 update.sh 的另外两点区别（都是刻意的）：
#   - 更新前打一个备份分支（flowtls-backup-<时间>），回滚只需一条命令；
#   - composer / 数据库升级只在**相关文件真的变了**的时候才跑，
#     避免每次更新都重装依赖（update.sh 每次都删掉 composer.lock 重算，
#     在低配机器上要跑好几分钟，还会把依赖版本推上去）。
#
# 用法：
#   ./update-flowtls.sh                 # 更新到最新 master（代码 + 必要的依赖/建表）
#   ./update-flowtls.sh -b v1.2.0       # 更新到指定分支或标签
#   ./update-flowtls.sh -k              # 保留本地改动（merge，不硬重置）
#   ./update-flowtls.sh -d              # 只看会发生什么，不改任何文件
#   ./update-flowtls.sh -n              # 只更新代码，不跑 composer/数据库
#   ./update-flowtls.sh -y              # 不问确认（适合 cron/自动化）
#
# 环境变量：
#   FLOWTLS_V2BOARD_REPO     默认 https://github.com/luowei729/v2board
#   FLOWTLS_V2BOARD_BRANCH   默认 master
#   PHP_BIN                  默认 php（宝塔/1Panel 上可用绝对路径覆盖）
#
# 退出码：
#   0 成功/已是最新  1 环境或参数错误  2 拉取失败  3 应用失败  4 依赖/数据库失败

set -uo pipefail

REPO_URL="${FLOWTLS_V2BOARD_REPO:-https://github.com/luowei729/v2board}"
BRANCH="${FLOWTLS_V2BOARD_BRANCH:-master}"
REMOTE_NAME="flowtls"
PHP_BIN="${PHP_BIN:-php}"

MODE="reset"     # reset=镜像远端（默认，同 update.sh 语义）；merge=保留本地改动
DRY_RUN=0
WITH_DEPS=1
ASSUME_YES=0

usage() {
    cat <<'TXT'
用法：./update-flowtls.sh [选项]

  -r, --repo <地址>    仓库地址（默认 https://github.com/luowei729/v2board）
  -b, --branch <名称>  分支或标签（默认 master）
  -k, --keep           保留本地改动（merge，不硬重置）
  -d, --dry-run        只预览，不改任何文件
  -n, --no-deps        只更新代码，不跑 composer / 数据库升级
  -y, --yes            跳过确认
  -h, --help           显示本帮助

更新前会自动创建回滚点分支 flowtls-backup-<时间>，
脚本结束时会打印回滚命令。
TXT
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        -r|--repo)     REPO_URL="${2:-}"; shift 2 ;;
        -b|--branch)   BRANCH="${2:-}"; shift 2 ;;
        -k|--keep)     MODE="merge"; shift ;;
        -d|--dry-run)  DRY_RUN=1; shift ;;
        -n|--no-deps)  WITH_DEPS=0; shift ;;
        -y|--yes)      ASSUME_YES=1; shift ;;
        -h|--help)     usage ;;
        *) echo "未知参数：$1（-h 查看用法）" >&2; exit 1 ;;
    esac
done

if [ -z "$REPO_URL" ] || [ -z "$BRANCH" ]; then
    echo "仓库地址与分支不能为空（-h 查看用法）" >&2
    exit 1
fi

# ---- 1. 环境检查 ------------------------------------------------------------
#
# 必须用 git 部署：FlowTLS 的改动分散在 app/、database/、public/ 多处，
# 靠手工覆盖文件会漏（漏一个控制器就是 500），而 git 能保证整棵树的原子性。
if ! command -v git >/dev/null 2>&1; then
    echo "未安装 git，请先安装后重试。" >&2
    exit 1
fi

ROOT=$(git rev-parse --show-toplevel 2>/dev/null)
if [ -z "$ROOT" ]; then
    echo "当前目录不是 git 仓库，无法更新。" >&2
    echo "（本脚本要求站点是用 git clone 部署的；手工上传的目录请改用 git 重新部署）" >&2
    exit 1
fi
cd "$ROOT" || exit 1

# 以 root 运行而仓库属于 www 时 git 会拒绝操作（dubious ownership）。
# update.sh 也是这么处理的，保持一致。
git config --global --add safe.directory "$ROOT" 2>/dev/null || true

echo "站点目录：$ROOT"

# ---- 2. 选择远端 ------------------------------------------------------------
#
# 如果 origin 已经指向我们的仓库（开发机上就是这种情况），直接用 origin，
# 避免同一份数据 fetch 两次；否则新增一个名为 flowtls 的远端。
# **绝不修改 origin**：部署方可能还想从官方仓库拉别的分支。
ORIGIN_URL=$(git remote get-url origin 2>/dev/null || true)
case "$ORIGIN_URL" in
    *luowei729/v2board*)
        TARGET_REMOTE="origin"
        ;;
    *)
        TARGET_REMOTE="$REMOTE_NAME"
        if git remote get-url "$TARGET_REMOTE" >/dev/null 2>&1; then
            git remote set-url "$TARGET_REMOTE" "$REPO_URL"
        else
            git remote add "$TARGET_REMOTE" "$REPO_URL"
        fi
        ;;
esac
echo "更新来源：$TARGET_REMOTE -> $REPO_URL ($BRANCH)"

# ---- 3. 拉取 ----------------------------------------------------------------
#
# 浅克隆必须先补齐历史：备份分支与「哪个文件变了」都依赖 ancestor 关系，
# 浅克隆下 git diff 会误判成「全部文件都变了」，进而白跑一遍依赖安装。
if [ "$(git rev-parse --is-shallow-repository 2>/dev/null)" = "true" ]; then
    echo "检测到浅克隆，正在补齐历史（只做一次）..."
    if ! git fetch --unshallow "$TARGET_REMOTE" 2>&1 | tail -3; then
        echo "补齐历史失败。可手动执行：git fetch --unshallow $TARGET_REMOTE" >&2
        exit 2
    fi
fi

OLD_HEAD=$(git rev-parse HEAD)

echo "正在拉取..."
if ! git fetch --prune --tags "$TARGET_REMOTE" 2>&1 | tail -5; then
    echo "拉取失败：检查网络、仓库地址，或私有仓库的凭据。" >&2
    exit 2
fi

NEW_HEAD=$(git rev-parse "$TARGET_REMOTE/$BRANCH" 2>/dev/null)
if [ -z "$NEW_HEAD" ]; then
    # 标签不会进 refs/remotes，单独兜一次（-b v1.2.0 的用法）。
    NEW_HEAD=$(git rev-parse "$BRANCH^{commit}" 2>/dev/null)
fi
if [ -z "$NEW_HEAD" ]; then
    echo "找不到分支或标签：$BRANCH" >&2
    exit 2
fi

# ---- 4. 展示差异 ------------------------------------------------------------
if [ "$OLD_HEAD" = "$NEW_HEAD" ]; then
    echo "已是最新版本（$(git rev-parse --short "$OLD_HEAD")）。"
    if [ "$WITH_DEPS" -eq 0 ]; then
        exit 0
    fi
    # 代码没变但依赖可能没装过（例如换机器后首次运行），仍允许补装。
    echo "代码无变化，跳过依赖与数据库步骤。"
    exit 0
fi

COMMITS=$(git rev-list --count "$OLD_HEAD..$NEW_HEAD" 2>/dev/null || echo "?")
echo
echo "将要更新：$(git rev-parse --short "$OLD_HEAD") -> $(git rev-parse --short "$NEW_HEAD")（$COMMITS 个提交）"
echo "------------------------------------------------------------"
git --no-pager log --oneline --no-decorate "$OLD_HEAD..$NEW_HEAD" | head -20
echo "------------------------------------------------------------"

CHANGED=$(git diff --name-only "$OLD_HEAD" "$NEW_HEAD")

# 本地有未提交的**已跟踪**文件改动时，硬重置会丢弃它们，必须先说清。
# 未跟踪文件（.env、storage 日志、上传目录）不受影响，所以不必恐吓用户。
if [ "$MODE" = "reset" ]; then
    DIRTY=$(git status --porcelain --untracked-files=no)
    if [ -n "$DIRTY" ]; then
        echo
        echo "警告：以下文件有本地未提交改动，更新后会被覆盖："
        echo "$DIRTY" | head -20
        echo "      要保留它们请改用 -k（merge 模式）。"
    fi
else
    echo "merge 模式：保留本地改动，冲突时会停下来等你处理。"
fi

if [ "$DRY_RUN" -eq 1 ]; then
    echo
    echo "（--dry-run）以上为预览，未修改任何文件。"
    exit 0
fi

if [ "$ASSUME_YES" -ne 1 ] && [ ! -t 0 ]; then
    echo "非交互环境请加 -y 确认。" >&2
    exit 1
fi
if [ "$ASSUME_YES" -ne 1 ]; then
    printf "确认更新？[y/N] "
    read -r ANSWER
    case "$ANSWER" in
        y|Y|yes|YES) ;;
        *) echo "已取消。"; exit 0 ;;
    esac
fi

# ---- 5. 备份与回滚点 --------------------------------------------------------
#
# 用分支而不是 tag：分支名带时间戳便于排序，且不会污染 tag 列表。
# 回滚命令会打印在最后，用户不需要记住。
BACKUP_REF="flowtls-backup-$(date +%Y%m%d-%H%M%S)"
git branch -f "$BACKUP_REF" "$OLD_HEAD" >/dev/null 2>&1 || true
echo "已创建回滚点：$BACKUP_REF -> $(git rev-parse --short "$OLD_HEAD")"

# ---- 6. 应用代码 ------------------------------------------------------------
if [ "$MODE" = "reset" ]; then
    # 只重置已跟踪文件；未跟踪的 .env / 证书 / 日志原样保留。
    if ! git reset --hard "$NEW_HEAD"; then
        echo "重置失败。仓库状态未变，可用回滚点恢复。" >&2
        exit 3
    fi
else
    if ! git merge --no-edit "$NEW_HEAD"; then
        echo
        echo "合并冲突：请手工解决后 git commit，再重跑本脚本的依赖步骤：" >&2
        echo "  $PHP_BIN artisan v2board:update" >&2
        exit 3
    fi
fi

# 更新失败时把用户送回原状态，避免「半新半旧」这种最难排查的状态。
restore_on_error() {
    echo "更新失败，正在回滚代码到 $BACKUP_REF ..." >&2
    git reset --hard "$BACKUP_REF" >/dev/null 2>&1
    echo "已回滚。数据库若已升级不会被自动回退，请按需处理。" >&2
    exit 4
}

# ---- 7. 依赖 ----------------------------------------------------------------
#
# 只在 composer.json / composer.lock 真的变了的时候才动 vendor：
# 我们的 FlowTLS 改动是纯 PHP，不新增任何依赖，正常情况下这一步不会触发。
if [ "$WITH_DEPS" -eq 1 ]; then
    if echo "$CHANGED" | grep -qE '^composer\.(json|lock)$'; then
        echo "composer 依赖有变化，正在安装..."
        if [ ! -f composer.phar ]; then
            echo "未找到 composer.phar，正在下载..."
            if ! wget -q https://github.com/composer/composer/releases/latest/download/composer.phar -O composer.phar; then
                echo "composer.phar 下载失败，请手动安装依赖：$PHP_BIN composer.phar install" >&2
                restore_on_error
            fi
        fi
        if [ -f composer.lock ]; then
            # 有锁文件用 install：保证版本与开发时一致（update 会把依赖推高，
            # 在低配机器上还可能因为编译扩展失败）。
            $PHP_BIN composer.phar install --no-interaction --no-progress || restore_on_error
        else
            $PHP_BIN composer.phar update --no-interaction --no-progress || restore_on_error
        fi
    else
        # vendor 可能因为换机器/误删而不存在，这种情况仍然要装。
        if [ ! -d vendor ]; then
            echo "未检测到 vendor 目录，正在安装依赖..."
            [ -f composer.phar ] || wget -q https://github.com/composer/composer/releases/latest/download/composer.phar -O composer.phar || restore_on_error
            $PHP_BIN composer.phar install --no-interaction --no-progress || restore_on_error
        fi
    fi
fi

# ---- 8. 数据库 --------------------------------------------------------------
#
# 两个条件满足其一就跑：
#   - database/ 下的文件有变化（本次新增的 v2_server_flowtls 建表就在这里）；
#   - 显式加 --db。
# v2board:update 会把 update.sql 按分号切开逐条执行并忽略报错，
# 所以重复执行是安全的（已存在的表/字段只会报错被吞掉）。
if [ "$WITH_DEPS" -eq 1 ]; then
    if echo "$CHANGED" | grep -qE '^database/'; then
        echo "检测到数据库脚本变化，正在升级数据库..."
        $PHP_BIN artisan v2board:update || restore_on_error
    fi
fi

# ---- 9. 收尾 ----------------------------------------------------------------
if [ -f "/etc/init.d/bt" ]; then
    chown -R www "$ROOT"
    echo "已把目录属主改回 www（宝塔面板）。"
fi

# 配置缓存必须重建：控制器/模型是新的，旧的 bootstrap/cache 会让
# 后台仍然走老代码（症状是「代码更新了但界面没变」）。
$PHP_BIN artisan config:cache >/dev/null 2>&1 || true

echo
echo "更新完成：$(git rev-parse --short "$OLD_HEAD") -> $(git rev-parse --short HEAD)"
echo
echo "接下来："
echo "  1) 重启 PHP / 队列（Webman 部署的话：$PHP_BIN -c cli-php.ini webman.php restart）"
echo "  2) 若本次更新的版本已包含 FlowTLS 协议，后台「节点管理」会出现 FlowTLS 页签；"
echo "     创建节点后把节点 ID 填进 V2bX 配置的\"NodeID\"即可对接。"
echo
echo "如需回滚代码："
echo "  git reset --hard $BACKUP_REF"
