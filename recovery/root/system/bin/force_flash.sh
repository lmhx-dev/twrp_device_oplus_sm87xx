#!/system/bin/sh
# =========================================================
# TWRP 强制刷写模式 (Force Flash) - Super 重组版 v4.2
# 功能: payload 解包 + super 动态分区重组 + OPLUS 分区补齐
# 目标: RMX5200 / lafa / sm88xx (canoe, SM8850)
#
# v4.2  1) 大小显示改为人类可读 (小分区不再显示 0 MB)
#       2) 非动态分区同时刷写 _a 与 _b 两个槽位
#       3) 刷写完成后显式清理临时镜像与页缓存
#
# v4.1 修复: recovery 的 /system/bin/sh (mksh) 是 **32 位有符号**算术,
#   字节数 >2GiB 会溢出 —— 实测 $(( 3629277184 / 1048576 )) == -634,
#   且 [ 3629277184 -le 0 ] 为真。后果包括 SUPER_DATA_SIZE 算成 1.6GB
#   (应为 17.6GB)、分区大小被判非法等。
#   现所有涉及字节数的算术/比较一律走 awk (double, 精确到 2^53)。
#
# v4.0: 修复 lpmake "Partition must have a valid size."
#        移除自动双清, 增加完整命令行回显与取值校验
# =========================================================

ZIP_PATH="$1"
WORK_DIR="/data/payload_workdir"
DUMPER_BIN="/system/bin/payload-dumper-go"
LPMAKE_BIN="/system/bin/lpmake"
FALLBACK_DIR="/system/bin"

# ---------------------------------------------------------
# 日志函数 (前缀 [强刷] 便于 TWRP 界面过滤)
# ---------------------------------------------------------
log_info()  { echo "[强刷][信息] $*"; }
log_warn()  { echo "[强刷][警告] $*"; }
log_error() { echo "[强刷][错误] $*"; }
log_step()  { echo "[强刷][$1] $2"; }

cleanup() {
    cd /
    sync
    [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ] && rm -rf "$WORK_DIR"
}
trap cleanup EXIT INT TERM

# OPLUS 专属动态分区清单 (payload 里可能缺失, 需从备用镜像补齐)
OPLUS_PARTS="my_bigball my_carrier my_company my_engineering my_heytap my_manifest my_preload my_product my_region my_stock"
# AOSP 标准动态分区清单
AOSP_PARTS="system system_ext product vendor odm system_dlkm vendor_dlkm"

# ---------------------------------------------------------
# 数值工具
#
# ⚠ /system/bin/sh 是 32 位有符号算术, 任何超过 2GiB 的字节数都会溢出。
#   下面所有函数都用 awk 求值 (double, 整数精确到 2^53), 不要改回 $(( ))。
# ---------------------------------------------------------
num() { awk "BEGIN{printf \"%.0f\", $1}"; }              # 求值表达式 -> 十进制
gt()  { awk "BEGIN{exit !($1 > $2)}"; }                  # $1 > $2 ?
ge()  { awk "BEGIN{exit !($1 >= $2)}"; }                 # $1 >= $2 ?
lt()  { awk "BEGIN{exit !($1 < $2)}"; }                  # $1 < $2 ?

# 人类可读大小 —— my_* 这类分区只有几百 KB, 除以 MB 会截断成 0
human_size() {
    awk "BEGIN{
        b = $1
        if      (b >= 1073741824) printf \"%.2f GB\", b/1073741824
        else if (b >= 1048576)    printf \"%.2f MB\", b/1048576
        else if (b >= 1024)       printf \"%.1f KB\", b/1024
        else                      printf \"%d B\", b
    }"
}

is_uint() { case "$1" in ''|*[!0-9]*) return 1;; *) return 0;; esac; }

# ---------------------------------------------------------
# 路径/尺寸工具
# ---------------------------------------------------------
find_block() {
    [ -z "$1" ] && return 1
    local name="$1"
    local prefix
    for prefix in /dev/block/by-name /dev/block/bootdevice/by-name /dev/block/mapper; do
        [ -e "$prefix/$name" ] && { echo "$prefix/$name"; return 0; }
    done
    return 1
}

# 读取块设备字节数; 失败返回非零
blk_size() {
    local raw
    raw=$(blockdev --getsize64 "$1" 2>/dev/null | head -n1 | tr -cd '0-9')
    [ -z "$raw" ] && return 1
    echo "$raw"
}

# 读取文件字节数; 失败返回非零
file_size() {
    local s
    s=$(stat -c %s "$1" 2>/dev/null | head -n1 | tr -cd '0-9')
    if [ -z "$s" ]; then
        s=$(wc -c < "$1" 2>/dev/null | tr -cd '0-9')
    fi
    [ -z "$s" ] && return 1
    echo "$s"
}

# ---------------------------------------------------------
# 1. 预检
# ---------------------------------------------------------
log_step "1/7" "正在检查环境..."

if [ -z "$ZIP_PATH" ]; then
    log_error "未传入刷机包路径"
    exit 1
fi
if [ ! -f "$ZIP_PATH" ]; then
    log_error "刷机包不存在: $ZIP_PATH"
    exit 1
fi
for bin in "$DUMPER_BIN" "$LPMAKE_BIN"; do
    if [ ! -x "$bin" ]; then
        log_error "缺少可执行工具: $bin"
        exit 1
    fi
done

SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null)
[ -z "$SLOT" ] && SLOT="_$(getprop ro.boot.slot 2>/dev/null)"
case "$SLOT" in
    _a|_b) ;;
    *) log_warn "无法确定槽位, 回退为 _a"; SLOT="_a" ;;
esac
log_info "当前活动槽位: $SLOT"

SUPER_BLK=$(find_block "super$SLOT") || SUPER_BLK=$(find_block "super")
if [ -z "$SUPER_BLK" ]; then
    log_error "找不到 super 分区设备"
    exit 1
fi
SUPER_SIZE=$(blk_size "$SUPER_BLK") || { log_error "无法读取 super 容量"; exit 1; }
if ! is_uint "$SUPER_SIZE" || lt "$SUPER_SIZE" 1073741824; then
    log_error "super 容量异常: $SUPER_SIZE 字节 (小于 1GiB)"
    exit 1
fi
log_info "super 分区: $SUPER_BLK"
log_info "super 容量: $(human_size "$SUPER_SIZE") ($SUPER_SIZE 字节)"

# ---------------------------------------------------------
# 2. 提取 payload.bin
# ---------------------------------------------------------
log_step "2/7" "正在提取 payload.bin..."

rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR" || { log_error "无法创建 $WORK_DIR"; exit 1; }
cd "$WORK_DIR" || exit 1

if ! unzip -o -j "$ZIP_PATH" payload.bin -d "$WORK_DIR" >/dev/null 2>&1; then
    log_error "从刷机包提取 payload.bin 失败 (可能是非 OTA 包)"
    exit 1
fi
if [ ! -s "$WORK_DIR/payload.bin" ]; then
    log_error "payload.bin 为空"
    exit 1
fi
log_info "payload.bin 提取完成 ($(human_size "$(file_size "$WORK_DIR/payload.bin")"))"

# ---------------------------------------------------------
# 3. 解包所有镜像
# ---------------------------------------------------------
log_step "3/7" "正在解包镜像 (耗时较长, 请勿中断)..."

if ! "$DUMPER_BIN" -c 2 -o "$WORK_DIR" "$WORK_DIR/payload.bin" >/dev/null 2>&1; then
    log_error "payload-dumper-go 解包失败"
    exit 1
fi
rm -f "$WORK_DIR/payload.bin"

IMG_COUNT=$(ls -1 "$WORK_DIR"/*.img 2>/dev/null | wc -l)
if [ "$IMG_COUNT" -eq 0 ]; then
    log_error "解包后未得到任何镜像文件"
    exit 1
fi
log_info "镜像解包完成, 共 $IMG_COUNT 个"

# ---------------------------------------------------------
# 4. 汇总动态分区清单
# ---------------------------------------------------------
log_step "4/7" "正在汇总动态分区..."

DYNAMIC_PARTS=""

# 4a. AOSP 标准分区: 以 payload 实际产出为准
for P in $AOSP_PARTS; do
    if [ -s "$WORK_DIR/$P.img" ]; then
        DYNAMIC_PARTS="$DYNAMIC_PARTS $P"
        log_info "  + $P (payload, $(human_size "$(file_size "$WORK_DIR/$P.img")"))"
    else
        log_warn "  - $P 未在 payload 中, 跳过"
    fi
done

# 4b. OPLUS 专属分区
#
# 仅当 payload 里确实带 my_* 分区 (即这是欧加系 ROM) 时才处理, 补齐其中缺失的几个。
# 纯 AOSP / 类原生包 (EvolutionX 等) 本来就没有这些分区, 不做任何合成 ——
# 强行塞进去只会让 super 布局与该 ROM 的预期不符。
FOUND_OPLUS=0
for P in $OPLUS_PARTS; do
    [ -s "$WORK_DIR/$P.img" ] && { FOUND_OPLUS=1; break; }
done

if [ "$FOUND_OPLUS" -eq 1 ]; then
    log_info "检测到欧加系 ROM, 检查专属分区..."
    for P in $OPLUS_PARTS; do
        if [ -s "$WORK_DIR/$P.img" ]; then
            DYNAMIC_PARTS="$DYNAMIC_PARTS $P"
            log_info "  + $P (payload, $(human_size "$(file_size "$WORK_DIR/$P.img")"))"
        elif [ -s "$FALLBACK_DIR/$P.img" ]; then
            if cp "$FALLBACK_DIR/$P.img" "$WORK_DIR/$P.img" 2>/dev/null; then
                DYNAMIC_PARTS="$DYNAMIC_PARTS $P"
                log_info "  + $P (备用镜像, $(human_size "$(file_size "$WORK_DIR/$P.img")"))"
            else
                log_warn "  - $P 备用镜像复制失败, 跳过"
            fi
        else
            log_warn "  - $P 缺失且无备用镜像, 跳过"
        fi
    done
else
    log_info "未检测到 my_* 分区, 按标准 AOSP/类原生包处理 (不合成 my_*)"
fi

DYNAMIC_PARTS=$(echo $DYNAMIC_PARTS)
if [ -z "$DYNAMIC_PARTS" ]; then
    log_error "没有可用的动态分区镜像"
    exit 1
fi
log_info "动态分区共 $(echo $DYNAMIC_PARTS | wc -w) 个"

# ---------------------------------------------------------
# 5. 合成 super.img
# ---------------------------------------------------------
log_step "5/7" "正在使用 lpmake 合成 super 分区..."

# 元数据预留 4MiB (与 BoardConfig 的 DYNAMIC_PARTITIONS_SIZE 一致)
SUPER_DATA_SIZE=$(num "$SUPER_SIZE - 4194304")
GROUP_NAME="qti_dynamic_partitions$SLOT"

log_info "目标组: $GROUP_NAME (容量 $(human_size "$SUPER_DATA_SIZE"))"

LPCMD="$LPMAKE_BIN"
LPCMD="$LPCMD --metadata-size 65536"
LPCMD="$LPCMD --super-name super"
LPCMD="$LPCMD --metadata-slots 2"
LPCMD="$LPCMD --device super:$SUPER_SIZE"
LPCMD="$LPCMD --group $GROUP_NAME:$SUPER_DATA_SIZE"

TOTAL_IMG_SIZE=0
BUILT_PARTS=""

for P in $DYNAMIC_PARTS; do
    IMG="$WORK_DIR/$P.img"
    [ -s "$IMG" ] || continue

    P_SIZE=$(file_size "$IMG") || { log_error "无法读取 $P.img 大小"; exit 1; }
    if ! is_uint "$P_SIZE" || ! gt "$P_SIZE" 0; then
        log_error "$P 镜像大小非法: '$P_SIZE'"
        exit 1
    fi

    # 分区名必须带槽位后缀, 大小必须为正整数
    LPCMD="$LPCMD --partition $P$SLOT:readonly:$P_SIZE:$GROUP_NAME"
    LPCMD="$LPCMD --image $P$SLOT=$IMG"

    TOTAL_IMG_SIZE=$(num "$TOTAL_IMG_SIZE + $P_SIZE")
    BUILT_PARTS="$BUILT_PARTS $P"
done

SUPER_NEW="$WORK_DIR/super_new.img"
LPCMD="$LPCMD --output $SUPER_NEW"

if gt "$TOTAL_IMG_SIZE" "$SUPER_DATA_SIZE"; then
    log_error "镜像总大小超出 super 容量!"
    log_error "  需要: $(human_size "$TOTAL_IMG_SIZE")"
    log_error "  可用: $(human_size "$SUPER_DATA_SIZE")"
    log_error "  超量: $(human_size "$(num "$TOTAL_IMG_SIZE - $SUPER_DATA_SIZE")")"
    exit 1
fi

# 完整回显命令行 (排查时的关键依据)
log_info "---------------- lpmake 命令行 ----------------"
echo "$LPCMD" | tr ' ' '\n' | while read tok; do
    [ -n "$tok" ] && log_info "  $tok"
done
log_info "---------------- 镜像合计 $(human_size "$TOTAL_IMG_SIZE") ----------------"

if ! $LPCMD 2>&1; then
    log_error "lpmake 合成失败 (见上方输出)"
    exit 1
fi

if [ ! -s "$SUPER_NEW" ]; then
    log_error "lpmake 未产出 super_new.img"
    exit 1
fi

SUPER_NEW_SIZE=$(file_size "$SUPER_NEW")
log_info "super.img 合成成功 ($(human_size "$SUPER_NEW_SIZE"))"

if gt "$SUPER_NEW_SIZE" "$SUPER_SIZE"; then
    log_error "合成的 super 大于分区容量, 中止刷写"
    exit 1
fi

# ---------------------------------------------------------
# 6. 刷写 super 与非动态分区
# ---------------------------------------------------------
log_step "6/7" "正在刷写 super 分区..."

# super 只写当前活动槽位 (动态分区不跨槽位复制)
log_info "  写入 $SUPER_BLK ($(human_size "$SUPER_NEW_SIZE"))..."
if ! dd if="$SUPER_NEW" of="$SUPER_BLK" bs=16M conv=fsync 2>&1; then
    log_error "super 刷写失败! 请勿重启, 设备可能无法开机"
    exit 1
fi
sync
log_info "super 刷写完成"

log_info "正在刷写非动态分区 ( _a 与 _b 双槽位 )..."
FLASH_OK=0
FLASH_SKIP=0
FLASH_FAIL=0

for IMG_PATH in "$WORK_DIR"/*.img; do
    [ -f "$IMG_PATH" ] || continue
    P_NAME=$(basename "$IMG_PATH" .img)
    P_BASE=$(echo "$P_NAME" | sed 's/_[ab]$//')

    # 跳过已合成进 super 的动态分区与 super 本体
    case "$P_BASE" in
        super|super_new) continue ;;
    esac
    SKIP_THIS=0
    for DP in $DYNAMIC_PARTS; do
        [ "$P_BASE" = "$DP" ] && { SKIP_THIS=1; break; }
    done
    [ "$SKIP_THIS" -eq 1 ] && continue

    IMG_SIZE=$(file_size "$IMG_PATH")

    # 目标: 槽位分区刷 _a 和 _b; 非槽位分区只刷一次
    A_BLK=$(find_block "${P_BASE}_a")
    B_BLK=$(find_block "${P_BASE}_b")
    if [ -n "$A_BLK" ] || [ -n "$B_BLK" ]; then
        TARGETS="$A_BLK $B_BLK"
    else
        TARGETS=$(find_block "$P_BASE")
    fi

    if [ -z "$TARGETS" ]; then
        log_warn "  - $P_BASE: 找不到对应分区设备, 跳过"
        FLASH_SKIP=$(( FLASH_SKIP + 1 ))
        continue
    fi

    PART_OK=0
    for TARGET in $TARGETS; do
        [ -n "$TARGET" ] || continue
        [ -e "$TARGET" ] || continue

        DST_SIZE=$(blk_size "$TARGET")
        if [ -n "$DST_SIZE" ] && gt "$IMG_SIZE" "$DST_SIZE"; then
            log_warn "  ! $P_BASE -> $TARGET: 镜像 $(human_size "$IMG_SIZE") 大于分区 $(human_size "$DST_SIZE"), 跳过"
            continue
        fi

        if dd if="$IMG_PATH" of="$TARGET" bs=8M conv=fsync 2>&1; then
            log_info "  + $P_BASE -> $TARGET"
            PART_OK=$(( PART_OK + 1 ))
        else
            log_warn "  ! $P_BASE -> $TARGET 刷写失败"
            FLASH_FAIL=$(( FLASH_FAIL + 1 ))
        fi
    done

    if [ "$PART_OK" -gt 0 ]; then
        FLASH_OK=$(( FLASH_OK + 1 ))
    else
        FLASH_SKIP=$(( FLASH_SKIP + 1 ))
    fi
done

sync
log_info "非动态分区: 成功 $FLASH_OK 个, 跳过 $FLASH_SKIP 个, 失败 $FLASH_FAIL 个"

# ---------------------------------------------------------
# 7. 清理
# ---------------------------------------------------------
log_step "7/7" "正在清理临时文件..."

BEFORE_FREE=$(df -k /data 2>/dev/null | tail -1 | awk '{print $4}')

# 解包出的镜像动辄十几 GB, 必须释放
sync
if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
    rm -rf "$WORK_DIR"
fi
# 解包工具可能留下的临时文件
rm -f /data/local/tmp/payload*.bin 2>/dev/null
rm -rf /data/payload_tmp* 2>/dev/null

# 释放页缓存 (刚写过十几 GB, 缓存占着内存)
sync
if [ -w /proc/sys/vm/drop_caches ]; then
    echo 3 > /proc/sys/vm/drop_caches 2>/dev/null
fi
sync

if [ -d "$WORK_DIR" ]; then
    log_warn "临时目录清理失败: $WORK_DIR"
else
    log_info "已清理: $WORK_DIR"
fi

AFTER_FREE=$(df -k /data 2>/dev/null | tail -1 | awk '{print $4}')
if [ -n "$BEFORE_FREE" ] && [ -n "$AFTER_FREE" ]; then
    log_info "/data 可用空间: $(human_size "$(num "$AFTER_FREE * 1024")")"
fi

log_info "========================================="
log_info "强刷完成! super 写入槽位 $SLOT"
log_info "非动态分区已写入 _a 与 _b 两个槽位"
log_info "已合成动态分区:"
for P in $BUILT_PARTS; do
    log_info "  - $P$SLOT"
done
log_info "重启系统即可生效"
log_info "========================================="
exit 0
