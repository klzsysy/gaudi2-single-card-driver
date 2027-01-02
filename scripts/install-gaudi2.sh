#!/bin/bash
# ==============================================================================
#  Intel Gaudi2 (HL-225) 一键部署脚本 —— Gaudi 1.24.2 (Ubuntu 22.04/24.04)
# ==============================================================================
#
#  适用:HL-225 / HL-225H / HL-225C(OAM 模组 + OAM→PCIe 转接卡)
#        非 Intel 认证平台(如 Haswell-EP 等老平台)
#
#  本脚本封装的完整方案(社区原始方案包含 5 项修复):
#    ① 驱动补丁:server_type = HL_SERVER_GAUDI2_HLS2
#    ② 驱动补丁:忽略 bad SerDes type 0xFFFF
#    ③ 驱动补丁:固件 link_mask=0 时不清零 ports_mask(否则无 RDMA)
#    ④ 内核参数 iommu=pt  ★ 核心:修复 1.24.1 的 host-resident 页表 bug
#    ⑤ 模块参数 nic_ports_ext_mask=0 + habanalabs_cn skip_phy_init=1
#       (保留 24 口内部掩码满足 SCAL/HCL, 跳过片上 RoCE PHY 初始化以降空载功耗)
#
#  历史验证:Ubuntu 24.04 + Gaudi 1.24.1 的 matmul / relu / fwd+bwd
#  当前版本以安装后的验证结果为准; --skip-pytorch 不做计算验证
#
#  用法:
#    sudo ./install-gaudi2.sh                  # 完整安装
#    sudo ./install-gaudi2.sh --skip-pytorch   # 安装驱动/运行库,不安装或修改 PyTorch
#    sudo ./install-gaudi2.sh --verify-only    # 只做验证,不改动系统
#    sudo ./install-gaudi2.sh --check-iommu    # 只检查/配置 iommu=pt
#    sudo ./install-gaudi2.sh --help
#
#  回滚:见 Gaudi2-1.24.1-完整解决方案.md §7
# ==============================================================================

set -o pipefail

# ---------------------------- 配置区 ------------------------------------------
GAUDI_VER="1.24.2"
GAUDI_REV="481"
PT_VER="2.13.0"
PKGS="habanalabs-dkms habanalabs-firmware habanalabs-firmware-odm habanalabs-firmware-tools habanalabs-graph habanalabs-qual habanalabs-thunk habanalabs-rdma-core"
WORKDIR="/opt/gaudi-install"
LOG="${WORKDIR}/install-$(date +%Y%m%d-%H%M%S).log"

# ---------------------------- 参数解析 ----------------------------------------
SKIP_PYTORCH=0
VERIFY_ONLY=0
CHECK_IOMMU_ONLY=0
for a in "$@"; do
    case "$a" in
        --skip-pytorch) SKIP_PYTORCH=1 ;;
        --verify-only)  VERIFY_ONLY=1 ;;
        --check-iommu)  CHECK_IOMMU_ONLY=1 ;;
        -h|--help)
            sed -n '2,/^set -o pipefail/p' "$0" | sed '$d; s/^# \{0,1\}//'
            exit 0 ;;
        *) echo "未知参数: $a  (用 --help 查看用法)"; exit 1 ;;
    esac
done

# ---------------------------- 工具函数 ----------------------------------------
R='\033[0;31m'; G='\033[0;32m'; Y='\033[1;33m'; B='\033[0;36m'; N='\033[0m'
ok()   { echo -e "  ${G}✅${N} $*"; }
bad()  { echo -e "  ${R}❌${N} $*"; }
warn() { echo -e "  ${Y}⚠️ ${N} $*"; }
info() { echo -e "  ${B}ℹ️ ${N} $*"; }
hdr()  { echo; echo -e "${B}──────────────────────────────────────────────────────────────${N}"; \
         echo -e "${B}  $*${N}"; \
         echo -e "${B}──────────────────────────────────────────────────────────────${N}"; }
die()  { bad "$*"; echo; echo "  日志: $LOG"; exit 1; }

unload_driver() {
    local m
    for m in habanalabs_ib habanalabs_en habanalabs_cn habanalabs habanalabs_compat; do
        if [ -d "/sys/module/$m" ]; then
            $SUDO rmmod "$m" || die "无法卸载 $m; 请检查设备是否仍被进程使用"
        fi
    done
}

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd) || exit 1
# shellcheck source=scripts/lib/gaudi-dkms.sh
. "$SCRIPT_DIR/lib/gaudi-dkms.sh" || die "无法读取 DKMS 辅助脚本"

SUDO=""
[ "$(id -u)" != "0" ] && SUDO="sudo"

# ---------------------------- 启动 --------------------------------------------
if [ "$VERIFY_ONLY" = 0 ] && [ "$CHECK_IOMMU_ONLY" = 0 ]; then
    $SUDO mkdir -p "$WORKDIR" 2>/dev/null
    $SUDO chmod 777 "$WORKDIR" 2>/dev/null
    exec > >(tee -a "$LOG") 2>&1
fi

cat <<'BANNER'
╔══════════════════════════════════════════════════════════════════════════════╗
║   Intel Gaudi2 (HL-225) 一键部署 —— Ubuntu 22.04 / 24.04                  ║
║   适用于 OAM 模组 + OAM→PCIe 转接卡,非 Intel 认证平台                        ║
╚══════════════════════════════════════════════════════════════════════════════╝
BANNER
echo "  开始时间: $(date)"
echo "  日志文件: $LOG"
echo "  目标版本: ${GAUDI_VER}-${GAUDI_REV}"
echo

# ==============================================================================
# 阶段 0:环境预检
# ==============================================================================
hdr "阶段 0/10 · 环境预检"

# --- OS ---
if [ -r /etc/os-release ]; then
    . /etc/os-release
    info "系统: $PRETTY_NAME  (内核 $(uname -r))"
    case "$VERSION_ID" in
        24.04) DIST=noble; PT_OS=ubuntu2404; EXPECTED_PY=3.12 ;;
        22.04) DIST=jammy; PT_OS=ubuntu2204; EXPECTED_PY=3.10 ;;
        *)     die "只支持 Ubuntu 22.04/24.04, 当前系统: $PRETTY_NAME" ;;
    esac
fi
[ "${ID:-}" = ubuntu ] && [ -n "${DIST:-}" ] || die "无法识别受支持的 Ubuntu 系统"
PT_TGZ_URL="https://repositories.intel.com/gaudisw/gaudi-pt-modules/${GAUDI_VER}/${GAUDI_REV}/pytorch/${PT_OS}/pytorch_modules-v${PT_VER}_${GAUDI_VER}_${GAUDI_REV}.tgz"
ok "发行版 $DIST; Gaudi ${GAUDI_VER}-${GAUDI_REV}"

# --- root ---
if [ "$(id -u)" != "0" ]; then
    warn "未以 root 运行,将处处使用 sudo"
fi

# --- Gaudi 卡是否在 PCIe 上 ---
DEVS=$(lspci -Dnn 2>/dev/null | grep -i '1da3:' || true)
if [ -z "$DEVS" ]; then
    bad "PCIe 上找不到 Gaudi 卡 [1da3:xxxx]"
    cat <<'EOF'

  请按以下顺序排查(详见 Gaudi2-硬件安装与LED诊断.md):

    1. ★ 检查 OAM 卡的固定螺丝是否拧紧  ← 最常见的原因!
    2. 看 PCB 上的两个 LED:
         · 横着的 LED = 检测电源   (黄色 → 检查 48V/54V 辅助供电)
         · 竖着的 LED = 检测识别   (黄色 → 没安装到位)
    3. 换 CPU 直连的 x16 槽(单路机器上挂 CPU2 的槽是死的)
    4. 确认 Bios 里该槽位未被禁用

EOF
    exit 1
fi
ok "找到 Gaudi 卡:"
echo "$DEVS" | sed 's/^/       /'

# --- 卡的 PCI 地址 ---
BDF=$(echo "$DEVS" | head -1 | awk '{print $1}')
info "主设备地址: $BDF"

# --- PCIe 链路宽度 ---
LNK=$(lspci -vv -s "$BDF" 2>/dev/null | grep -oP 'LnkSta:.*' | head -1)
LNKW=$(echo "$LNK" | grep -oP 'Width x\K[0-9]+' | head -1)
if [ -n "$LNKW" ]; then
    if [ "$LNKW" = "0" ]; then
        bad "PCIe 链路宽度 x0 —— 卡没有被正常链路!"
        echo "       → 先拧紧 OAM 卡螺丝,再看竖着的 LED(黄色=没装到位)"
        exit 1
    else
        ok "PCIe 链路: $(echo "$LNK" | sed 's/LnkSta: //')"
        [ "$LNKW" -lt 8 ] && warn "链路宽度偏窄(x$LNKW),性能会受影响"
    fi
else
    warn "读不到 LnkSta(可能需要 root)"
fi

# --- 现有版本 ---
CUR_DKMS=$(dpkg-query -W -f='${Version} ${db:Status-Status}\n' habanalabs-dkms 2>/dev/null \
    | awk '$2 == "installed" {print $1}')
if [ -n "$CUR_DKMS" ]; then
    info "当前已装 habanalabs-dkms: $CUR_DKMS"
    if [ "$CUR_DKMS" = "${GAUDI_VER}-${GAUDI_REV}" ]; then
        ok "已经是目标版本 ${GAUDI_VER}-${GAUDI_REV}(脚本会幂等处理)"
    fi
else
    info "当前未安装 habanalabs-dkms"
fi

# 只有所有目标包都已安装为目标版本时才跳过卸载/重装；不完整或混合版本继续修复。
GAUDI_PKGS_MATCH=1
for p in $PKGS; do
    PKG_STATE=$(dpkg-query -W -f='${Version}|${db:Status-Status}' "$p" 2>/dev/null || true)
    if [ "$PKG_STATE" != "${GAUDI_VER}-${GAUDI_REV}|installed" ]; then
        GAUDI_PKGS_MATCH=0
        break
    fi
done
if [ "$GAUDI_PKGS_MATCH" = 1 ]; then
    ok "全部 Gaudi 软件包已是目标版本 ${GAUDI_VER}-${GAUDI_REV}"
else
    info "Gaudi 软件包版本不齐，将按目标版本安装/修复"
fi

# --- 磁盘空间 ---
AVAIL_MB=$(df -m /usr/src 2>/dev/null | awk 'NR==2{print $4}')
if [ -n "$AVAIL_MB" ]; then
    if [ "$AVAIL_MB" -lt 3000 ]; then
        warn "磁盘仅剩 ${AVAIL_MB}MB,建议至少 3GB(编译 + 下载)"
    else
        ok "磁盘剩余 $((AVAIL_MB/1024))GB"
    fi
fi

# --- 编译工具 ---
MISS=""
for t in gcc make dkms dpkg-deb curl gpg strings python3; do
    command -v "$t" >/dev/null 2>&1 || MISS="$MISS $t"
done
[ -n "$MISS" ] && die "缺少工具:$MISS  (安装:sudo apt install -y$MISS)"
ok "编译工具就绪 (gcc / make / dkms / curl)"

# --- Python ---
PY="python${EXPECTED_PY}"
command -v $PY >/dev/null 2>&1 || PY=python3
PYV=$($PY -c 'import sys;print("%d.%d"%sys.version_info[:2])' 2>/dev/null)
info "Python: $PYV ($PY)"
case "$PYV" in
    3.12) ok "Python 3.12 —— 与官方 cp312 轮子匹配" ;;
    3.10|3.11) ok "Python $PYV —— 官方也提供对应轮子" ;;
    *) warn "Python $PYV —— 官方轮子是 cp312/cp310/cp311,可能不匹配" ;;
esac
if [ "$SKIP_PYTORCH" = 0 ] && [ "$VERIFY_ONLY" = 0 ] && [ "$PYV" != "$EXPECTED_PY" ]; then
    die "$DIST 的 PyTorch 包需要 Python $EXPECTED_PY; 当前为 $PYV"
fi

# ==============================================================================
# 阶段 1:IOMMU 配置(★ 核心修复)
# ==============================================================================
hdr "阶段 1/10 · IOMMU 配置(★ 必须 iommu=pt)"

IOMMU_GROUP=$(basename "$(readlink -f /sys/bus/pci/devices/$BDF/iommu_group 2>/dev/null)" 2>/dev/null)
[ -n "$IOMMU_GROUP" ] && info "Gaudi 卡在 IOMMU 组 $IOMMU_GROUP"

CMDLINE=$(cat /proc/cmdline)
HAS_PT=0
echo "$CMDLINE" | grep -qw 'iommu=pt' && HAS_PT=1

if [ "$HAS_PT" = "1" ]; then
    ok "内核已带 iommu=pt"
    if [ -n "$IOMMU_GROUP" ]; then
        DOM=$(cat "/sys/kernel/iommu_groups/$IOMMU_GROUP/type" 2>/dev/null)
        if [ "$DOM" = "identity" ]; then
            ok "IOMMU 域类型 = identity  ★ 核心修复已生效"
        else
            warn "IOMMU 域类型 = $DOM(期望 identity)"
            die "IOMMU 域必须为 identity; 请先检查启动配置并重启"
        fi
    fi
else
    bad "内核启动参数缺少 iommu=pt"
    cat <<'EOF'

  ┌────────────────────────────────────────────────────────────────────────┐
  │  ⚠️  iommu=pt 是本方案的【核心修复】,不加的话:                          │
  │                                                                        │
  │     Gaudi 1.24.1 驱动会启用 host-resident PMMU 页表                    │
  │     → 在 IOMMU Translated 域下把 DMA 地址当物理地址用                  │
  │     → CPU 把 PTE 写到错误内存 → 踩坏页表 → 【内核 panic】              │
  │                                                                        │
  │  (1.18.0 没有这个机制所以不崩;1.24.1 必崩,已复现 7 次)                 │
  └────────────────────────────────────────────────────────────────────────┘

EOF
    if [ "$VERIFY_ONLY" = 1 ] || [ "$CHECK_IOMMU_ONLY" = 1 ]; then
        die "缺少 iommu=pt —— 验证失败"
    fi

    read -r -p "  是否现在自动添加 iommu=pt 到 GRUB?(需要重启) [y/N] " ans
    if [ "$ans" = "y" ] || [ "$ans" = "Y" ]; then
        GRUB=/etc/default/grub
        BK="/root/grub.backup-$(date +%Y%m%d-%H%M%S)"
        $SUDO cp "$GRUB" "$BK"
        ok "已备份原 GRUB 配置 → $BK"
        if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' "$GRUB"; then
            CUR=$($SUDO grep '^GRUB_CMDLINE_LINUX_DEFAULT=' "$GRUB" | sed 's/.*="\(.*\)"/\1/')
            NEW=$(echo "$CUR iommu=pt" | sed 's/^ *//;s/  */ /')
            $SUDO sed -i "s|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=\"$NEW\"|" "$GRUB"
        else
            echo "GRUB_CMDLINE_LINUX_DEFAULT=\"iommu=pt\"" | $SUDO tee -a "$GRUB" >/dev/null
        fi
        $SUDO grep '^GRUB_CMDLINE_LINUX_DEFAULT=' "$GRUB" | sed 's/^/       /'
        $SUDO update-grub 2>&1 | tail -3 | sed 's/^/       /'
        ok "GRUB 已更新(含 iommu=pt)"
        echo
        warn "════════ 需要重启才能生效 ════════"
        echo "       重启后请再次运行本脚本继续安装:"
        echo "         sudo $0"
        echo
        read -r -p "  现在就重启? [y/N] " rb
        if [ "$rb" = "y" ] || [ "$rb" = "Y" ]; then
            info "同步磁盘后重启..."
            sync
            $SUDO systemctl reboot
        else
            info "已跳过重启。记得稍后手动重启再跑本脚本。"
        fi
        exit 0
    else
        die "用户取消。请手动在 /etc/default/grub 添加 iommu=pt 后 reboot"
    fi
fi

if [ "$CHECK_IOMMU_ONLY" = 1 ]; then
    echo; ok "IOMMU 检查完成"; exit 0
fi

# 检查所有可启动内核；厂商 postinst 默认只为 uname -r 构建驱动。
KVER=$(uname -r)
DVER="${GAUDI_VER}-${GAUDI_REV}"
KERNEL_LIST=$(gaudi_kernel_targets "$KVER" /boot) || die "无法枚举目标内核"
mapfile -t GAUDI_KERNELS <<< "$KERNEL_LIST"
info "目标内核: ${GAUDI_KERNELS[*]}"
if [ "$VERIFY_ONLY" = 0 ]; then
    gaudi_check_kernel_headers /lib/modules "${GAUDI_KERNELS[@]}" \
        || die "请补齐所有目标内核的 headers 后重试；尚未卸载或重装驱动"
fi

# ==============================================================================
# 阶段 2:安装 Gaudi 1.24.1 软件栈
# ==============================================================================
hdr "阶段 2/10 · 安装 Gaudi ${GAUDI_VER} 软件栈"

if [ "$VERIFY_ONLY" = 1 ]; then
    info "--verify-only:跳过安装"
elif [ "$GAUDI_PKGS_MATCH" = 1 ]; then
    ok "所有 Gaudi 软件包已是 ${GAUDI_VER}-${GAUDI_REV}，跳过 apt 卸载和重装"
else
    # --- 备份配置及已打补丁的源码,供失败时恢复 ---
    BACKUP="$WORKDIR/backup-$(date +%Y%m%d-%H%M%S)"
    $SUDO mkdir -p "$BACKUP" || die "创建备份目录失败"
    for d in /usr/src/habanalabs-*; do
        [ ! -d "$d" ] || $SUDO cp -a "$d" "$BACKUP/" || die "备份源码失败"
    done
    for f in /etc/apt/sources.list.d/habanalabs_synapseai.list \
             /etc/apt/keyrings/habanalabs.gpg /etc/modprobe.d/habanalabs-options.conf \
             /etc/modules-load.d/habanalabs.conf /etc/profile.d/habanalabs.sh; do
        [ ! -f "$f" ] || $SUDO cp --parents "$f" "$BACKUP/" || die "备份 $f 失败"
    done
    dpkg-query -W 'habanalabs*' 2>/dev/null | $SUDO tee "$BACKUP/packages.txt" >/dev/null
    apt-mark showhold | $SUDO tee "$BACKUP/holds.txt" >/dev/null
    ok "备份: $BACKUP"

    # --- 按当前系统选择源,修正已有的跨发行版源 ---
    LIST=/etc/apt/sources.list.d/habanalabs_synapseai.list
    KEYTMP=$(mktemp -d) || die "无法创建密钥临时目录"
    curl -fSL --retry 3 --connect-timeout 15 --max-time 120 \
        https://repositories.intel.com/gaudisw/gaudi-general/keyPairs/primary/public -o "$KEYTMP/key.asc" \
        || die "下载官方仓库签名密钥失败"
    gpg --batch --yes --dearmor -o "$KEYTMP/key.gpg" "$KEYTMP/key.asc" \
        || die "无效的仓库签名密钥"
    $SUDO install -d -m 755 /etc/apt/keyrings
    $SUDO install -m 644 "$KEYTMP/key.gpg" /etc/apt/keyrings/habanalabs.gpg \
        || die "安装仓库密钥失败"
    rm -rf "$KEYTMP"
    echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/habanalabs.gpg] https://repositories.intel.com/gaudisw/debian $DIST main" \
        | $SUDO tee "$LIST" >/dev/null || die "写入软件源失败"
    ok "apt 源已就绪: $($SUDO cat $LIST | grep -v '^#' | head -1)"

    # --- 代理提示 ---
    if [ -n "${http_proxy:-}${https_proxy:-}" ]; then
        info "检测到代理环境变量"
    fi
    info "提示: 官方软件源位于 repositories.intel.com/gaudisw (CloudFront/S3，目录页不可直接访问)。"
    info "      如果下载超时,请确认 apt 全局代理已正确配置(见文档 §3.1)"

    # 先确认所有目标包可用并完成下载,再卸载旧版本。
    info "apt-get update ..."
    $SUDO apt-get -o APT::Update::Error-Mode=any update || die "apt update 失败"

    SPEC=""
    for p in $PKGS; do
        apt-cache show "$p=${GAUDI_VER}-${GAUDI_REV}" >/dev/null 2>&1 \
            || die "$DIST 源缺少 $p=${GAUDI_VER}-${GAUDI_REV}"
        SPEC="$SPEC $p=${GAUDI_VER}-${GAUDI_REV}"
    done
    $SUDO apt-get install --download-only --reinstall -y --allow-downgrades \
        --allow-change-held-packages $SPEC || die "预下载失败; 尚未卸载旧驱动"

    info "卸载已加载的旧驱动..."
    unload_driver
    $SUDO apt-mark unhold $PKGS >/dev/null || die "解除软件包锁定失败"
    INSTALLED=$(dpkg-query -W -f='${binary:Package} ${db:Status-Status}\n' $PKGS 2>/dev/null \
        | awk '$2 == "installed" {print $1}' | tr '\n' ' ')
    if [ -n "$INSTALLED" ]; then
        info "卸载已有版本: $INSTALLED"
        $SUDO env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get remove -y --purge $INSTALLED \
            || die "旧软件卸载失败; 备份位于 $BACKUP"
    fi

    info "安装:$SPEC"
    if ! $SUDO env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l \
        apt-get install --reinstall -y --allow-downgrades $SPEC; then
        die "安装失败。常见原因:
       1. apt 代理未生效或网络超时
       2. repositories.intel.com/gaudisw 不可达
       可尝试用 apt-get install --print-uris 获取精确 .deb URL 手动下载(目录页直接访问会返回 403)"
    fi

    NEWVER=$(dpkg -l 2>/dev/null | awk '/^ii +habanalabs-dkms/{print $3}' | head -1)
    [ "$NEWVER" = "${GAUDI_VER}-${GAUDI_REV}" ] && ok "已安装 habanalabs-dkms $NEWVER" \
        || warn "安装后版本为 $NEWVER(期望 ${GAUDI_VER}-${GAUDI_REV})"
fi

# --- 定位源码目录 ---
SRC=""
for d in "/usr/src/habanalabs-${GAUDI_VER}-${GAUDI_REV}"; do
    [ -d "$d/drivers" ] || continue
    case "$d" in *.bak|*ORIG*) continue;; esac
    SRC="$d"
done
[ -z "$SRC" ] && die "找不到 habanalabs 源码目录 /usr/src/habanalabs-*/drivers"
ok "源码目录: $SRC"

CN="$SRC/drivers/accel/habanalabs/gaudi2/gaudi2_cn.c"
G2="$SRC/drivers/accel/habanalabs/gaudi2/gaudi2.c"
[ -f "$CN" ] || die "找不到 $CN"

# ==============================================================================
# 阶段 3:应用 3 处驱动补丁
# ==============================================================================
hdr "阶段 3/10 · 应用驱动补丁(① SerDes ② server_type ③ ports_mask)"

if [ "$VERIFY_ONLY" = 1 ]; then
    info "--verify-only:跳过打补丁"
else
    $SUDO python3 - "$CN" <<'PYEOF'
import sys, os, shutil
CN = sys.argv[1]
TAB = "\t"
bak = CN + ".ORIG"
if not os.path.exists(bak):
    shutil.copy2(CN, bak); print("  [备份] " + bak)
with open(CN, "rb") as f:
    t = f.read().decode("utf-8", errors="surrogateescape")
orig = t

P12_OLD = ("\tdefault:\n"
           "\t\thdev->asic_prop.server_type = HL_SERVER_TYPE_UNKNOWN;\n"
           "\n"
           "\t\t/* SW-169172: For HLS3 setup don't fail device init on invalid serdes_type. */\n"
           "\t\tif (get_from_fw && hdev->gaudi2_setup_type != GAUDI2_SETUP_TYPE_HLS3) {\n"
           "\t\t\thl_err(hdev, \"bad SerDes type %d\\n\", serdes_type);\n"
           "\t\t\treturn -EFAULT;\n"
           "\t\t}\n")
P12_NEW = ("\tdefault:\n"
           "\t\thdev->asic_prop.server_type = HL_SERVER_GAUDI2_HLS2; /*PATCHED*/\n"
           "\n"
           "\t\t/* SW-169172: For HLS3 setup don't fail device init on invalid serdes_type. */\n"
           "\t\tif (get_from_fw && hdev->gaudi2_setup_type != GAUDI2_SETUP_TYPE_HLS3) {\n"
           "\t\t\thl_err(hdev, \"bad SerDes type %d\\n\", serdes_type);\n"
           "\t\t\tdev_warn(hdev->dev, \"PATCHED-ignore-bad-serdes\");\n"
           "\t\t}\n")
P3_OLD = ("\t\t} else {\n"
          "\t\t\thdev->cn.ports_mask &= cn_cpucp_info->link_mask[0];\n"
          "\t\t\thdev->cn.ports_ext_mask &= cn_cpucp_info->link_ext_mask[0];\n"
          "\t\t\thdev->cn.auto_neg_mask &= cn_cpucp_info->auto_neg_mask[0];\n"
          "\t\t}\n")
P3_NEW = ("\t\t} else {\n"
          "\t\t\tif (cn_cpucp_info->link_mask[0]) {\n"
          "\t\t\t\thdev->cn.ports_mask &= cn_cpucp_info->link_mask[0];\n"
          "\t\t\t\thdev->cn.ports_ext_mask &= cn_cpucp_info->link_ext_mask[0];\n"
          "\t\t\t\thdev->cn.auto_neg_mask &= cn_cpucp_info->auto_neg_mask[0];\n"
          "\t\t\t} else {\n"
          "\t\t\t\tdev_warn(hdev->dev,\n"
          "\t\t\t\t\t\"PATCHED: FW link_mask=0, keeping ports_mask=0x%llx\",\n"
          "\t\t\t\t\t(unsigned long long)hdev->cn.ports_mask);\n"
          "\t\t\t}\n"
          "\t\t}\n")

# ①②
if "/*PATCHED*/" in t:
    print("  补丁 ①② 已存在,跳过")
elif t.count(P12_OLD) == 1:
    t = t.replace(P12_OLD, P12_NEW, 1); print("  补丁 ①② ✅ 已应用")
else:
    sys.exit("补丁 ①② 未找到匹配,拒绝继续: count=%d" % t.count(P12_OLD))
# ③
if "PATCHED: FW link_mask=0" in t:
    print("  补丁 ③  已存在,跳过")
else:
    idx = t.rfind(P3_OLD)
    if idx >= 0:
        t = t[:idx] + P3_NEW + t[idx+len(P3_OLD):]; print("  补丁 ③  ✅ 已应用")
    else:
        sys.exit("补丁 ③ 未找到匹配,拒绝继续")

if t != orig:
    with open(CN, "wb") as f:
        f.write(t.encode("utf-8", errors="surrogateescape"))
    print("  [写入] 文件已更新")

# 校验
with open(CN, "rb") as f:
    c = f.read().decode("utf-8", errors="surrogateescape")
print("  --- 校验 ---")
print("    PATCHED 标记        : %d (期望 3)" % c.count("PATCHED"))
print("    server_type 已修正  : %s" % ("是" if "HL_SERVER_GAUDI2_HLS2" in c else "否"))
print("    bad SerDes 不再return: %s" % ("是" if "return -EFAULT" not in c else "否"))
a,b = c.count("{"), c.count("}")
print("    { } 配平            : %s (%d/%d)" % ("OK" if a==b else "✗", a, b))
if a != b or c.count("PATCHED") != 3:
    sys.exit("补丁校验失败")
PYEOF
    [ "$?" = 0 ] || die "源码补丁失败; 没有加载未经验证的新驱动"
    ok "补丁处理完成"
fi

GAUDI_SOURCE_PATCHED=0
if grep -qF '/*PATCHED*/' "$CN" \
    && grep -qF 'PATCHED-ignore-bad-serdes' "$CN" \
    && grep -qF 'PATCHED: FW link_mask=0' "$CN"; then
    GAUDI_SOURCE_PATCHED=1
fi

# ==============================================================================
# 阶段 4:DKMS 编译 + 安装  ⚠️ 必须先 build 再 install
# ==============================================================================
hdr "阶段 4/10 · DKMS 编译(★ 必须 build --force,否则产生 0 字节模块)"

GAUDI_REUSE_DRIVER=0

# 只有活动模块、磁盘模块和源码都含目标补丁且设备健康时，才复用当前驱动。
if [ "$VERIFY_ONLY" = 0 ] && [ "$GAUDI_PKGS_MATCH" = 1 ] \
    && [ "$GAUDI_SOURCE_PATCHED" = 1 ]; then
    CURRENT_KO=$(modinfo -k "$KVER" -n habanalabs 2>/dev/null || true)
    CURRENT_KO_SRC=$(modinfo -k "$KVER" -F srcversion habanalabs 2>/dev/null || true)
    ACTIVE_SRC=$(cat /sys/module/habanalabs/srcversion 2>/dev/null || true)
    ACTIVE_STATE=$(cat /sys/class/accel/accel0/device/status 2>/dev/null || true)
    ACTIVE_PARAM=$(cat /sys/module/habanalabs/parameters/nic_ports_ext_mask 2>/dev/null || true)
    ACTIVE_SKIP_PHY=$(cat /sys/module/habanalabs_cn/parameters/skip_phy_init 2>/dev/null || true)
    CURRENT_RDMA=$(ls /sys/class/infiniband/ 2>/dev/null | head -1)
    CURRENT_AUX=$(ls /sys/bus/auxiliary/devices/ 2>/dev/null | grep -c habana || true)
    CURRENT_MARKERS=0
    if [ -f "$CURRENT_KO" ]; then
        CURRENT_MARKERS=$(module_strings "$CURRENT_KO" 2>/dev/null | grep -c 'PATCHED' || true)
    fi

    if [ -d /sys/module/habanalabs ] \
        && [ -n "$CURRENT_KO_SRC" ] \
        && [ "$ACTIVE_SRC" = "$CURRENT_KO_SRC" ] \
        && [ "$ACTIVE_STATE" = Operational ] \
        && [ "$ACTIVE_PARAM" = 0 ] \
        && [ "$ACTIVE_SKIP_PHY" = Y ] \
        && [ -n "$CURRENT_RDMA" ] \
        && [ "$CURRENT_AUX" -ge 3 ] \
        && [ "$CURRENT_MARKERS" -ge 2 ] \
        && gaudi_kernel_driver_ready "$KVER" "$DVER"; then
        GAUDI_REUSE_DRIVER=1
        ok "当前目标版本驱动、补丁、模块参数和设备状态均正常，将复用已加载模块"
    fi
fi

# 活动驱动健康只决定是否重载，不能跳过其它内核的磁盘驱动检查。
gaudi_ensure_kernel_drivers "$DVER" "$VERIFY_ONLY" "${GAUDI_KERNELS[@]}" \
    || die "目标内核驱动尚未全部就绪，请修复上述错误后再重启"

# ==============================================================================
# 阶段 5:模块参数 + 开机自动加载
# ==============================================================================
hdr "阶段 5/10 · 模块参数与开机自动加载"

if [ "$VERIFY_ONLY" = 0 ]; then
    # --- 模块参数 ---
    OPT=/etc/modprobe.d/habanalabs-options.conf
    printf '%s\n' \
        "options habanalabs nic_ports_ext_mask=0" \
        "options habanalabs_cn skip_phy_init=1" \
        | $SUDO tee "$OPT" >/dev/null
    ok "模块参数: $OPT"
    sed 's/^/       /' "$OPT"
    info "  nic_ports_ext_mask=0 → 所有端口算 scale-up,让 SCAL 建起集群"
    info "  habanalabs_cn skip_phy_init=1 → 跳过片上 RoCE PHY 初始化(降低空载功耗; 禁用原生片上 RoCE 互联)"
    warn "  不要加 card_type=0!(会把所有端口标成外部,抹掉 scale-up)"

    # --- 移除任何黑名单 ---
    for f in /etc/modprobe.d/blacklist-habana*.conf; do
        [ -f "$f" ] && { $SUDO mv "$f" "$f.disabled"; warn "发现黑名单 $f,已改名停用"; }
    done

    # --- 开机自动加载 ---
    ML=/etc/modules-load.d/habanalabs.conf
    printf '# Habana Gaudi 驱动加载顺序(aux 先,主模块后)\nhabanalabs_compat\nhabanalabs_cn\nhabanalabs_en\nhabanalabs_ib\nhabanalabs\n' \
        | $SUDO tee "$ML" >/dev/null
    ok "已配置开机自动加载: $ML"
    # 包安装期间生成的 initramfs 可能包含尚未打补丁的模块。
    gaudi_update_kernel_initramfs "${GAUDI_KERNELS[@]}" || die "更新目标内核 initramfs 失败"
    ok "已同步所有目标内核的补丁模块及参数到 initramfs"
fi

# --- 加载驱动 ---
hdr "阶段 6/10 · 加载驱动"

# 安全网(运行时)
if [ "$VERIFY_ONLY" = 0 ]; then
$SUDO bash -c '
  echo 1  > /proc/sys/kernel/nmi_watchdog
  echo 1  > /proc/sys/kernel/hardlockup_panic 2>/dev/null || true
  echo 1  > /proc/sys/kernel/softlockup_panic 2>/dev/null || true
  echo 1  > /proc/sys/kernel/panic_on_oops
  echo 1  > /proc/sys/kernel/hung_task_panic 2>/dev/null || true
  echo 30 > /proc/sys/kernel/hung_task_timeout_secs 2>/dev/null || true
  echo 20 > /proc/sys/kernel/panic
' 2>/dev/null
ok "安全网已就绪(panic 后 20 秒自动重启)"
fi

if [ "$VERIFY_ONLY" = 0 ]; then
    if [ "$GAUDI_REUSE_DRIVER" = 1 ]; then
        ok "跳过驱动卸载和重载，保持当前健康模块运行"
    else
        unload_driver
        for m in habanalabs_compat habanalabs_cn habanalabs_en habanalabs_ib habanalabs; do
            info "加载 $m ..."
            $SUDO modprobe "$m" || die "加载 $m 失败; 请检查 dmesg"
        done
        if [ "${ACTIVE_SKIP_PHY:-}" = N ]; then
            warn "此前驱动已唤醒过片上 NIC PHY(PHY_IDDQ); 建议冷重启一次以获得完整空载节能效果"
        fi
    fi
fi

if [ -d /sys/module/habanalabs ]; then
    ok "主驱动已加载"
else
    bad "主驱动未加载!"
    echo "      排查: dmesg | tail -30"
    exit 1
fi

# --- 设备节点 ---
RDMA=$(ls /sys/class/infiniband/ 2>/dev/null | tr '\n' ' ')
AUX=$(ls /sys/bus/auxiliary/devices/ 2>/dev/null | grep -c habana)
[ -n "$RDMA" ] && ok "RDMA 设备: $RDMA" || warn "无 RDMA 设备(hbl_0 缺失)"
[ "$AUX" -ge 3 ] && ok "aux 设备: $AUX 个" || warn "aux 设备只有 $AUX 个(期望 3)"

if command -v hl-smi >/dev/null 2>&1; then
    echo
    hl-smi || die "hl-smi 失败; 请检查用户态软件包及设备状态"
else
    die "缺少 hl-smi"
fi

# ==============================================================================
# 阶段 7:可选 PyTorch 环境 (与系统及用户现有 Python 环境隔离)
# ==============================================================================
hdr "阶段 7/10 · 安装 PyTorch ${PT_VER} + habana ${GAUDI_VER}.${GAUDI_REV}"

if [ "$VERIFY_ONLY" = 1 ] || [ "$SKIP_PYTORCH" = 1 ]; then
    info "跳过 PyTorch 安装"
else
    PYD="$WORKDIR/pt-${GAUDI_VER}-${GAUDI_REV}-${PT_OS}"
    $SUDO mkdir -p "$PYD"

    # --- 下载 ---
    TGZ="$PYD/pt.tgz"
    if [ ! -s "$TGZ" ]; then
        info "下载 PyTorch 模块包..."
        info "  $PT_TGZ_URL"
        if ! $SUDO curl -fSL --retry 3 -o "$TGZ" "$PT_TGZ_URL"; then
            bad "下载失败。若需代理: export https_proxy=http://<proxy>:<port>"
            die "无法下载 PyTorch 模块包"
        fi
    fi
    ok "模块包就绪: $(du -h $TGZ | cut -f1)"

    # --- 解压 ---
    [ -f "$PYD/install.sh" ] || $SUDO tar -xzf "$TGZ" -C "$PYD"
    [ -f "$PYD/install.sh" ] || die "解压失败"
    ok "已解压"

    VENV="$WORKDIR/venv-${GAUDI_VER}-${GAUDI_REV}-${PT_OS}"
    $SUDO "$PY" -m venv "$VENV" || die "创建虚拟环境失败; 请安装 python${EXPECTED_PY}-venv"
    PY="$VENV/bin/python"
    PYTAG="cp${PYV//./}"
    WHEELS=()
    for w in "$PYD"/*.whl; do
        case "$w" in
            *-"$PYTAG"-"$PYTAG"-*.whl|*-py3-none-any.whl|*-py2.py3-none-any.whl) WHEELS+=("$w") ;;
        esac
    done
    TORCH_WHEELS=("$PYD"/torch-*-"$PYTAG"-"$PYTAG"-*.whl)
    [ "${#TORCH_WHEELS[@]}" = 1 ] && [ -f "${TORCH_WHEELS[0]}" ] \
        || die "模块包中没有唯一匹配 $PYTAG 的 torch 轮子"
    $SUDO "$PY" -m pip install --disable-pip-version-check "${WHEELS[@]}" \
        -r "$PYD/requirements-pytorch.txt" "habana-pyhlml==${GAUDI_VER}.${GAUDI_REV}" \
        || die "Gaudi 虚拟环境安装失败"
    $SUDO "$PY" -c 'import torch, habana_frameworks.torch; print(torch.__version__)' \
        || die "Gaudi PyTorch 导入失败"
    ok "PyTorch 环境: $VENV"
fi

# ==============================================================================
# 阶段 8:环境变量 + 日志目录
# ==============================================================================
hdr "阶段 8/10 · 运行环境配置"

# 官方 profile.d(由 habanalabs-graph 提供)
if [ -f /etc/profile.d/habanalabs.sh ]; then
    ok "已存在 /etc/profile.d/habanalabs.sh"
else
    warn "缺少 /etc/profile.d/habanalabs.sh(应由 habanalabs-graph 提供)"
fi
grep -qs GC_KERNEL_PATH /etc/profile.d/habanalabs.sh 2>/dev/null \
    && ok "GC_KERNEL_PATH 已配置(图编译必需)" \
    || warn "GC_KERNEL_PATH 未配置 → 图编译会失败(status 26)"

if [ "$VERIFY_ONLY" = 0 ]; then
$SUDO mkdir -p /var/log/habana_logs && $SUDO chmod 777 /var/log/habana_logs
ok "日志目录 /var/log/habana_logs 就绪"

# 便捷运行包装
$SUDO tee /usr/local/bin/hpu-run >/dev/null <<'EOS'
#!/bin/bash
# 在正确的 Gaudi 环境下运行命令
# 用法: hpu-run python3 your_script.py
exec bash -lc '
  source /etc/profile.d/habanalabs.sh 2>/dev/null
  export LD_PRELOAD=/lib/x86_64-linux-gnu/libtcmalloc.so.4
  "$@"
' -- "$@"
EOS
$SUDO chmod +x /usr/local/bin/hpu-run
ok "已安装便捷命令 /usr/local/bin/hpu-run"
fi

# ==============================================================================
# 阶段 9:持久化与防护
# ==============================================================================
hdr "阶段 9/10 · 持久化与防护"

if [ "$VERIFY_ONLY" = 0 ]; then
    # --- panic 自动重启(持久) ---
    $SUDO tee /etc/sysctl.d/99-panic-reboot.conf >/dev/null <<'EOS'
# Gaudi 排查/运行期间的安全网:内核 panic 后 20 秒自动重启
# 否则机器会永久卡死,需要物理断电
kernel.panic = 20
kernel.panic_on_oops = 1
EOS
    ok "已配置 panic 自动重启: /etc/sysctl.d/99-panic-reboot.conf"

    # --- 锁定包版本(防 apt 升级覆盖补丁) ---
    $SUDO apt-mark hold $PKGS >/dev/null 2>&1
    ok "已 apt-mark hold 以下包(防升级覆盖补丁):"
    echo "       $(apt-mark showhold | grep habanalabs | tr '\n' ' ')"
fi

# --- 健康检查工具 ---
if [ "$VERIFY_ONLY" = 0 ]; then
$SUDO tee /usr/local/bin/gaudi-check >/dev/null <<'EOS'
#!/bin/bash
# Gaudi2 健康检查 —— 关键项一眼看全
echo "=============================================="
echo "  Gaudi2 HL-225 健康检查 (驱动 $(modinfo -F version habanalabs))"
echo "=============================================="
echo
echo "--- 1. 内核启动参数 ---"
if grep -q 'iommu=pt' /proc/cmdline; then echo "  ✅ iommu=pt 已生效"
else echo "  ❌ iommu=pt 缺失!(panic 会复发)"; fi
echo "     $(cut -c1-88 /proc/cmdline)"

echo
echo "--- 2. IOMMU 域类型(必须 identity) ---"
for d in /sys/bus/pci/devices/*/; do
    if lspci -nn -s "$(basename $d)" 2>/dev/null | grep -q 1da3:; then
        B=$(basename "$d")
        G=$(basename "$(readlink -f $d/iommu_group 2>/dev/null)" 2>/dev/null)
        T=$(cat /sys/kernel/iommu_groups/$G/type 2>/dev/null)
        echo "  设备 $B  组 $G  域: $T"
        [ "$T" = identity ] && echo "  ✅ identity" || echo "  ❌ 必须是 identity!"
    fi
done

echo
echo "--- 3. 驱动模块 ---"
lsmod | grep -E '^habanalabs' | awk '{printf "  %-22s %s\n",$1,$3}' || echo "  ⚠ 未加载"
echo "  nic_ports_ext_mask = $(cat /sys/module/habanalabs/parameters/nic_ports_ext_mask 2>/dev/null || echo N/A)"
echo "  skip_phy_init      = $(cat /sys/module/habanalabs_cn/parameters/skip_phy_init 2>/dev/null || echo N/A)"

echo
echo "--- 4. 设备节点 ---"
echo "  RDMA : $(ls /sys/class/infiniband/ 2>/dev/null | tr '\n' ' ')"
echo "  aux  : $(ls /sys/bus/auxiliary/devices/ 2>/dev/null | grep habana | tr '\n' ' ')"
echo "  节点 : $(ls /dev/accel/ 2>/dev/null | tr '\n' ' ')"

echo
echo "--- 5. panic 保护 ---"
echo "  kernel.panic  = $(cat /proc/sys/kernel/panic)   (0=不自动重启)"

echo
echo "--- 6. hl-smi ---"
hl-smi 2>&1 | sed -n '1,9p'

echo
echo "=============================================="
echo "  判定:第 1、2 项都是 ✅ 才算正常"
echo "=============================================="
EOS
$SUDO chmod +x /usr/local/bin/gaudi-check
ok "已安装健康检查 /usr/local/bin/gaudi-check"
fi

# ==============================================================================
# 阶段 10:端到端验证
# ==============================================================================
hdr "阶段 10/10 · 端到端验证"

# 不依赖 Python 的驱动与运行库检查, --skip-pytorch 也必须执行。
STATE=$(cat /sys/class/accel/accel0/device/status 2>/dev/null)
[ "$(cat /sys/class/accel/accel0/device/parent_device 2>/dev/null)" = "$BDF" ] \
    || die "accel0 与目标 PCI 设备不一致"
[ "$STATE" = Operational ] || die "Gaudi 设备状态异常: $STATE"
ok "设备状态: $STATE"
LIVE_SRC=$(cat /sys/module/habanalabs/srcversion 2>/dev/null)
[ -n "$LIVE_SRC" ] && [ "$LIVE_SRC" = "$(modinfo -F srcversion habanalabs)" ] \
    || die "运行中的驱动与磁盘模块不一致"
[ "$(cat /sys/module/habanalabs/parameters/nic_ports_ext_mask 2>/dev/null)" = 0 ] \
    || die "模块参数 nic_ports_ext_mask 不是 0"
[ "$(cat /sys/module/habanalabs_cn/parameters/skip_phy_init 2>/dev/null)" = Y ] \
    || die "模块参数 habanalabs_cn.skip_phy_init 未生效 (期望 Y)"
ok "模块参数: nic_ports_ext_mask=0, habanalabs_cn.skip_phy_init=Y"
[ -n "$RDMA" ] && [ "$AUX" -ge 3 ] || die "RDMA/aux 设备不完整"
for p in $PKGS; do
    PV=$(dpkg-query -W -f='${Version}' "$p" 2>/dev/null)
    [ "$PV" = "${GAUDI_VER}-${GAUDI_REV}" ] || die "$p 版本不一致: $PV"
done
ok "所有 Gaudi 软件包版本一致: ${GAUDI_VER}-${GAUDI_REV}"
for lib in /usr/lib/habanalabs/libSynapse.so /usr/lib/habanalabs/libhlml.so; do
    [ -f "$lib" ] || die "缺少运行库 $lib"
    LINK_REPORT=$(ldd "$lib" 2>&1) || die "$lib 链接检查失败: $LINK_REPORT"
    if printf '%s\n' "$LINK_REPORT" | grep -q 'not found'; then
        die "$lib 存在缺失依赖: $LINK_REPORT"
    fi
done
ok "Synapse/HLML 运行库链接正常"

if [ "$SKIP_PYTORCH" = 1 ]; then
    info "--skip-pytorch: 未安装或修改 PyTorch,跳过 HPU 计算测试"
    ok "驱动/固件/运行库验证通过; HPU 计算尚未验证"
    RC=0
else
TESTF=$(mktemp /tmp/gaudi-hputest.XXXXXX.py) || die "创建测试文件失败"
cat > "$TESTF" <<'EOS'
import torch, time, sys
import habana_frameworks.torch.hpu as hthpu
print("  torch      :", torch.__version__)
print("  HPU 可用   :", hthpu.is_available())
if not hthpu.is_available():
    print("  ❌ HPU 不可用"); sys.exit(1)
print("  HPU 数量   :", hthpu.device_count())
print("  设备名     :", hthpu.get_device_name(0))
d = "hpu"
t0 = time.time()
a = torch.randn(4096, 4096).to(d); b = torch.randn(4096, 4096).to(d)
print("  matmul     : sum=%.2f  (%.1fs)" % ((a @ b).sum().item(), time.time()-t0), flush=True)
x = torch.randn(2048, 2048).to(d)
print("  relu       : sum=%.2f" % torch.relu(x).sum().item())
m = torch.nn.Sequential(torch.nn.Linear(1024,2048), torch.nn.ReLU(),
                        torch.nn.Linear(2048,10)).to(d)
opt = torch.optim.SGD(m.parameters(), lr=0.01)
inp = torch.randn(64,1024).to(d); tgt = torch.randint(0,10,(64,)).to(d)
loss = torch.nn.functional.cross_entropy(m(inp), tgt)
loss.backward(); opt.step()
print("  fwd+bwd    : loss=%.6f" % loss.item())
try:
    f, t = torch.hpu.mem_get_info()
    print("  显存       : %.1f GB / %.1f GB" % ((t-f)/1e9, t/1e9))
except Exception: pass
print("  RESULT: HPU WORKS")
EOS

if [ -r /etc/profile.d/habanalabs.sh ] && command -v $PY >/dev/null 2>&1; then
    OUT=$($SUDO bash -lc "
        source /etc/profile.d/habanalabs.sh
        export LD_PRELOAD=/lib/x86_64-linux-gnu/libtcmalloc.so.4
        cd $WORKDIR && timeout 300 $PY $TESTF 2>&1 | grep -vE 'add_step_closure|mark_step function'
    " 2>&1)
    echo "$OUT" | sed 's/^/  /'
    if echo "$OUT" | grep -q 'RESULT: HPU WORKS'; then
        echo
        echo -e "  ${G}╔══════════════════════════════════════════════════════════════╗${N}"
        echo -e "  ${G}║   🎉 部署成功!HPU 计算验证通过                              ║${N}"
        echo -e "  ${G}╚══════════════════════════════════════════════════════════════╝${N}"
        RC=0
    else
        echo
        bad "HPU 验证失败。排查步骤:"
        echo "       1. /usr/local/bin/gaudi-check      # 看 iommu 域是否 identity"
        echo "       2. dmesg | grep -i habanalabs      # 看内核报错"
        echo "       3. cat /var/log/habana_logs/synapse_runtime.log"
        echo "       4. cat /var/log/habana_logs/synapse_utils_log.txt"
        RC=1
    fi
else
    bad "无法验证(缺少 profile.d 或 Python)"
    RC=1
fi
rm -f "$TESTF"
fi

# ==============================================================================
echo
echo "════════════════════════════════════════════════════════════════════════════"
if [ "$RC" = "0" ]; then
    echo -e "${G}  ✅ 全部完成${N}"
else
    echo -e "${R}  ⚠️  部署完成但有验证失败项${N}"
fi
echo "════════════════════════════════════════════════════════════════════════════"
cat <<EOF

  常用命令:
    /usr/local/bin/gaudi-check          # 健康检查(随时跑)
    hpu-run python3 your_script.py      # 在正确环境下跑程序
    sudo hl-smi                         # 查看卡状态
    sudo dkms status                    # 驱动编译状态

  环境变量(跑 HPU 程序前必须):
    source /etc/profile.d/habanalabs.sh
    export LD_PRELOAD=/lib/x86_64-linux-gnu/libtcmalloc.so.4

  关键文件:
    模块参数    /etc/modprobe.d/habanalabs-options.conf
    自动加载    /etc/modules-load.d/habanalabs.conf
    panic 保护  /etc/sysctl.d/99-panic-reboot.conf
    日志        $LOG
    源码(含补丁) $SRC

  ⚠️  注意事项:
    · iommu=pt 是核心修复,不要从 GRUB 里删掉!
    · 已检查可启动内核: ${GAUDI_KERNELS[*]}
    · 更新内核或重装驱动后,重启前运行 --verify-only --skip-pytorch 检查各内核
    · 已 apt-mark hold 相关包,不要 apt upgrade 它们
    · 镜像/备份:见 Gaudi2-1.24.1-完整解决方案.md §7

  日志: $LOG
  结束时间: $(date)
EOF
exit $RC
