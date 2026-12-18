#!/usr/bin/env bash
# write-dotconfig.sh 的端到端冒烟：假 openwrt 目录 + 假 make + 假 jq，
# 检查「底稿 / 源码补充 / 模板」三个来源按级别合并后落进 openwrt/.config 的样子。
# 不需要真的 OpenWrt 源码，也不联网。
#
# 用例：
#   A 单选写法（CONFIG_TARGET_<m>_<s>_DEVICE_<id>）
#   B 多设备写法（MULTI_PROFILE + CONFIG_TARGET_DEVICE_<m>_<s>_DEVICE_<id>）
#   C 底稿里只有 PER_DEVICE_ROOTFS（名字里有 _DEVICE_，不能被当成机型）
#   D 底稿明确关闭机型声明的驱动（T0）
#   E 源码补充关闭机型声明的应用（发行版默认，不是用户选择）
#   F 不固定底稿、未选机型（menuconfig 流程）：仍要调用 gen-config 写 target/subtarget
#
# 用法：bash tests/write-dotconfig-test.sh   （仓库里）
#       bash dist/push/test/write-dotconfig-test.sh   （本地开发目录）
#       KEEP_TMP=1 ...   保留临时目录，方便看生成的 .config 与日志
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
# 仓库里是 tests/ + scripts/；本地开发目录是 dist/push/test/ + dist/owrt-forge-fix/scripts/
SCRIPTS=""
for d in "$HERE/../scripts" "$HERE/../../owrt-forge-fix/scripts"; do
  if [ -f "$d/write-dotconfig.sh" ]; then SCRIPTS=$(cd "$d" && pwd); break; fi
done
[ -n "$SCRIPTS" ] || { echo "找不到 write-dotconfig.sh（在 $HERE/../scripts 或 ../../owrt-forge-fix/scripts）"; exit 1; }

W=$(mktemp -d)
case "$W" in [A-Za-z]:*) W=$(cygpath -u "$W") ;; esac
if [ "${KEEP_TMP:-}" = "1" ]; then echo "临时目录：$W"; else trap 'rm -rf "$W"' EXIT; fi

pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n' "$1"; }
has() {
  if grep -qxF "$2" "$3"; then ok "$1"; else bad "$1（$3 里没有 $2）"; fi
}
hasnt() {
  if grep -qF "$2" "$3"; then bad "$1（$3 里不该有 $2）"; else ok "$1"; fi
}
inlog() {
  if grep -qF "$2" "$3"; then ok "$1"; else bad "$1（日志里没有：$2）"; fi
}
notinlog() {
  if grep -qF "$2" "$3"; then bad "$1（日志里不该有：$2）"; else ok "$1"; fi
}

mkdir -p "$W/bin" "$W/app/openwrt/configs" "$W/app/openwrt/tmp"

# ---- 假 jq：共用 tests/lib/fake-jq.py（gen-config-test.sh 也用同一份）----
cat > "$W/bin/jq" <<SH
#!/usr/bin/env bash
exec python3 "$HERE/lib/fake-jq.py" "\$@"
SH

# ---- 假 make：defconfig 什么也不做（合并结果已经写在 .config 里）；MAKE_CALLS 记录调用 ----
cat > "$W/bin/make" <<'SH'
#!/usr/bin/env bash
if [ -n "${MAKE_CALLS:-}" ]; then echo "$*" >> "$MAKE_CALLS"; fi
exit 0
SH
chmod +x "$W/bin/jq" "$W/bin/make" 2>/dev/null || true

# ---- 源码补充：发行版默认配置（带 MULTI_PROFILE 与别的设备，模拟 ponwrt）----
cat > "$W/app/openwrt/configs/an7581.config" <<'EOF'
CONFIG_TARGET_MULTI_PROFILE=y
CONFIG_TARGET_DEVICE_airoha_an7581_DEVICE_airoha_an7581-evb=y
CONFIG_PACKAGE_wpad-basic-mbedtls=y
# CONFIG_PACKAGE_kmod-phy-maxlinear is not set
# CONFIG_PACKAGE_luci-app-argon is not set
EOF
cat > "$W/app/openwrt/configs/release.config" <<'EOF'
CONFIG_PACKAGE_kmod-airoha-xpon=y
CONFIG_KERNEL_DEBUG_INFO=y
EOF

# ---- 假的机型元数据：补包那一段要读 tmp/.targetinfo 与 tmp/.packageinfo ----
cat > "$W/app/openwrt/tmp/.targetinfo" <<'EOF'
Target: airoha/an7581
Target-Profile: DEVICE_nokia_xg-040g-md-ubi
Target-Profile-Packages: kmod-phy-maxlinear luci-app-argon kmod-usb3
Target-Profile: DEVICE_fiberhome_hg5382a
Target-Profile-Packages: kmod-phy-maxlinear luci-app-argon kmod-usb3
EOF
cat > "$W/app/openwrt/tmp/.packageinfo" <<'EOF'
Package: kmod-phy-maxlinear
@@
Package: luci-app-argon
@@
Package: kmod-usb3
@@
EOF

make_config_json() {   # $1=profile $2=底稿文件
  python3 - "$W/app/config.json" "$1" "$2" <<'PY'
import json, sys
prof, snapf = sys.argv[2], sys.argv[3]
snap = open(snapf, encoding='utf-8').read()
json.dump({"target": "airoha/an7581", "profile": prof,
           "packages": ["kmod-phy-maxlinear", "luci-app-argon"],
           "dotconfig_snapshot": snap}, open(sys.argv[1], 'w', encoding='utf-8'))
PY
}

run_case() {           # $1=名字 $2=profile $3=底稿文件
  make_config_json "$2" "$3"
  rm -f "$W/app/openwrt/.config" /tmp/build-notes /tmp/config-error
  ( cd "$W/app" && HAS_DOTCONFIG=true SCRIPTS_DIR="$SCRIPTS" PATH="$W/bin:$PATH" \
      bash "$SCRIPTS/write-dotconfig.sh" > "$W/$1.log" 2>&1 )
  echo $? > "$W/$1.rc"
  cp "$W/app/openwrt/.config" "$W/$1.config" 2>/dev/null || : > "$W/$1.config"
  if [ "$(cat "$W/$1.rc")" -eq 0 ]; then ok "[$1] 脚本正常结束（rc=0）"; else
    bad "[$1] 退出码 $(cat "$W/$1.rc")"; sed -n '1,20p' "$W/$1.log"; fi
}

# ===========================================================================
# A. 单选写法：模板要求 hg5382a，底稿里是 nokia
# ===========================================================================
cat > "$W/snapA" <<'EOF'
CONFIG_TARGET_airoha=y
CONFIG_TARGET_airoha_an7581=y
CONFIG_TARGET_airoha_an7581_DEVICE_nokia_xg-040g-md-ubi=y
CONFIG_TARGET_DEVICE_PACKAGES_airoha_an7581_DEVICE_nokia_xg-040g-md-ubi="kmod-usb3"
CONFIG_TARGET_DEVICE_PACKAGES_airoha_an7581_DEVICE_fiberhome_hg5382a=""
CONFIG_PACKAGE_kmod-airoha-en7572=m
CONFIG_PACKAGE_luci-base=y
# CONFIG_PACKAGE_luci-app-argon is not set
# CONFIG_KERNEL_DEBUG_INFO is not set
EOF
run_case A fiberhome_hg5382a "$W/snapA"
C="$W/A.config"; L="$W/A.log"

has   "[A] 型号取底稿 nokia"            'CONFIG_TARGET_airoha_an7581_DEVICE_nokia_xg-040g-md-ubi=y' "$C"
hasnt "[A] 模板机型被压掉"              'CONFIG_TARGET_airoha_an7581_DEVICE_fiberhome_hg5382a=y'    "$C"
hasnt "[A] 源码补充的其它设备被丢"      'CONFIG_TARGET_DEVICE_airoha_an7581_DEVICE_airoha_an7581-evb=y' "$C"
hasnt "[A] 源码补充的 MULTI_PROFILE 被丢" 'CONFIG_TARGET_MULTI_PROFILE=y'                          "$C"
has   "[A] 平台行保留"                  'CONFIG_TARGET_airoha_an7581=y'                             "$C"
has   "[A] 选中机型的 DEVICE_PACKAGES 保留" 'CONFIG_TARGET_DEVICE_PACKAGES_airoha_an7581_DEVICE_nokia_xg-040g-md-ubi="kmod-usb3"' "$C"
hasnt "[A] 别的机型的 DEVICE_PACKAGES 被丢" 'CONFIG_TARGET_DEVICE_PACKAGES_airoha_an7581_DEVICE_fiberhome_hg5382a' "$C"
has   "[A] 底稿的 =m 压过源码补充"      'CONFIG_PACKAGE_kmod-airoha-en7572=m'                       "$C"
# 源码补充（configs/*.config）里的 is not set 是发行版默认，不是用户的决定：
# 机型声明的驱动照样补成 =y，不然固件里少一层驱动、编译还不报错
has   "[A] 源码补充关的驱动仍补成 =y"    'CONFIG_PACKAGE_kmod-phy-maxlinear=y'                       "$C"
inlog "[A] 说明驱动来自源码补充"         '源码补充（configs/*.config）里是 is not set'                "$L"
inlog "[A] 应用按底稿保持关闭"           '机型声明的应用在底稿里被明确关闭（T0）'                    "$L"
has   "[A] 源码补充的包保留"            'CONFIG_PACKAGE_kmod-airoha-xpon=y'                         "$C"
has   "[A] 底稿内核选项压过源码补充"    '# CONFIG_KERNEL_DEBUG_INFO is not set'                     "$C"
has   "[A] 机型声明、配置里没有的包照补" 'CONFIG_PACKAGE_kmod-usb3=y'                                "$C"
inlog "[A] 说明里写了分级摘要"           '分级写入'                                                 "$L"
inlog "[A] 说明里点出机型不一致"         '模板机型 fiberhome_hg5382a 与底稿机型 nokia_xg-040g-md-ubi 不一致' "$L"
inlog "[A] 模板插件被压掉单独告警"       '::warning::模板里勾选的插件被配置压成关闭或 =m'            "$L"
inlog "[A] 点名是哪个插件"               'luci-app-argon'                                           "$L"
notinlog "[A] 审计口径不再是「底稿没带上」" '底稿没有带上'                                          "$L"

# ===========================================================================
# B. 多设备写法：MULTI_PROFILE + TARGET_DEVICE_<m>_<s>_DEVICE_<id>
#    机型 id 必须按前缀剥；split('_DEVICE_', 1) 会取成 airoha_an7581_DEVICE_nokia_...
# ===========================================================================
cat > "$W/snapB" <<'EOF'
CONFIG_TARGET_airoha=y
CONFIG_TARGET_airoha_an7581=y
CONFIG_TARGET_MULTI_PROFILE=y
CONFIG_TARGET_PER_DEVICE_ROOTFS=y
CONFIG_TARGET_DEVICE_airoha_an7581_DEVICE_nokia_xg-040g-md-ubi=y
CONFIG_TARGET_DEVICE_PACKAGES_airoha_an7581_DEVICE_nokia_xg-040g-md-ubi="kmod-usb3"
CONFIG_PACKAGE_kmod-airoha-en7572=y
EOF
run_case B nokia_xg-040g-md-ubi "$W/snapB"
C="$W/B.config"; L="$W/B.log"

has   "[B] 保留多选写法的机型行"     'CONFIG_TARGET_DEVICE_airoha_an7581_DEVICE_nokia_xg-040g-md-ubi=y' "$C"
has   "[B] MULTI_PROFILE 保留"       'CONFIG_TARGET_MULTI_PROFILE=y'                                     "$C"
has   "[B] PER_DEVICE_ROOTFS 保留"   'CONFIG_TARGET_PER_DEVICE_ROOTFS=y'                                 "$C"
has   "[B] 选中机型的 DEVICE_PACKAGES 没被丢" 'CONFIG_TARGET_DEVICE_PACKAGES_airoha_an7581_DEVICE_nokia_xg-040g-md-ubi="kmod-usb3"' "$C"
hasnt "[B] 单选写法的机型行没混进来" 'CONFIG_TARGET_airoha_an7581_DEVICE_nokia_xg-040g-md-ubi=y'          "$C"
notinlog "[B] 机型 id 没被拆错"      'airoha_an7581_DEVICE_nokia'                                       "$L"
notinlog "[B] 不误报机型不一致"      '不一致'                                                           "$L"

# ===========================================================================
# C. 底稿里只有 PER_DEVICE_ROOTFS（名字里有 _DEVICE_）→ 不能当机型
# ===========================================================================
cat > "$W/snapC" <<'EOF'
CONFIG_TARGET_airoha=y
CONFIG_TARGET_airoha_an7581=y
CONFIG_TARGET_PER_DEVICE_ROOTFS=y
CONFIG_PACKAGE_kmod-airoha-en7572=y
EOF
run_case C fiberhome_hg5382a "$W/snapC"
C="$W/C.config"; L="$W/C.log"

has   "[C] 机型回落到模板"          'CONFIG_TARGET_airoha_an7581_DEVICE_fiberhome_hg5382a=y' "$C"
notinlog "[C] 没把 ROOTFS 当机型"   'ROOTFS'                                                "$L"
notinlog "[C] 不误报机型不一致"     '不一致'                                                "$L"
hasnt "[C] 单选时不输出 PER_DEVICE_ROOTFS" 'CONFIG_TARGET_PER_DEVICE_ROOTFS=y'              "$C"

# ===========================================================================
# D. 底稿里明确关掉机型声明的驱动（来源 user）→ 保持关闭 + 告警，不硬补
#    同一个包在源码补充里也是 is not set，但底稿优先级更高，必须记成 user
# ===========================================================================
cat > "$W/snapD" <<'EOF'
CONFIG_TARGET_airoha=y
CONFIG_TARGET_airoha_an7581=y
CONFIG_TARGET_airoha_an7581_DEVICE_nokia_xg-040g-md-ubi=y
# CONFIG_PACKAGE_kmod-phy-maxlinear is not set
EOF
run_case D nokia_xg-040g-md-ubi "$W/snapD"
C="$W/D.config"; L="$W/D.log"

has    "[D] 底稿关的驱动保持关闭"   '# CONFIG_PACKAGE_kmod-phy-maxlinear is not set' "$C"
hasnt  "[D] 没硬补成 =y"            'CONFIG_PACKAGE_kmod-phy-maxlinear=y'            "$C"
inlog  "[D] 点出是底稿关的（T0）"   '机型声明的驱动在底稿里被明确关闭（T0）'          "$L"
inlog  "[D] 给了告警"               '::warning::T0 明确关闭的驱动'                    "$L"

# ===========================================================================
# E. 底稿没提、源码补充关掉机型声明的应用（来源 seed）→ 保持关闭，但要说清不是用户关的
# ===========================================================================
cat > "$W/snapE" <<'EOF'
CONFIG_TARGET_airoha=y
CONFIG_TARGET_airoha_an7581=y
CONFIG_TARGET_airoha_an7581_DEVICE_nokia_xg-040g-md-ubi=y
CONFIG_PACKAGE_luci-base=y
EOF
run_case E nokia_xg-040g-md-ubi "$W/snapE"
C="$W/E.config"; L="$W/E.log"

has    "[E] 源码补充关的应用保持关闭" '# CONFIG_PACKAGE_luci-app-argon is not set' "$C"
inlog  "[E] 说明是发行版默认"          '机型声明的应用在源码补充里是 is not set'    "$L"
notinlog "[E] 没说成「底稿明确关闭」"  '应用在底稿里被明确关闭'                    "$L"

# ===========================================================================
# F. 不固定底稿 + 未选机型（menuconfig 流程）：write-dotconfig 要调 gen-config，
#    把 target/subtarget 写进 .config 并 defconfig；不写 DEVICE_ 行（机型留给 menuconfig）
#    以前这里的条件是 NPKG>0 || P，P 为空且没插件时直接跳过，.config 空着，
#    defconfig / menuconfig 会落到仓库默认 target。
# ===========================================================================
python3 - "$W/app/config.json" <<'PY'
import json, sys
json.dump({"target": "airoha/an7581", "profile": "", "packages": []},
          open(sys.argv[1], 'w', encoding='utf-8'))
PY
rm -f "$W/app/openwrt/.config" /tmp/build-notes /tmp/config-error "$W/make-calls"
( cd "$W/app" && HAS_DOTCONFIG=false SCRIPTS_DIR="$SCRIPTS" PATH="$W/bin:$PATH" \
    MAKE_CALLS="$W/make-calls" bash "$SCRIPTS/write-dotconfig.sh" > "$W/F.log" 2>&1 )
rcF=$?
if [ "$rcF" -eq 0 ]; then ok "[F] 脚本正常结束（rc=0）"; else
  bad "[F] 退出码 $rcF"; sed -n '1,20p' "$W/F.log"; fi
cp "$W/app/openwrt/.config" "$W/F.config" 2>/dev/null || : > "$W/F.config"
C="$W/F.config"; L="$W/F.log"
has   "[F] 未选机型也写 target 行"     'CONFIG_TARGET_airoha=y'                 "$C"
has   "[F] 未选机型也写 subtarget 行"  'CONFIG_TARGET_airoha_an7581=y'          "$C"
hasnt "[F] 未选机型不写 DEVICE_ 行"    'DEVICE_'                                "$C"
hasnt "[F] 源码补充的 MULTI_PROFILE 被剥掉" 'CONFIG_TARGET_MULTI_PROFILE=y'     "$C"
inlog "[F] 说明是 menuconfig 流程"     '未选择机型（menuconfig 流程）'           "$L"
if [ -s "$W/make-calls" ]; then ok "[F] 调用了 defconfig"; else bad "[F] 没调用 defconfig"; fi

echo
echo "write-dotconfig: $pass 通过, $fail 失败"
[ "$fail" -eq 0 ]
