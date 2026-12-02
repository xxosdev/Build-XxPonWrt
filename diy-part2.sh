#!/bin/bash
# ================================================================
# diy-part2.sh —— 修改源码与追加自定义配置 (时区设置 + 注入公共插件 + 基础系统设置)
# 运行目录: ponwrt 源码根目录（加载 .config 之后，make defconfig 之前）
# ================================================================

echo "=========================================="
echo "执行自定义修改与注入公共配置 (diy-part2.sh)"
echo "=========================================="

# ---------------------------------------------------------
# 1. 基础系统设置：修改默认主机名、IP 和 WIFI 名称
# ---------------------------------------------------------
# sed -i 's/OpenWrt/PONWrt/g' package/base-files/files/bin/config_generate
# sed -i 's/192.168.1.1/192.168.2.1/g' package/base-files/files/bin/config_generate
# sed -i 's/ssid=OpenWrt/ssid=PONWrt_WIFI/g' package/kernel/mac80211/files/lib/wifi/mac80211.sh
# sed -i 's/ssid="OpenWrt"/ssid="PONWrt_WIFI"/g' package/kernel/mac80211/files/lib/wifi/mac80211.sh

# ---------------------------------------------------------
# 2. 修改 config_generate 的默认值
# ---------------------------------------------------------
CFG="package/base-files/files/bin/config_generate"
if [ -f "$CFG" ]; then
  sed -i "s/option timezone.*/option timezone 'CST-8'/" "$CFG"
  sed -i "s/option zonename.*/option zonename 'Asia\/Shanghai'/" "$CFG"
  echo "✅ config_generate 默认时区 -> CST-8 / Asia/Shanghai"
else
  echo "::warning::未找到 $CFG，跳过默认值修改"
fi

# ---------------------------------------------------------
# 3. uci-defaults：强制刷成中国时区 & 默认关闭 Lucky
# ---------------------------------------------------------
mkdir -p files/etc/uci-defaults

cat > files/etc/uci-defaults/99-timezone-cn <<'EOF'
#!/bin/sh
uci -q batch <<'UCI'
set system.@system[0].zonename='Asia/Shanghai'
set system.@system[0].timezone='CST-8'
commit system
UCI
exit 0
EOF
chmod +x files/etc/uci-defaults/99-timezone-cn

cat > files/etc/uci-defaults/99-disable-lucky <<'EOF'
#!/bin/sh
if [ -f "/etc/init.d/lucky" ]; then
    /etc/init.d/lucky disable
    /etc/init.d/lucky stop
fi
exit 0
EOF
chmod +x files/etc/uci-defaults/99-disable-lucky
echo "✅ uci-defaults 初始化脚本已写入"

# ---------------------------------------------------------
# 4. 补上亚洲时区数据库包
# ---------------------------------------------------------
if [ -f .config ]; then
  sed -i '/^CONFIG_PACKAGE_zoneinfo-asia=/d; /^# CONFIG_PACKAGE_zoneinfo-asia is not set/d' .config
  echo "CONFIG_PACKAGE_zoneinfo-asia=y    # 亚洲时区数据库" >> .config
fi

# CPU / WiFi 温度显示偏移 (-10°C)，PON 光模块温度保持原值
find package/ feeds/ files/ -type f \( -name "cpuinfo" -o -name "tempinfo" \) 2>/dev/null | while read -r f; do
  sed -i 's|printf("%.1f°C", [$]0 / 1000)|printf("%.1f°C", ($0 / 1000) - 10)|g' "$f"
done
# airoha SoC 状态 RPC 后端脚本 (luci.airoha_npu)
# 插件在 2026-11 换过温度变量名（temp_raw -> traw），sed 失配时不会报错，
# 编译照过、只有刷完看到温度没偏移才发现。改插件版本时对着源码核一遍这里。
find package/ feeds/ files/ -type f -name "luci.airoha_npu" 2>/dev/null | while read -r f; do
  sed -i 's|cpu_temp=$((traw / 1000))|cpu_temp=$(( (traw / 1000) - 10 ))|g' "$f"
done
echo "✅ 温度显示偏移 (-10°C)：CPU/WiFi"

# ---------------------------------------------------------
# 4.1 自定义概览页面版本显示与超链接 (LuCI Master 架构)
# ---------------------------------------------------------
SYS_JS=$(find feeds/ package/ -type f -name "10_system.js" 2>/dev/null | grep -E "status/include/10_system\.js" | head -n 1)
if [ -n "$SYS_JS" ] && [ -f "$SYS_JS" ]; then
  BUILD_DATE=$(date +"%Y.%m.%d")
  sed -i "s|.*_('Firmware Version').*|_('Firmware Version'), E('span', {}, [(L.isObject(boardinfo.release) ? boardinfo.release.description + ' / ' : '') + (luciversion \|\| '') + ' Build ${BUILD_DATE} by ', E('a', { 'href': '###', 'target': '_blank' }, 'Xx')]),|g" "$SYS_JS"
  echo "✅ 已向 $SYS_JS 注入编译日期与自定义超链接"
else
  echo "::warning::未找到 10_system.js，跳过版本信息修改"
fi

# ---------------------------------------------------------
# 4.2 将 Airoha 平台固件定义中的 wpad-openssl 替换为 wpad-mesh-openssl
# ---------------------------------------------------------
find target/linux/airoha/image/ -type f -name "*.mk" -exec sed -i 's/wpad-openssl/wpad-mesh-openssl/g' {} + 2>/dev/null || true
echo "✅ 已将 Airoha 目标设备底层 DEVICE_PACKAGES 中的 wpad-openssl 替换为 wpad-mesh-openssl"

# ---------------------------------------------------------
# 4.3 概览页「CPU 使用率（%）」行：显示 USR/SYS + 每核明细
#
#    ImmortalWrt 的 luci 把这一行的值写成
#      luci.getCPUUsage → popen('top -n1 | awk ...')，只有一个总占用率
#    这里把它改指到 files/sbin/cpuusage（随固件装到 /sbin/cpuusage）
# ---------------------------------------------------------
PATCH_CPUUSAGE="$(dirname "$0")/scripts/patch-luci-cpuusage.sh"
if [ ! -f "$PATCH_CPUUSAGE" ] && [ -n "${GITHUB_WORKSPACE:-}" ]; then
  PATCH_CPUUSAGE="$GITHUB_WORKSPACE/scripts/patch-luci-cpuusage.sh"
fi
if [ -f "$PATCH_CPUUSAGE" ]; then
  PONWRT_DIR=. bash "$PATCH_CPUUSAGE" || true
else
  echo "::warning::未找到 $PATCH_CPUUSAGE，跳过概览页 CPU 使用率行定制"
fi

# ---------------------------------------------------------
# 4.4 修复 kmod-usb-printer 编不进固件
#
#    usb.mk 里写的是 DEPENDS:=printer-support（无 + 也无 @），
#    但 feeds 中根本不存在 printer-support 这个包。
#    package-metadata.pl 会把它转成 "depends on PACKAGE_printer-support"，
#    该符号恒为 n → 包在 Kconfig 里被隐藏 →
#    CONFIG_PACKAGE_kmod-usb-printer=y 被 defconfig 静默丢弃（不报错）。
#    删掉这个空壳依赖即可，剩下只有 @USB_SUPPORT +kmod-usb-core。
#    只动 usb.mk 这一行，不碰 other.mk 里 kmod-lp 的同名依赖。
# ---------------------------------------------------------
USB_MK="package/kernel/linux/modules/usb.mk"
if [ -f "$USB_MK" ]; then
  sed -i 's/^  DEPENDS:=printer-support$/  DEPENDS:=/' "$USB_MK"
  if grep -q '^  DEPENDS:=printer-support$' "$USB_MK"; then
    echo "::warning::usb.mk 中 printer-support 依赖未能移除（上游缩进可能已变），kmod-usb-printer 可能仍编不进去"
  else
    echo "✅ 已移除 kmod-usb-printer 的无效依赖 printer-support"
  fi
else
  echo "::warning::未找到 $USB_MK，跳过 kmod-usb-printer 修复"
fi

# ---------------------------------------------------------
# 5. 下载预编译二进制核心 (Xray, Geoview, Sing-box, dae, daed)
# ---------------------------------------------------------
echo "📥 正在拉取官方预编译二进制文件与数据..."
mkdir -p files/usr/bin
mkdir -p files/usr/share/v2ray

# 5.1 拉取 Xray-core 及 Geo 数据
XRAY_URL=$(curl -s https://api.github.com/repos/XTLS/Xray-core/releases | grep "browser_download_url.*Xray-linux-arm64-v8a.zip" | head -n 1 | cut -d '"' -f 4)
if [ -n "$XRAY_URL" ]; then
  wget -qO /tmp/xray.zip "$XRAY_URL"
  unzip -qo /tmp/xray.zip xray -d files/usr/bin/
  chmod +x files/usr/bin/xray
  unzip -qo /tmp/xray.zip geoip.dat geosite.dat -d files/usr/share/v2ray/
  rm -f /tmp/xray.zip
  echo "✅ 最新版 Xray-core 及 Geo 数据已就绪"
fi

# 5.2 拉取 geoview
GEOVIEW_URL=$(curl -s https://api.github.com/repos/snowie2000/geoview/releases | grep "browser_download_url.*geoview-linux-arm64" | head -n 1 | cut -d '"' -f 4)
if [ -n "$GEOVIEW_URL" ]; then
  wget -qO files/usr/bin/geoview "$GEOVIEW_URL"
  chmod +x files/usr/bin/geoview
  echo "✅ geoview 已就绪"
fi

# 5.3 拉取 Sing-box 核心
#SINGBOX_URL=$(curl -s https://api.github.com/repos/SagerNet/sing-box/releases | grep "browser_download_url.*linux-arm64.tar.gz" | head -n 1 | cut -d '"' -f 4)
#[ -z "$SINGBOX_URL" ] && SINGBOX_URL=$(curl -s https://api.github.com/repos/SagerNet/sing-box/releases | grep "browser_download_url.*linux-arm64.tar.gz" | head -n 1 | cut -d '"' -f 4)
#if [ -n "$SINGBOX_URL" ]; then
#  wget -qO /tmp/singbox.tar.gz "$SINGBOX_URL"
#  tar -xzf /tmp/singbox.tar.gz -C /tmp/
#  mv /tmp/sing-box-*/sing-box files/usr/bin/
#  chmod +x files/usr/bin/sing-box
#  rm -rf /tmp/singbox* /tmp/sing-box*
#  echo "✅ 最新版 Sing-box 核心已就绪"
#fi

# 5.4 拉取 dae 和 daed 核心
#DAE_URL=$(curl -s https://api.github.com/repos/daeuniverse/dae/releases | grep "browser_download_url.*dae-linux-arm64.zip" | head -n 1 | cut -d '"' -f 4)
#if [ -n "$DAE_URL" ]; then
#  wget -qO /tmp/dae.zip "$DAE_URL"
#  mkdir -p /tmp/dae_ext && unzip -qo /tmp/dae.zip -d /tmp/dae_ext/
#  find /tmp/dae_ext -type f -exec mv {} files/usr/bin/dae \;
#  chmod +x files/usr/bin/dae
#  rm -rf /tmp/dae*
#  echo "✅ 最新版 dae 核心已就绪"
#fi

#DAED_URL=$(curl -s https://api.github.com/repos/daeuniverse/daed/releases | grep "browser_download_url.*daed-linux-arm64.zip" | head -n 1 | cut -d '"' -f 4)
#if [ -n "$DAED_URL" ]; then
#  wget -qO /tmp/daed.zip "$DAED_URL"
#  mkdir -p /tmp/daed_ext && unzip -qo /tmp/daed.zip -d /tmp/daed_ext/
#  find /tmp/daed_ext -type f -exec mv {} files/usr/bin/daed \;
#  chmod +x files/usr/bin/daed
#  rm -rf /tmp/daed*
#  echo "✅ 最新版 daed 核心已就绪"
#fi

# ---------------------------------------------------------
# 6. 【精细修复】铺路生成 kmod-xdp-sockets-diag 安装包
# ---------------------------------------------------------
#NETSUPPORT_MK="package/kernel/linux/modules/netsupport.mk"
#if [ -f "$NETSUPPORT_MK" ] && ! grep -q "xdp-sockets-diag" "$NETSUPPORT_MK"; then
#  cat >> "$NETSUPPORT_MK" << 'EOF'
#
#define KernelPackage/xdp-sockets-diag
#  SUBMENU:=$(NETWORK_SUPPORT_MENU)
#  TITLE:=PF_XDP sockets monitoring interface support
#  KCONFIG:=CONFIG_XDP_SOCKETS_DIAG
#  FILES:=$(LINUX_DIR)/net/xdp/xsk_diag.ko
#  AUTOLOAD:=$(call AutoLoad,31,xsk_diag)
#endef
#
#define KernelPackage/xdp-sockets-diag/description
# Support for PF_XDP sockets monitoring interface used by the ss tool and daed.
#endef
#
#$(eval $(call KernelPackage,xdp-sockets-diag))
#EOF
#fi

# 内核基础特性开启(=y)，让系统正常打包生成 kmod 安装包
for cfg in target/linux/airoha/config-* target/linux/generic/config-*; do
  if [ -f "$cfg" ]; then
    sed -i '/CONFIG_XDP_SOCKETS/d' "$cfg"
    echo "CONFIG_XDP_SOCKETS=y" >> "$cfg"
  fi
done

# ---------------------------------------------------------
# 6.5 保留 Homeproxy 面板，把 sing-box 核心移出固件
#
# 为什么要单独处理：/usr/bin/sing-box 是 Go 编出来的单文件，实测 56.6 MB，
# 而整块 squashfs 才 93 MB。面板本身只有 124 KB，留面板扔核心最划算。
#
# 只删二进制没用：luci-app-homeproxy 的 LUCI_DEPENDS 里有 +sing-box，
# LUCI_EXTRA_DEPENDS 还有版本约束，Kconfig 的 select 会把它强行选回 =y，
# 编出来的镜像里照样有那 56.6 MB。
#
# 想恢复：把下面两条 sed 注释掉，再打开第 7 节的 CONFIG_PACKAGE_sing-box=y。
# 想临时用：把对应架构的 sing-box 丢进 /usr/bin/ 并 chmod +x 即可
# （现在这版固件里就有一份，可以先 scp 出来存着）。
# ---------------------------------------------------------
HP_MK=$(find package/ feeds/ files/ -type f -path "*luci-app-homeproxy/Makefile" 2>/dev/null | head -n 1)
if [ -n "$HP_MK" ]; then
  # ① LUCI_DEPENDS 里的 +sing-box —— 必须整行删。这行末尾是续行符 \，
  #    只删内容留个空行，会把上一行的 \ 续行截断，后面的 +firewall4 会
  #    变成孤立命令，make 直接报错。
  sed -i '/^[[:space:]]*+sing-box[[:space:]]*\\$/d' "$HP_MK"
  # ② 版本约束也要摘，否则包元数据里仍写着 sing-box (>=1.15.0_alpha13-r2)，
  #    镜像装配时找不到依赖会失败。
  sed -i 's|^LUCI_EXTRA_DEPENDS:=.*|# LUCI_EXTRA_DEPENDS:=sing-box (>=1.15.0_alpha13-r2)   # 核心不进固件|' "$HP_MK"

  # 门禁：没摘干净的话，编译**不会报错**，只是 56.6 MB 又悄悄回到镜像里，
  # 刷完才发现体积没降。所以这里不看某一行长什么样，而是把「还剩下的、
  # 非注释的 sing-box 字样」全部找出来 —— 上游哪天把依赖挪到行内
  # （+luci-base +sing-box +firewall4 一行写完），整行删也会失配。
  LEFT=$(grep -n 'sing-box' "$HP_MK" 2>/dev/null | grep -v ':[[:space:]]*#' || true)
  if [ -n "$LEFT" ]; then
    echo "::error::luci-app-homeproxy 里还有 sing-box 依赖没摘干净（上游改写法了？）"
    echo "$LEFT"
    exit 1
  fi
  echo "✅ Homeproxy 面板保留，sing-box 核心依赖已摘除"
fi

# ---------------------------------------------------------
# 7. 向 .config 强制注入公共的软件包配置
# ---------------------------------------------------------
if [ -f .config ]; then
  # 清除干扰
  sed -i '/CONFIG_PACKAGE_geoview/d' .config
  sed -i '/CONFIG_PACKAGE_v2ray-plugin/d' .config
  sed -i '/CONFIG_PACKAGE_xray-core/d' .config
  # sing-box 核心不进固件（56.6 MB，见 6.5 节）；基座 config 若带回来也清掉
  sed -i '/CONFIG_PACKAGE_sing-box/d' .config
  sed -i '/CONFIG_PACKAGE_dae=/d' .config
  sed -i '/CONFIG_PACKAGE_daed=/d' .config
  # 彻底清除基座与机型配置中遗留的普通 wpad，防止与 mesh 版互斥冲突
  sed -i '/CONFIG_PACKAGE_wpad-openssl/d' .config
  sed -i '/CONFIG_PACKAGE_wpad-mesh-openssl/d' .config
  sed -i '/CONFIG_PACKAGE_socat/d' .config
  # honk 暂停编译；WireGuard / GRE 基座里是 is not set，先清掉再统一注入
  sed -i '/CONFIG_PACKAGE_honk/d; /CONFIG_PACKAGE_luci-app-honk/d' .config
  sed -i '/CONFIG_PACKAGE_luci-proto-wireguard/d; /CONFIG_PACKAGE_wireguard-tools/d' .config
  sed -i '/CONFIG_PACKAGE_luci-proto-gre/d; /CONFIG_PACKAGE_gre[ =]/d' .config
  sed -i '/CONFIG_PACKAGE_kmod-gre[ =]/d; /CONFIG_PACKAGE_kmod-gre6[ =]/d' .config
  # USB 网络共享 / iPhone 网络共享：基座里多为 is not set，先清掉再统一注入
  sed -i '/CONFIG_PACKAGE_kmod-usb-net[ =]/d' .config
  sed -i '/CONFIG_PACKAGE_kmod-usb-net-cdc-ether/d; /CONFIG_PACKAGE_kmod-usb-net-cdc-ncm/d' .config
  sed -i '/CONFIG_PACKAGE_kmod-usb-net-rndis/d; /CONFIG_PACKAGE_kmod-usb-net-ipheth/d' .config
  # libimobiledevice 前缀匹配会连带清掉 libimobiledevice-utils
  sed -i '/CONFIG_PACKAGE_usbmuxd/d; /CONFIG_PACKAGE_libimobiledevice/d' .config
  # USB 打印机驱动 / XDP 套接字诊断：kmod-usb-net 的前缀匹配不到，单独清
  sed -i '/CONFIG_PACKAGE_kmod-usb-printer/d' .config
  sed -i '/CONFIG_PACKAGE_kmod-xdp-sockets-diag/d' .config
  sed -i '/^CONFIG_KERNEL_XDP_SOCKETS/d; /^# CONFIG_KERNEL_XDP_SOCKETS is not set/d' .config

  cat >> .config <<EOF

# ========================
# 强制注入的公共插件配置
# ========================

# --- 802.11s Mesh 组网管理界面 (luci-app-mesh) 及漫游协同组件 ---
# CONFIG_PACKAGE_luci-app-mesh=y
# CONFIG_PACKAGE_luci-proto-batman-adv=y
# CONFIG_PACKAGE_dawn=y
# CONFIG_PACKAGE_umdns=y

# --- 无线 Mesh 认证与 802.11s / BATMAN-Advanced 组网核心 ---
# CONFIG_PACKAGE_wpad-mesh-openssl=y
# CONFIG_PACKAGE_kmod-batman-adv=y
# CONFIG_PACKAGE_batctl=y

# --- EasyTier 组网 (界面 + 核心本体) ---
CONFIG_PACKAGE_luci-app-easytier=y
CONFIG_PACKAGE_easytier=y

# --- DDNS-GO 动态域名解析 (界面 + 核心本体) ---
CONFIG_PACKAGE_luci-app-ddns-go=y
CONFIG_PACKAGE_ddns-go=y

CONFIG_PACKAGE_luci-theme-aurora=y
CONFIG_PACKAGE_luci-app-lucky=y
CONFIG_PACKAGE_luci-app-homeproxy=y
# sing-box 核心不进固件：见 6.5 节（依赖已摘、二进制不装）；要用时放到 /usr/bin/

# --- Honk 引擎及其依赖 (上游资产未发布，暂停；恢复时去掉下面两行注释) ---
#CONFIG_PACKAGE_honk=y
#CONFIG_PACKAGE_luci-app-honk=y
CONFIG_PACKAGE_ip-full=y
CONFIG_PACKAGE_ca-bundle=y
CONFIG_PACKAGE_kmod-nft-queue=y
CONFIG_PACKAGE_kmod-sched-core=y
CONFIG_PACKAGE_kmod-sched-bpf=y
CONFIG_PACKAGE_kmod-veth=y
CONFIG_PACKAGE_kmod-nft-tproxy=y

# --- 内核 eBPF / BTF 基础能力支持 ---
CONFIG_KERNEL_BPF_EVENTS=y
CONFIG_BPF_TOOLCHAIN=y
CONFIG_KERNEL_DEBUG_INFO=y
CONFIG_KERNEL_DEBUG_INFO_BTF=y

# --- 新增: Honk 引擎 ---
#CONFIG_PACKAGE_honk=y
#CONFIG_PACKAGE_luci-app-honk=y
#CONFIG_PACKAGE_ip-full=y

CONFIG_PACKAGE_luci-app-filemanager=y
CONFIG_PACKAGE_pbr=y
CONFIG_PACKAGE_luci-app-pbr=y
CONFIG_PACKAGE_vlmcsd=y
CONFIG_PACKAGE_luci-app-vlmcsd=y
CONFIG_PACKAGE_etherwake=y
CONFIG_PACKAGE_luci-app-wol=y
CONFIG_PACKAGE_ttyd=y
CONFIG_PACKAGE_luci-app-ttyd=y

# --- socat 网络转发 ---
CONFIG_PACKAGE_socat=y

CONFIG_PACKAGE_kmod-nft-queue=y

# --- Daede (外挂版) ---
#CONFIG_PACKAGE_kmod-xdp-sockets-diag=y
#CONFIG_PACKAGE_luci-app-daede=y
#CONFIG_PACKAGE_ca-bundle=y
#CONFIG_PACKAGE_kmod-nft-tproxy=y
#CONFIG_PACKAGE_kmod-sched-bpf=y
#CONFIG_PACKAGE_kmod-sched-core=y
#CONFIG_PACKAGE_kmod-veth=y
#CONFIG_KERNEL_BPF_EVENTS=y
#CONFIG_BPF_TOOLCHAIN=y
#CONFIG_KERNEL_DEBUG_INFO=y
#CONFIG_KERNEL_DEBUG_INFO_BTF=y

CONFIG_PACKAGE_samba4-server=y
CONFIG_PACKAGE_samba4-libs=y
CONFIG_PACKAGE_luci-app-samba4=y
CONFIG_PACKAGE_luci-i18n-samba4-zh-cn=y
CONFIG_PACKAGE_wsdd2=y

CONFIG_PACKAGE_miniupnpd=y
CONFIG_PACKAGE_luci-app-upnp=y
CONFIG_PACKAGE_luci-i18n-upnp-zh-cn=y
CONFIG_MINIUPNPD_PCP_PEER=y

CONFIG_PACKAGE_luci-app-passwall2=y
CONFIG_PACKAGE_v2ray-geoip=y
CONFIG_PACKAGE_v2ray-geosite=y

# --- WireGuard / GRE 隧道 ---
CONFIG_PACKAGE_luci-proto-wireguard=y
CONFIG_PACKAGE_luci-proto-gre=y
CONFIG_PACKAGE_kmod-gre=y
CONFIG_PACKAGE_kmod-gre6=y

# --- USB 网络共享 (Android RNDIS / CDC-ECM / CDC-NCM) ---
CONFIG_PACKAGE_kmod-usb-net=y
CONFIG_PACKAGE_kmod-usb-net-cdc-ether=y
CONFIG_PACKAGE_kmod-usb-net-cdc-ncm=y
CONFIG_PACKAGE_kmod-usb-net-rndis=y

# --- iPhone 网络共享与设备通信 ---
CONFIG_PACKAGE_kmod-usb-net-ipheth=y
CONFIG_PACKAGE_usbmuxd=y
CONFIG_PACKAGE_libimobiledevice=y
CONFIG_PACKAGE_libimobiledevice-utils=y

# --- USB 打印机驱动 (在线装 p910nd 的前置，usblp -> /dev/usb/lp0) ---
CONFIG_PACKAGE_kmod-usb-printer=y

# --- PF_XDP 套接字诊断 (供在线安装 dae 时满足依赖) ---
CONFIG_KERNEL_XDP_SOCKETS=y
CONFIG_PACKAGE_kmod-xdp-sockets-diag=y

EOF
  echo "✅ 公共软件包及配置已注入 .config"
fi

echo "🎉 diy-part2.sh 执行完毕"

# =============================================================================
# [BLOCK-01] PPE 每流硬件统计
# -----------------------------------------------------------------------------
# 做什么：打开内核每流统计槽（FLOW_STATS）+ 打 996 探针补丁
# 为什么：AN7581 在 991 直编补丁下 stats_update 被 `&& npu` 短路，统计恒 0；
#        996 让 7581 先请 NPU 编程 PPE，失败原路回退到直编
# 命名史：本探针原名 992-*，与 ponwrt 源码自带的
#        992-net-airoha-wed-fix-6.18.60-adaptations.patch 撞号，2026-11-30 改为 996-*。
#        撞号后果很实在：源码那个 992 当然没有回退分支，门禁按 992-* 去 glob
#        就会抓到它并误报「缺回退分支」。改号后两边各归各位。
# 副作用：PPE SRAM 流表 8192 → 4096/颗（每流统计槽占用另一半 SRAM）
# 关闭：BLOCK_01_PPE_STATS_ENABLE=false，或本行到 [BLOCK-01 END] 全部加 #
# 回滚：删本块 + 删 features/ppe-stats/ 目录
# =============================================================================
BLOCK_01_PPE_STATS_ENABLE=true

if [ "$BLOCK_01_PPE_STATS_ENABLE" = "true" ]; then
  echo "==== [BLOCK-01] PPE 每流统计 ===="

  # ---- 1.1 内核：每流统计槽 --------------------------------------------
  # Kconfig 依赖 NET_AIROHA + NET_AIROHA_NPU（两者在 an7581 config 里都已是 y）。
  # 只能改 target 的 config-6.18，不能只写 .config —— 内核配置由该文件在
  # 编译期合并生成（pbs05/ponwrt 的 diy-ponwrt-full-2.sh 同款做法）。
  for SOC_C in an7581 an7583; do
    KC="target/linux/airoha/${SOC_C}/config-6.18"
    [ -f "$KC" ] || continue
    sed -i 's/^# CONFIG_NET_AIROHA_FLOW_STATS is not set$/CONFIG_NET_AIROHA_FLOW_STATS=y/' "$KC"
    grep -q '^CONFIG_NET_AIROHA_FLOW_STATS=y' "$KC" \
      || echo 'CONFIG_NET_AIROHA_FLOW_STATS=y' >> "$KC"
    grep -q '^CONFIG_NET_AIROHA_FLOW_STATS=y' "$KC" \
      && echo "  ok  $SOC_C FLOW_STATS=y" || echo "  ::error::$SOC_C FLOW_STATS 打开失败"
  done

  # ---- 1.2 驱动补丁 P0：7581 先试 NPU 编程 PPE（失败原路回退）----------
  # 为什么上：991 把 7581 定成「CPU 直编 PPE」，于是 eth->npu 恒为 NULL，
  #   foe_commit_entry 里 `if (!rx_wlan && npu)` 短路、foe_entry_get_stats 恒 0
  #   —— 每流硬件统计拿不到。NPU 才是 PPE stats 队列的持有者，所以先请它编程。
  # 为什么不怕：任一环节失败就落到下面的直编分支，eth->npu 保持 NULL，
  #   表项 PSE_PORT 不变（不会把包导向没人收的 AC 口），转发与今天完全一致。
  #   唯一副作用：SRAM 数据条目 8192 → 4096/颗（统计槽占另一半）。
  # 判读：刷完看 dmesg 里的 "NPU path OK" / "NPU path failed"，
  #   再看 /sys/kernel/debug/ppe/config 的 npu_attached。
  # 关闭：BLOCK_01_APPLY_PATCH=false（991 还在，只是不加探针）
  BLOCK_01_APPLY_PATCH=true
  if [ "$BLOCK_01_APPLY_PATCH" = "true" ]; then
    PDIR="target/linux/airoha/patches-6.18"
    P0="$GITHUB_WORKSPACE/features/ppe-stats/patches/996-net-airoha-ppe-npu-path-probe-for-AN7581.patch"
    if [ ! -f "$P0" ]; then
      echo "::error::BLOCK_01_APPLY_PATCH=true 但找不到 $P0"
      exit 1
    fi
    # 996 依赖 991 提供的 airoha_ppe_use_cpu_init() 和 hw_initialized 字段。
    # 991 现由 ponwrt 源码内置（22242b0），不再由 CI 注入；这里只做存在性校验。
    if ! grep -qs "airoha_ppe_use_cpu_init" "$PDIR"/991-*.patch; then
      echo "::error::$PDIR 里没有 991（源码被回退了？），996 无处可打"
      exit 1
    fi
    # 序号撞车防线：源码自带 992-net-airoha-wed-fix-6.18.60-adaptations.patch，
    # 本探针改名 996 就是为了避免两个 992-* 同时进 quilt 目录。
    if [ -f "$PDIR/992-net-airoha-ppe-npu-path-probe-for-AN7581.patch" ]; then
      echo "::error::$PDIR 里残留旧名 992 探针（会与源码 992 撞号），请删除后重跑"
      exit 1
    fi
    mkdir -p "$PDIR"
    cp "$P0" "$PDIR/"
    # 自检「失败原路回退」这个前提还在，否则探针一挂就是断网而不是退化
    grep -qs "fallback to CPU direct init" "$PDIR"/996-*.patch \
      && echo "  ok  996 探针补丁已就位（带回退分支）" \
      || { echo "::error::996 补丁缺回退分支，拒绝编译"; exit 1; }
  fi

  echo "==== [BLOCK-01] 完成 ===="
fi
# ------------------------------ [BLOCK-01 END] -------------------------------

# =============================================================================
# [BLOCK-02b] 把 luci-app-oaf-lite 选进固件
# -----------------------------------------------------------------------------
# 放哪儿：diy-part2.sh 末尾（必须在 make defconfig 之前）
# 依赖：BLOCK-02a 已把包 clone 到 package/custom/luci-app-oaf-lite
# 关闭：BLOCK_02_PKG_ENABLE=false，或本行到 [BLOCK-02b END] 全部加 #
# 说明：包依赖（luci-compat/luci-lib-jsonc/luci-lib-nixio/libuci-lua/lua/
#       conntrack）由 DEPENDS 自动解析，这里只显式兜 luci-compat
# =============================================================================
BLOCK_02_PKG_ENABLE=true

if [ "$BLOCK_02_PKG_ENABLE" = "true" ]; then
  echo "==== [BLOCK-02b] 选中 luci-app-oaf-lite ===="
  if [ -d "package/custom/luci-app-oaf-lite" ]; then
    sed -i '/^# CONFIG_PACKAGE_luci-app-oaf-lite is not set$/d' .config
    grep -q '^CONFIG_PACKAGE_luci-app-oaf-lite=y' .config \
      || echo 'CONFIG_PACKAGE_luci-app-oaf-lite=y' >> .config
    grep -q '^CONFIG_PACKAGE_luci-compat=y' .config \
      || echo 'CONFIG_PACKAGE_luci-compat=y' >> .config
    echo "  ok  luci-app-oaf-lite + luci-compat"
  else
    echo "::error::package/custom/luci-app-oaf-lite 不存在（BLOCK-02a 没跑？）"
    exit 1
  fi
fi
# ----------------------------- [BLOCK-02b END] -------------------------------

# =============================================================================
# [BLOCK-03] HG5585F QDMA 硬件转发缓冲（临时验证）
# -----------------------------------------------------------------------------
# 做什么：给 FiberHome HG5585F（CU/CT 共用 common.dtsi）补 qdma0-buf / qdma1-buf
#         保留区，并绑到 &eth，使描述符从驱动默认 2048/引擎 提到 4096/引擎。
# 依据：上游 v6.18 drivers/net/ethernet/airoha/airoha_eth.c 的
#         airoha_qdma_init_hfwd_queues()：默认 num_desc = HW_DSCP_NUM (2048)，
#         若 DTS 的 memory-region-names 里有 "qdma%d-buf"，则
#         num_desc = div_u64(rmem->size, buf_size)，
#         buf_size = QDMA0 2048 / QDMA1 1024 → 8 MiB + 4 MiB = 4096/引擎。
# 地址依据：本机 /proc/iomem 实测两块区间落在 System RAM 内且空闲，
#         且都低于内核解压窗 0x8a000000（0x87800000 / 0x89400000）。
# 关闭：BLOCK_03_QDMA_BUF_ENABLE=false，或本行到 [BLOCK-03 END] 全部加 #
# 回滚：删本块即可；源码树每次 CI 重新 clone，无残留
# 性质：临时验证段。验证通过后应上移到 ponwrt 源码仓库，并删除本块。
# =============================================================================
BLOCK_03_QDMA_BUF_ENABLE=true

if [ "$BLOCK_03_QDMA_BUF_ENABLE" = "true" ]; then
  echo "==== [BLOCK-03] 注入 HG5585F QDMA 保留区 ===="

  QDMA_DTSI="target/linux/airoha/dts/an7581-fiberhome-hg5585f-common.dtsi"

  if [ ! -f "$QDMA_DTSI" ]; then
    echo "::error::找不到 $QDMA_DTSI（ponwrt 板级文件改名了？）"
    exit 1
  fi

  python3 - "$QDMA_DTSI" <<'PYEOF'
import sys

path = sys.argv[1]
# newline="" 保留原始行尾，避免在 Windows 上被转成 CRLF（CI 是 Linux，但不留这种不确定性）
src = open(path, encoding="utf-8", newline="").read()

if "qdma0-buf" in src:
    print("  ok  已有 qdma 保留区，跳过（幂等）")
    sys.exit(0)

NPU_ANCHOR = '&npu {\n\tstatus = "okay";\n};'
ETH_ANCHOR = '&eth {\n\tstatus = "okay";\n};'

if NPU_ANCHOR not in src:
    print("::error::未找到 &npu { status = \"okay\"; } 锚点，DTS 结构已变", file=sys.stderr)
    sys.exit(1)
if ETH_ANCHOR not in src:
    print("::error::未找到 &eth { status = \"okay\"; } 锚点，DTS 结构已变", file=sys.stderr)
    sys.exit(1)

QDMA_BLOCK = '''/*
 * QDMA hardware-forwarding buffer profile, aligned with ZNXT ZN515XG-D.
 * 4096 descriptors per engine: QDMA0 buf_size 2048 B -> 8 MiB,
 * QDMA1 buf_size 1024 B -> 4 MiB. Placed below the kernel decompression
 * window (0x8a000000) and clear of npu-pkt / npu-ba / npu-binary.
 * Parent node's #address-cells/#size-cells/ranges come from
 * an7581-npu-mt7916-wlan.dtsi (already included at the top of this file).
 */
&{/reserved-memory} {
	qdma0_buf: qdma0-buf@87000000 {
		no-map;
		reg = <0x0 0x87000000 0x0 0x800000>;
	};

	qdma1_buf: qdma1-buf@89000000 {
		no-map;
		reg = <0x0 0x89000000 0x0 0x400000>;
	};
};'''

ETH_NEW = '''&eth {
\tstatus = "okay";
\tmemory-region = <&qdma0_buf>, <&qdma1_buf>;
\tmemory-region-names = "qdma0-buf", "qdma1-buf";
};'''

src = src.replace(ETH_ANCHOR, ETH_NEW, 1)
src = src.replace(NPU_ANCHOR, NPU_ANCHOR + "\n\n" + QDMA_BLOCK, 1)
open(path, "w", encoding="utf-8", newline="").write(src)
print("  ok  qdma0-buf(8MiB@0x87000000) + qdma1-buf(4MiB@0x89000000) 已注入，&eth 已绑定")
PYEOF

  if [ $? -ne 0 ]; then
    echo "::error::QDMA 保留区注入失败，拒绝编译"
    exit 1
  fi

  # 自检：两个改动点必须都在，否则说明写入没生效
  grep -q 'qdma0-buf@87000000' "$QDMA_DTSI" \
    && echo "  ok  保留区节点已就位" \
    || { echo "::error::保留区节点写入失败"; exit 1; }
  grep -q 'memory-region-names = "qdma0-buf", "qdma1-buf"' "$QDMA_DTSI" \
    && echo "  ok  &eth memory-region 绑定已就位" \
    || { echo "::error::&eth 绑定写入失败"; exit 1; }

  echo "==== [BLOCK-03] 完成 ===="
fi
# ------------------------------ [BLOCK-03 END] -------------------------------

# =============================================================================
# [BLOCK-04] MT7916 98K 双核 5 GHz RX 路径（WiFi 上行瓶颈修复，临时验证）
# -----------------------------------------------------------------------------
# 做什么：把 995-02 补丁塞进 patches-6.18，让 NPU 在初始化 reserved-memory 之后
#         向固件发 WLAN_FUNC_SET_WAIT_FAST_FLAG=1（SET 处理器 17），
#         启动 98K 固件里 npu_offload_5G_2 那个第二级 5 GHz RX（core 2）。
# 解决什么：npu_enable=1 时 WiFi 上行被 98K RX-only 单核路径卡在 370~470 Mbit/s，
#         与 QDMA 描述符数量无关（BLOCK-03 已排除）。这正是「测速上不去」的原因。
# 副作用：固件有模块参数，`airoha_npu.wifi_fast_flag=0` 可退回单核行为。
# 依赖：994（提供 npu->mt7916_rx_only）、995-net（mailbox 顺序）、
#       WLAN_FUNC_SET_WAIT_FAST_FLAG 在 include/linux/soc/airoha/airoha_offload.h。
# 关闭：BLOCK_04_NPU_FAST_FLAG=false，或本行到 [BLOCK-04 END] 全部加 #
# 回滚：删本块 + 删 features/npu-fast-flag/
# 性质：临时验证段。验证通过后应上移到 ponwrt 源码仓库，并删除本块。
# 来源：Enceka/ponwrt wifi/custom-instructions 的 ee1c06ed6
# =============================================================================
BLOCK_04_NPU_FAST_FLAG=true

if [ "$BLOCK_04_NPU_FAST_FLAG" = "true" ]; then
  echo "==== [BLOCK-04] 打开 MT7916 双核 5 GHz RX ===="

  PDIR="target/linux/airoha/patches-6.18"
  P0="$GITHUB_WORKSPACE/features/npu-fast-flag/patches/995-02-net-airoha-npu-start-the-mt7916-dual-core-5ghz-rx.patch"

  if [ ! -f "$P0" ]; then
    echo "::error::BLOCK_04_NPU_FAST_FLAG=true 但找不到 $P0"
    exit 1
  fi

  # 994 提供 npu->mt7916_rx_only，缺了它补丁编不过
  if ! grep -qs "mt7916_rx_only" "$PDIR"/994-*.patch; then
    echo "::error::$PDIR 里没有 994（mt7916_rx_only 缺失），995-02 无处可落"
    exit 1
  fi
  # mailbox 顺序修复在 995-net，缺了它 NPU 初始化可能 100ms 超时
  if ! ls "$PDIR"/995-*.patch >/dev/null 2>&1; then
    echo "::error::$PDIR 里没有 995-net（mailbox 顺序），995-02 依赖它"
    exit 1
  fi
  # 撞号防线：同名前缀只允许一份
  if [ -f "$PDIR/995-02-net-airoha-npu-start-the-mt7916-dual-core-5ghz-rx.patch" ]; then
    echo "  ok  995-02 已就位，跳过"
  else
    mkdir -p "$PDIR"
    cp "$P0" "$PDIR/"
    echo "  ok  995-02 已放入 $PDIR"
  fi

  # 自检：补丁内容必须真的发这个 flag，否则等于没改
  grep -qs "WLAN_FUNC_SET_WAIT_FAST_FLAG" "$PDIR"/995-02-*.patch \
    && echo "  ok  995-02 含 WLAN_FUNC_SET_WAIT_FAST_FLAG" \
    || { echo "::error::995-02 补丁内容不对，拒绝编译"; exit 1; }

  echo "==== [BLOCK-04] 完成 ===="
fi
# ------------------------------ [BLOCK-04 END] -------------------------------
