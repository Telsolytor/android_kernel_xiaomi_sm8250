#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Xiaomi SM8250 (Linux 4.19) Kernel Build Script with BakaSU + SUSFS
# 适配仓库: Telsolytor/android_kernel_xiaomi_sm8250 (android17-aptusitu)
# 兼容: 单一设备构建 / AOSP 与 MIUI(HyperOS) 区分 / AnyKernel3 打包
# ==============================================================================

KERNEL_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${KERNEL_ROOT}"

# ------------------------------ 可配置环境变量 ------------------------------
TARGET_DEVICE="${TARGET_DEVICE:-${1:-alioth}}"
OS_TYPE="${OS_TYPE:-${2:-aosp}}"                       # aosp | miui
ENABLE_BAKASU="${ENABLE_BAKASU:-true}"                 # true | false
ENABLE_SUSFS="${ENABLE_SUSFS:-true}"                   # true | false
BAKASU_BRANCH="${BAKASU_BRANCH:-main}"
SUSFS_REPO="${SUSFS_REPO:-https://gitlab.com/simonpunk/susfs4ksu.git}"
SUSFS_BRANCH="${SUSFS_BRANCH:-kernel-4.19}"
LTO_MODE="${LTO_MODE:-thin}"                           # none | thin
TOOLCHAIN_DIR="${TOOLCHAIN_DIR:-${HOME}/zyc-clang}"
CCACHE_DIR="${CCACHE_DIR:-${HOME}/.cache/ccache_sm8250}"
ANYKERNEL_REPO="${ANYKERNEL_REPO:-https://github.com/liyafe1997/AnyKernel3.git}"
ANYKERNEL_BRANCH="${ANYKERNEL_BRANCH:-kona}"
PACK_DTBO="${PACK_DTBO:-false}"                        # SM8250 默认不打包 dtbo.img，避免息屏闪屏 bug
OUT_DIR="${OUT_DIR:-${KERNEL_ROOT}/out}"
DIST_DIR="${DIST_DIR:-${KERNEL_ROOT}/dist}"
JOBS="${JOBS:-$(nproc --all)}"

# ------------------------------ 日志与清理函数 ------------------------------
log()  { echo -e "\033[1;32m[INFO]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERROR]\033[0m $*" >&2; exit 1; }

DTS_BACKUP_DIR=""
cleanup() {
    if [[ -n "${DTS_BACKUP_DIR}" && -d "${DTS_BACKUP_DIR}" ]]; then
        log "恢复 MIUI 临时修改的设备树 (.dtsi) 文件..."
        cp -a "${DTS_BACKUP_DIR}/." "${KERNEL_ROOT}/arch/arm64/boot/dts/vendor/qcom/"
        rm -rf "${DTS_BACKUP_DIR}"
    fi
}
trap cleanup EXIT

# ------------------------------ 参数与环境校验 ------------------------------
case "${OS_TYPE}" in
    aosp|miui) ;;
    *) err "不支持的 OS_TYPE='${OS_TYPE}'，仅支持 'aosp' 或 'miui'。" ;;
esac

if [[ "${ENABLE_SUSFS}" == "true" && "${ENABLE_BAKASU}" != "true" ]]; then
    warn "ENABLE_SUSFS=true 需要同时启用 BakaSU，已自动将 ENABLE_BAKASU 设为 true。"
    ENABLE_BAKASU="true"
fi

if [[ ! -d "${TOOLCHAIN_DIR}/bin" ]]; then
    err "未找到工具链目录: ${TOOLCHAIN_DIR}/bin，请先下载 ZyC-Clang 或设置 TOOLCHAIN_DIR。"
fi

export PATH="${TOOLCHAIN_DIR}/bin:${PATH}"
export ARCH="arm64"
export SUBARCH="arm64"
export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-builder}"
export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-github-actions}"
export CCACHE_DIR
export USE_CCACHE=1
export CCACHE_EXEC="$(command -v ccache || true)"

if [[ -n "${CCACHE_EXEC}" ]]; then
    mkdir -p "${CCACHE_DIR}"
    ccache -M 4G >/dev/null 2>&1 || true
    CC_CMD="ccache clang"
else
    CC_CMD="clang"
fi

MAKE_ARGS=(
    "O=${OUT_DIR}"
    "ARCH=arm64"
    "SUBARCH=arm64"
    "CC=${CC_CMD}"
    "LD=ld.lld"
    "AR=llvm-ar"
    "NM=llvm-nm"
    "OBJCOPY=llvm-objcopy"
    "OBJDUMP=llvm-objdump"
    "STRIP=llvm-strip"
    "HOSTCC=clang"
    "HOSTCXX=clang++"
    "CROSS_COMPILE=aarch64-linux-gnu-"
    "CROSS_COMPILE_ARM32=arm-linux-gnueabi-"
    "CROSS_COMPILE_COMPAT=arm-linux-gnueabi-"
    "CLANG_TRIPLE=aarch64-linux-gnu-"
    # 缓解 Clang 编译 4.19 + SUSFS 补丁时常见的声明位置告警报错
    "KCFLAGS=-Wno-declaration-after-statement"
)

log "============================================================"
log "Target Device : ${TARGET_DEVICE}"
log "ROM Type      : ${OS_TYPE}"
log "BakaSU        : ${ENABLE_BAKASU} (branch: ${BAKASU_BRANCH})"
log "SUSFS         : ${ENABLE_SUSFS} (${SUSFS_REPO} @ ${SUSFS_BRANCH})"
log "LTO Mode      : ${LTO_MODE}"
log "Toolchain     : $(clang --version | head -n 1)"
log "============================================================"

# ------------------------------ 1. 集成 BakaSU ------------------------------
integrate_bakasu() {
    if [[ "${ENABLE_BAKASU}" != "true" ]]; then
        log "跳过 BakaSU 集成 (ENABLE_BAKASU=false)。"
        return 0
    fi

    if [[ -d "${KERNEL_ROOT}/KernelSU" || -d "${KERNEL_ROOT}/drivers/kernelsu" ]]; then
        log "检测到内核源码树中已存在 KernelSU/BakaSU 目录，跳过重复拉取。"
    else
        log "正在从 Baka-SU/BakaSU (${BAKASU_BRANCH}) 集成 BakaSU..."
        curl -LSs "https://raw.githubusercontent.com/Baka-SU/BakaSU/${BAKASU_BRANCH}/kernel/setup.sh" | bash -s "${BAKASU_BRANCH}"
    fi
}

# ------------------------------ 2. 集成 SUSFS -------------------------------
integrate_susfs() {
    if [[ "${ENABLE_SUSFS}" != "true" ]]; then
        log "跳过 SUSFS 集成 (ENABLE_SUSFS=false)。"
        return 0
    fi

    if [[ -f "${KERNEL_ROOT}/fs/susfs.c" && -f "${KERNEL_ROOT}/include/linux/susfs.h" ]]; then
        log "检测到源码树已包含 fs/susfs.c 与 include/linux/susfs.h，跳过重复打补丁。"
        return 0
    fi

    local susfs_tmp="${KERNEL_ROOT}/.susfs_tmp"
    rm -rf "${susfs_tmp}"
    log "正在拉取 SUSFS 补丁仓库: ${SUSFS_REPO} (分支: ${SUSFS_BRANCH})..."
    git clone --depth=1 -b "${SUSFS_BRANCH}" "${SUSFS_REPO}" "${susfs_tmp}"

    local patch_dir="${susfs_tmp}/kernel_patches"
    if [[ ! -d "${patch_dir}" ]]; then
        err "未在 ${SUSFS_REPO} 中找到 kernel_patches 目录，请检查 SUSFS_REPO 与 SUSFS_BRANCH。"
    fi

    log "复制 SUSFS 核心源码文件到内核树..."
    cp -f "${patch_dir}/fs/susfs.c" "${KERNEL_ROOT}/fs/susfs.c"
    cp -f "${patch_dir}/include/linux/susfs.h" "${KERNEL_ROOT}/include/linux/susfs.h"
    if [[ -f "${patch_dir}/include/linux/susfs_def.h" ]]; then
        cp -f "${patch_dir}/include/linux/susfs_def.h" "${KERNEL_ROOT}/include/linux/susfs_def.h"
    fi

    # 查找 4.19 内核侧补丁；注意 BakaSU 已内置 SUSFS 支持，无需应用 10_enable_susfs_for_ksu.patch
    local kernel_patch=""
    kernel_patch="$(find "${patch_dir}" -maxdepth 2 -type f -name '50_add_susfs_in_kernel-4.19*.patch' | head -n 1 || true)"
    if [[ -z "${kernel_patch}" ]]; then
        kernel_patch="$(find "${patch_dir}" -maxdepth 2 -type f -name '50_add_susfs_*.patch' | head -n 1 || true)"
    fi

    if [[ -z "${kernel_patch}" ]]; then
        err "未在 ${patch_dir} 中找到 50_add_susfs_*.patch 补丁文件。"
    fi

    log "应用内核侧 SUSFS 补丁: $(basename "${kernel_patch}")..."
    if ! patch -p1 --fuzz=3 --forward --no-backup-if-mismatch < "${kernel_patch}"; then
        warn "应用 $(basename "${kernel_patch}") 时存在冲突，请检查上方 .rej 详情！"
        find "${KERNEL_ROOT}" -maxdepth 4 -name '*.rej' -print
        err "SUSFS 补丁未能干净应用，请先在本地解决 4.19.325 冲突并提交到仓库后再编译。"
    fi

    # 若补丁意外改动了 KernelSU 目录，回滚以保留 BakaSU 原生 SUSFS 适配
    if [[ -d "${KERNEL_ROOT}/KernelSU/.git" ]]; then
        git -C "${KERNEL_ROOT}/KernelSU" checkout -- . || true
    fi

    rm -rf "${susfs_tmp}"
    log "SUSFS 集成完成。"
}

# ----------------------- 3. MIUI / HyperOS DTS 差异适配 ---------------------
apply_miui_dts_patches() {
    if [[ "${OS_TYPE}" != "miui" ]]; then
        return 0
    fi

    local qcom_dts="${KERNEL_ROOT}/arch/arm64/boot/dts/vendor/qcom"
    if [[ ! -d "${qcom_dts}" ]]; then
        warn "未找到 ${qcom_dts}，跳过 MIUI 面板设备树补丁。"
        return 0
    fi

    log "正在为 MIUI / HyperOS 应用小米面板设备树 (.dtsi) 补丁..."
    DTS_BACKUP_DIR="$(mktemp -d)"
    cp -a "${qcom_dts}/." "${DTS_BACKUP_DIR}/"

    # 1) 修正部分机型的面板物理尺寸（MIUI 显示框架读取规则与 AOSP 不同）
    for f in "${qcom_dts}"/dsi-panel-j1s*.dtsi "${qcom_dts}"/dsi-panel-j2*.dtsi; do
        [[ -f "${f}" ]] || continue
        sed -i 's/<154>/<1537>/g; s/<71>/<710>/g' "${f}"
    done
    for f in "${qcom_dts}"/dsi-panel-j3s*.dtsi "${qcom_dts}"/dsi-panel-j11*.dtsi \
             "${qcom_dts}"/dsi-panel-k11a*.dtsi "${qcom_dts}"/dsi-panel-l11r*.dtsi; do
        [[ -f "${f}" ]] || continue
        sed -i 's/<70>/<695>/g; s/<155>/<1546>/g' "${f}"
    done

    # 2) 恢复 MIUI Smart FPS 与多档刷新率支持
    for f in "${qcom_dts}"/dsi-panel-*.dtsi; do
        [[ -f "${f}" ]] || continue
        sed -i 's|//\s*\(mi,mdss-dsi-pan-enable-smart-fps\)|\1|g' "${f}"
        sed -i 's|//\s*\(mi,mdss-dsi-smart-fps-max_framerate\)|\1|g' "${f}"
        sed -i 's|//\s*\(qcom,mdss-dsi-pan-enable-smart-fps\)|\1|g' "${f}"
        sed -i 's|^\(\s*\)\(qcom,mdss-dsi-qsync-min-refresh-rate\)|\1// \2|g' "${f}"
        sed -i 's/120 90 60;/120 90 60 50 30;/g' "${f}"
        sed -i 's/144 120 90 60;/144 120 90 60 50 48 30;/g' "${f}"
    done
}

# --------------------------- 4. 生成 .config 配置 ---------------------------
configure_kernel() {
    rm -rf "${OUT_DIR}"
    mkdir -p "${OUT_DIR}"

    local cfg_root="${KERNEL_ROOT}/arch/arm64/configs"
    local defconfig_targets=()

    # 自动适配 3 种常见 SM8250 defconfig 组织方式：
    # (1) AstideLabs / ApartTUSITU 单文件模式: arch/arm64/configs/<device>_defconfig
    # (2) LineageOS 片段模式: vendor/kona-perf_defconfig + [vendor/]xiaomi/sm8250-common.config + <device>.config
    # (3) 当前 android17-aptusitu 基础分支回退模式: vendor/kona-perf_defconfig
    if [[ -f "${cfg_root}/${TARGET_DEVICE}_defconfig" ]]; then
        log "使用单文件设备配置: ${TARGET_DEVICE}_defconfig"
        defconfig_targets=("${TARGET_DEVICE}_defconfig")
    elif [[ -f "${cfg_root}/vendor/xiaomi/${TARGET_DEVICE}.config" ]]; then
        log "使用 LineageOS 片段配置 (vendor/xiaomi/${TARGET_DEVICE}.config)"
        defconfig_targets=("vendor/kona-perf_defconfig")
        [[ -f "${cfg_root}/vendor/debugfs.config" ]] && defconfig_targets+=("vendor/debugfs.config")
        [[ -f "${cfg_root}/vendor/xiaomi/sm8250-common.config" ]] && defconfig_targets+=("vendor/xiaomi/sm8250-common.config")
        defconfig_targets+=("vendor/xiaomi/${TARGET_DEVICE}.config")
    elif [[ -f "${cfg_root}/xiaomi/${TARGET_DEVICE}.config" ]]; then
        log "使用 LineageOS 片段配置 (xiaomi/${TARGET_DEVICE}.config)"
        defconfig_targets=("vendor/kona-perf_defconfig")
        [[ -f "${cfg_root}/vendor/debugfs.config" ]] && defconfig_targets+=("vendor/debugfs.config")
        [[ -f "${cfg_root}/xiaomi/sm8250-common.config" ]] && defconfig_targets+=("xiaomi/sm8250-common.config")
        defconfig_targets+=("xiaomi/${TARGET_DEVICE}.config")
    else
        warn "当前分支 arch/arm64/configs/ 中未找到 ${TARGET_DEVICE} 专属 defconfig/fragment，"
        warn "将回退使用通用 SM8250 配置 vendor/kona-perf_defconfig。"
        warn "（提示：若需完整机型驱动，请确认是否已合入 AstideLabs android17-aptusitu-new 或设备配置片段。）"
        defconfig_targets=("vendor/kona-perf_defconfig")
    fi

    make "${MAKE_ARGS[@]}" "${defconfig_targets[@]}"

    local sc="${KERNEL_ROOT}/scripts/config --file ${OUT_DIR}/.config"

    # 统一设置 LocalVersion 标识
    local lv="-${TARGET_DEVICE}-${OS_TYPE}"
    [[ "${ENABLE_BAKASU}" == "true" ]] && lv+="-BakaSU"
    [[ "${ENABLE_SUSFS}" == "true" ]] && lv+="-SUSFS"
    ${sc} --set-str LOCALVERSION "${lv}"
    ${sc} --disable LOCALVERSION_AUTO

    # LTO 模式控制
    case "${LTO_MODE}" in
        thin)
            ${sc} --enable LTO_CLANG
            ${sc} --enable THINLTO
            ;;
        none)
            ${sc} --disable LTO_CLANG
            ${sc} --disable THINLTO
            ;;
    esac

    # AOSP 与 MIUI/HyperOS Kconfig 区分
    if [[ "${OS_TYPE}" == "miui" ]]; then
        log "写入 MIUI / HyperOS 专属 Kconfig 选项..."
        ${sc} --enable XIAOMI_MIUI
        ${sc} --set-str STATIC_USERMODEHELPER_PATH "/system/bin/micd"
        ${sc} --enable PERF_CRITICAL_RT_TASK
        ${sc} --enable SF_BINDER
        ${sc} --enable OVERLAY_FS
        ${sc} --enable MIGT
        ${sc} --enable MIGT_ENERGY_MODEL
        ${sc} --enable MIHW
        ${sc} --enable PACKAGE_RUNTIME_INFO
        ${sc} --enable BINDER_OPT
        ${sc} --enable KPERFEVENTS
        ${sc} --enable MILLET
        ${sc} --enable PERF_HUMANTASK
        ${sc} --enable TASK_DELAY_ACCT
        ${sc} --enable MIUI_ZRAM_MEMORY_TRACKING
        ${sc} --enable MI_FRAGMENTION
        ${sc} --enable PERF_HELPER
        ${sc} --enable BOOTUP_RECLAIM
        ${sc} --enable MI_RECLAIM
        ${sc} --enable RTMM
        ${sc} --disable DEBUG_FS
        ${sc} --disable MI_MEMORY_SYSFS
    else
        log "使用 AOSP 配置（禁用 MIUI 专属开关）..."
        ${sc} --disable XIAOMI_MIUI
    fi

    # BakaSU + SUSFS Kconfig 配置（4.19 非 GKI 内置模式）
    if [[ "${ENABLE_BAKASU}" == "true" ]]; then
        log "写入 BakaSU Kconfig 选项..."
        ${sc} --enable KSU
        ${sc} --enable KALLSYMS
        ${sc} --enable KALLSYMS_ALL
        # 4.19 非 GKI 不支持 Tracepoint Syscall Redirect Hook
        ${sc} --disable KSU_TRACEPOINT_HOOK
        ${sc} --disable KSU_KPROBES_HOOK

        if [[ "${ENABLE_SUSFS}" == "true" ]]; then
            log "写入 SUSFS Kconfig 选项（由 SUSFS 提供 inline hook）..."
            ${sc} --disable KSU_MANUAL_HOOK
            ${sc} --enable KSU_SUSFS
            ${sc} --enable KSU_SUSFS_SUS_PATH
            ${sc} --enable KSU_SUSFS_SUS_MOUNT
            ${sc} --enable KSU_SUSFS_SUS_KSTAT
            ${sc} --enable KSU_SUSFS_SPOOF_UNAME
            ${sc} --enable KSU_SUSFS_ENABLE_LOG
            ${sc} --enable KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS
            ${sc} --enable KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG
            ${sc} --enable KSU_SUSFS_OPEN_REDIRECT
            ${sc} --enable KSU_SUSFS_SUS_MAP
            # Non-GKI 4.19 不支持 SUS_SU
            ${sc} --disable KSU_SUSFS_SUS_SU
        else
            log "仅启用 BakaSU（未开启 SUSFS），切换为 Manual Hook 模式..."
            ${sc} --disable KSU_SUSFS
            ${sc} --enable KSU_MANUAL_HOOK
            ${sc} --enable KSU_MANUAL_HOOK_AUTO_INPUT_HOOK
            ${sc} --enable KSU_MANUAL_HOOK_AUTO_SETUID_HOOK
            ${sc} --enable KSU_MANUAL_HOOK_AUTO_INITRC_HOOK
        fi
    else
        ${sc} --disable KSU
        ${sc} --disable KSU_SUSFS
    fi

    make "${MAKE_ARGS[@]}" olddefconfig
}

# ------------------------------ 5. 编译内核 ---------------------------------
build_kernel() {
    log "开始编译内核与设备树 (jobs=${JOBS})..."
    make -j"${JOBS}" "${MAKE_ARGS[@]}" Image dtbs

    local boot_dir="${OUT_DIR}/arch/arm64/boot"
    if [[ ! -f "${boot_dir}/Image" ]]; then
        err "编译完成但未生成 ${boot_dir}/Image！"
    fi

    log "合并编译生成的 DTB 文件..."
    find "${boot_dir}/dts" -name '*.dtb' -exec cat {} + > "${boot_dir}/dtb"
    if [[ ! -s "${boot_dir}/dtb" ]]; then
        warn "未在 ${boot_dir}/dts 中找到 .dtb 文件，生成的 dtb 为空。"
    fi
}

# --------------------------- 6. 打包 AnyKernel3 -----------------------------
package_anykernel3() {
    local ak3_dir="${KERNEL_ROOT}/.anykernel3"
    rm -rf "${ak3_dir}"
    mkdir -p "${DIST_DIR}"

    log "正在拉取 AnyKernel3 (${ANYKERNEL_REPO} @ ${ANYKERNEL_BRANCH})..."
    git clone --depth=1 -b "${ANYKERNEL_BRANCH}" "${ANYKERNEL_REPO}" "${ak3_dir}"

    local boot_dir="${OUT_DIR}/arch/arm64/boot"
    if [[ -d "${ak3_dir}/kernels" ]]; then
        cp -f "${boot_dir}/Image" "${ak3_dir}/kernels/Image"
        [[ -s "${boot_dir}/dtb" ]] && cp -f "${boot_dir}/dtb" "${ak3_dir}/kernels/dtb"
    else
        cp -f "${boot_dir}/Image" "${ak3_dir}/Image"
        [[ -s "${boot_dir}/dtb" ]] && cp -f "${boot_dir}/dtb" "${ak3_dir}/dtb"
    fi

    # 默认不打包 dtbo.img（SM8250 自编译 dtbo 存在锁屏熄屏闪至最高亮度的问题）
    if [[ "${PACK_DTBO}" == "true" && -f "${boot_dir}/dtbo.img" ]]; then
        cp -f "${boot_dir}/dtbo.img" "${ak3_dir}/dtbo.img"
    else
        rm -f "${ak3_dir}/dtbo.img" "${ak3_dir}/kernels/dtbo.img"
    fi

    local date_tag
    date_tag="$(date +%Y%m%d-%H%M)"
    local ksu_tag="NoKSU"
    if [[ "${ENABLE_BAKASU}" == "true" && "${ENABLE_SUSFS}" == "true" ]]; then
        ksu_tag="BakaSU-SUSFS"
    elif [[ "${ENABLE_BAKASU}" == "true" ]]; then
        ksu_tag="BakaSU"
    fi

    local zip_name="Kernel-${TARGET_DEVICE}-${OS_TYPE}-${ksu_tag}-${date_tag}.zip"
    (
        cd "${ak3_dir}"
        zip -r9 "${DIST_DIR}/${zip_name}" . -x '*.git*' 'README.md' '*placeholder'
    )

    rm -rf "${ak3_dir}"
    log "打包成功: ${DIST_DIR}/${zip_name}"
}

# ------------------------------ 主流程执行 ----------------------------------
integrate_bakasu
integrate_susfs
apply_miui_dts_patches
configure_kernel
build_kernel
package_anykernel3

if [[ -n "${CCACHE_EXEC}" ]]; then
    ccache -s || true
fi
log "全部构建流程已完成！"
