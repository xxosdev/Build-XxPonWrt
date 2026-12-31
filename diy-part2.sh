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
# 3. uci-defaults：强制刷成中国时区、默认主题 XxStyle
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

# Lucky 已注释关闭，不再需要禁用脚本；恢复 Lucky 时取消下面注释
# cat > files/etc/uci-defaults/99-disable-lucky <<'EOF'
# #!/bin/sh
# if [ -f "/etc/init.d/lucky" ]; then
#     /etc/init.d/lucky disable
#     /etc/init.d/lucky stop
# fi
# exit 0
# EOF
# chmod +x files/etc/uci-defaults/99-disable-lucky

# 默认主题：XxStyle（仅首次启动/新刷机时写入，之后用户可自由切换）
cat > files/etc/uci-defaults/99-default-xxstyle <<'EOF'
#!/bin/sh
if [ -d /www/luci-static/xxstyle ]; then
    uci -q set luci.themes.XxStyle='/luci-static/xxstyle'
    uci -q set luci.main.mediaurlbase='/luci-static/xxstyle'
    uci commit luci
fi
exit 0
EOF
chmod +x files/etc/uci-defaults/99-default-xxstyle
echo "✅ uci-defaults 初始化脚本已写入"

# ---------------------------------------------------------
# 4. 补上亚洲时区数据库包
# ---------------------------------------------------------
if [ -f .config ]; then
  sed -i '/^CONFIG_PACKAGE_zoneinfo-asia=/d; /^# CONFIG_PACKAGE_zoneinfo-asia is not set/d' .config
  echo "CONFIG_PACKAGE_zoneinfo-asia=y    # 亚洲时区数据库" >> .config
fi

# CPU / WiFi 温度显示偏移 (-10°C)，PON 光模块温度保持原值
# 已暂停：需要恢复时取消下面整段注释
# find package/ feeds/ files/ -type f \( -name "cpuinfo" -o -name "tempinfo" \) 2>/dev/null | while read -r f; do
#   sed -i 's|printf("%.1f°C", [$]0 / 1000)|printf("%.1f°C", ($0 / 1000) - 10)|g' "$f"
# done
# # airoha SoC 状态 RPC 后端脚本 (luci.airoha_npu)
# # 插件换过温度变量名（temp_raw -> traw -> temp_raw），sed 失配时不会报错，
# # 编译照过、只有刷完看到温度没偏移才发现。改插件版本时对着源码核一遍这里。
# find package/ feeds/ files/ -type f -name "luci.airoha_npu" 2>/dev/null | while read -r f; do
#   sed -i -e 's|cpu_temp=$((traw / 1000))|cpu_temp=$(( (traw / 1000) - 10 ))|g' \
#          -e 's|cpu_temp=$((temp_raw / 1000))|cpu_temp=$(( (temp_raw / 1000) - 10 ))|g' "$f"
# done
# echo "✅ 温度显示偏移 (-10°C)：CPU/WiFi"

# ---------------------------------------------------------
# 4.1 自定义概览页面版本显示与超链接 (LuCI Master 架构)
# ---------------------------------------------------------
SYS_JS=$(find feeds/ package/ -type f -name "10_system.js" 2>/dev/null | grep -E "status/include/10_system\.js" | head -n 1)
if [ -n "$SYS_JS" ] && [ -f "$SYS_JS" ]; then
  BUILD_DATE=$(date +"R%y.%m.%d")
  sed -i "s|.*_('Firmware Version').*|_('Firmware Version'), E('span', {}, [(L.isObject(boardinfo.release) ? boardinfo.release.description + ' / ' : '') + (luciversion \|\| '') + ' Build ${BUILD_DATE} By ', E('a', { 'href': 'https://github.com/xxxpush/xxwrt', 'target': '_blank' }, 'Xx')]),|g" "$SYS_JS"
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
# 7. 向 .config 强制注入公共的软件包配置
# ---------------------------------------------------------
if [ -f .config ]; then
  # 清除干扰
  sed -i '/CONFIG_PACKAGE_geoview/d' .config
  sed -i '/CONFIG_PACKAGE_v2ray-plugin/d' .config
  sed -i '/CONFIG_PACKAGE_xray-core/d' .config
  # sed -i '/CONFIG_PACKAGE_sing-box/d' .config  # 已转为源码编译，不再删除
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
CONFIG_PACKAGE_luci-theme-xxstyle=y
CONFIG_PACKAGE_luci-app-xxstyle=y
CONFIG_PACKAGE_xxstyle-data=y
CONFIG_PACKAGE_xxstyle-stun=y
# CONFIG_PACKAGE_luci-app-lucky=y
CONFIG_PACKAGE_luci-app-lumen=y
CONFIG_PACKAGE_luci-app-homeproxy=y
CONFIG_PACKAGE_sing-box=y

# --- ZMesh（主控端 + LuCI + 子节点代理）---
CONFIG_PACKAGE_zmeshd=y
CONFIG_PACKAGE_zmeshd-ir=y
CONFIG_PACKAGE_zmesh-ctl=y
CONFIG_PACKAGE_luci-app-zmesh=y
CONFIG_PACKAGE_zmesh-agent=y
CONFIG_ZMESH_BUILD_FULL=y
CONFIG_ZMESH_ENABLE_DLOPEN=y
CONFIG_ZMESH_BUILTIN_XXEASYMESH=y
CONFIG_ZMESH_AGENT_MOD_ZWRT=y
# CONFIG_ZMESH_AGENT_MOD_QWRT is not set
CONFIG_PACKAGE_ip-bridge=y
CONFIG_PACKAGE_rpcd-mod-ucode=y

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
