#!/usr/bin/env bash

# ==========================================
# 阿里云 / Cloudflare IPv6 DDNS 一键部署安装脚本
# ==========================================

GREEN="\033[32m"
RED="\033[31m"
YELLOW="\033[33m"
PLAIN="\033[0m"

# 1. 检查 root 权限
if [ "$EUID" -ne 0 ]; then
    echo -e "${RED}错误：请使用 root 权限运行此脚本！${PLAIN}"
    exit 1
fi

echo -e "${GREEN}================================================${PLAIN}"
echo -e "${GREEN}  开始部署 阿里云 / Cloudflare IPv6 DDNS 服务   ${PLAIN}"
echo -e "${GREEN}================================================${PLAIN}"

# ------------------------------------------
# 步骤 1：检查并安装系统与 Python 依赖
# ------------------------------------------
echo -e "\n${YELLOW}[1/6] 正在检查依赖软件...${PLAIN}"

if command -v apt-get &>/dev/null; then
    PM="apt-get"
elif command -v dnf &>/dev/null; then
    PM="dnf"
elif command -v yum &>/dev/null; then
    PM="yum"
else
    echo -e "${RED}未识别的包管理器，请手动安装 python3 和 pip3！${PLAIN}"
    exit 1
fi

if ! command -v python3 &>/dev/null || ! command -v pip3 &>/dev/null || ! command -v ip &>/dev/null; then
    echo -e "正在补全基础环境 (python3, pip3, iproute2, cron)..."
    $PM update -y
    $PM install -y python3 python3-pip iproute2 cron || $PM install -y python3 python3-pip iproute crontabs || $PM install -y python3 python3-pip iproute2
fi

echo -e "${GREEN}✓ 基础依赖检查完成！${PLAIN}"

# ------------------------------------------
# 步骤 2：检查网卡环境与交互选择 (修复未检测到时的退路)
# ------------------------------------------
echo -e "\n${YELLOW}[2/6] 正在扫描具备公网 IPv6 的网卡...${PLAIN}"

# 单行输出的第二列是网卡名，行末可能是 dynamic、temporary 等地址标志。
mapfile -t IF_LIST < <(ip -o -6 addr show scope global | awk '$3 == "inet6" && $4 ~ /^[23]/ { sub(/@.*/, "", $2); print $2 }' | sort -u)

SELECTED_IF=""

if [ ${#IF_LIST[@]} -eq 0 ]; then
    echo -e "${RED}警告：系统未自动匹配到 2xxx/3xxx 开头的公网 IPv6 地址！${PLAIN}"
    echo -e "可能当前网卡尚未获取到公网 IPv6，或使用非标准前缀。"
    echo -e "以下为系统检测到的所有本地物理网卡："
    
    # 获取系统所有非 loopback 网卡
    mapfile -t ALL_IFS < <(ip -o link show | awk -F': ' '{sub(/@.*/, "", $2); if ($2 != "lo") print $2}')
    for i in "${!ALL_IFS[@]}"; do
        echo -e "  $((i+1))) ${ALL_IFS[$i]}"
    done

    while [ -z "$SELECTED_IF" ]; do
        read -rp "请选择序号或直接输入网卡名称 (如 ens32/eth0): " INPUT_IF < /dev/tty
        if [[ "$INPUT_IF" =~ ^[0-9]+$ ]] && [ "$INPUT_IF" -ge 1 ] && [ "$INPUT_IF" -le "${#ALL_IFS[@]}" ]; then
            SELECTED_IF="${ALL_IFS[$((INPUT_IF-1))]}"
        elif [ -n "$INPUT_IF" ] && ip link show dev "$INPUT_IF" >/dev/null 2>&1; then
            SELECTED_IF="$INPUT_IF"
        else
            echo -e "${RED}错误：请选择有效的网卡序号或名称。${PLAIN}"
        fi
    done
elif [ ${#IF_LIST[@]} -eq 1 ]; then
    SELECTED_IF="${IF_LIST[0]}"
    echo -e "自动绑定唯一可用公网 IPv6 网卡: ${GREEN}${SELECTED_IF}${PLAIN}"
else
    echo -e "检测到多张具备公网 IPv6 的网卡："
    for i in "${!IF_LIST[@]}"; do
        echo -e "  $((i+1))) ${IF_LIST[$i]}"
    done
    while true; do
        read -rp "请选择绑定的网卡编号 [1-${#IF_LIST[@]}]: " CHOICE < /dev/tty
        if [[ "$CHOICE" =~ ^[0-9]+$ ]] && [ "$CHOICE" -ge 1 ] && [ "$CHOICE" -le "${#IF_LIST[@]}" ]; then
            SELECTED_IF="${IF_LIST[$((CHOICE-1))]}"
            break
        else
            echo -e "${RED}输入无效，请输入对应数字编号！${PLAIN}"
        fi
    done
fi

echo -e "最终选择绑定网卡: ${GREEN}${SELECTED_IF}${PLAIN}"

# ------------------------------------------
# 步骤 3：交互设置 DNS 服务商与凭证配置
# ------------------------------------------
echo -e "\n${YELLOW}[3/6] 配置 DNS 服务商与域名参数...${PLAIN}"
echo "请选择要启用的 DNS 动态解析服务："
echo "  1) 阿里云 DNS"
echo "  2) Cloudflare DNS"
echo "  3) 同时启用 (阿里云 + Cloudflare 双解析)"

DNS_PROVIDER=""
while true; do
    read -rp "请选择 [1-3] (默认 3): " DNS_PROVIDER < /dev/tty
    DNS_PROVIDER=${DNS_PROVIDER:-3}
    if [[ "$DNS_PROVIDER" =~ ^[1-3]$ ]]; then
        break
    fi
    echo -e "${RED}输入无效，请输入 1、2 或 3！${PLAIN}"
done

ENABLE_ALIDNS="false"
ENABLE_CLOUDFLARE="false"

case $DNS_PROVIDER in
    1) ENABLE_ALIDNS="true" ;;
    2) ENABLE_CLOUDFLARE="true" ;;
    3) ENABLE_ALIDNS="true"; ENABLE_CLOUDFLARE="true" ;;
esac

# 阿里云配置
AK_ID=""
AK_SECRET=""
ALI_DOMAIN=""
ALI_RR="@"

if [ "$ENABLE_ALIDNS" = "true" ]; then
    echo -e "\n${YELLOW}--- [配置 阿里云 DNS] ---${PLAIN}"
    if ! python3 -c "import alibabacloud_alidns20150109, alibabacloud_tea_openapi" &>/dev/null; then
        echo -e "正在安装阿里云 SDK 依赖库 (如较慢将自动切换国内镜像)..."
        PIP_EXTRA_ARGS=(--prefer-binary --default-timeout=30)
        if pip3 help install 2>/dev/null | grep -q -- '--break-system-packages'; then
            PIP_EXTRA_ARGS+=(--break-system-packages)
        fi
        pip3 install "${PIP_EXTRA_ARGS[@]}" alibabacloud_alidns20150109 alibabacloud_tea_openapi \
        || pip3 install "${PIP_EXTRA_ARGS[@]}" -i https://mirrors.aliyun.com/pypi/simple/ alibabacloud_alidns20150109 alibabacloud_tea_openapi
    fi
    while [ -z "$AK_ID" ]; do
        read -rp "请输入 阿里云 AccessKey ID: " AK_ID < /dev/tty
        [ -z "$AK_ID" ] && echo -e "${RED}AccessKey ID 不能为空！${PLAIN}"
    done

    while [ -z "$AK_SECRET" ]; do
        read -rp "请输入 阿里云 AccessKey Secret: " AK_SECRET < /dev/tty
        [ -z "$AK_SECRET" ] && echo -e "${RED}AccessKey Secret 不能为空！${PLAIN}"
    done

    while [ -z "$ALI_DOMAIN" ]; do
        read -rp "请输入 阿里云 主域名 (例如 example.com): " ALI_DOMAIN < /dev/tty
        [ -z "$ALI_DOMAIN" ] && echo -e "${RED}主域名不能为空！${PLAIN}"
    done

    read -rp "请输入 阿里云 主机记录 RR (例如 @ 或 www, 默认 @): " ALI_RR < /dev/tty
    ALI_RR=${ALI_RR:-@}
fi

# Cloudflare 配置
CF_TOKEN=""
CF_DOMAIN=""
CF_RR="@"
CF_PROXIED="false"

if [ "$ENABLE_CLOUDFLARE" = "true" ]; then
    echo -e "\n${YELLOW}--- [配置 Cloudflare DNS] ---${PLAIN}"
    echo -e "提示：请使用具备 [Zone - DNS - Edit] 权限的 API Token（安全推荐）"
    while [ -z "$CF_TOKEN" ]; do
        read -rp "请输入 Cloudflare API Token: " CF_TOKEN < /dev/tty
        [ -z "$CF_TOKEN" ] && echo -e "${RED}API Token 不能为空！${PLAIN}"
    done

    while [ -z "$CF_DOMAIN" ]; do
        read -rp "请输入 Cloudflare 主域名 (Zone名称，如 example.com): " CF_DOMAIN < /dev/tty
        [ -z "$CF_DOMAIN" ] && echo -e "${RED}主域名不能为空！${PLAIN}"
    done

    read -rp "请输入 Cloudflare 主机记录 RR (例如 @ 或 www, 默认 @): " CF_RR < /dev/tty
    CF_RR=${CF_RR:-@}

    read -rp "是否开启 Cloudflare CDN 代理(小黄云 Proxy)? [y/N] (默认 N 关闭以保证直连): " CF_PROXY_INPUT < /dev/tty
    if [[ "$CF_PROXY_INPUT" =~ ^[Yy]$ ]]; then
        CF_PROXIED="true"
        echo -e "Cloudflare 代理状态: ${GREEN}已开启 (Proxied)${PLAIN}"
    else
        CF_PROXIED="false"
        echo -e "Cloudflare 代理状态: ${YELLOW}已关闭 (DNS Only 直连)${PLAIN}"
    fi
fi

mkdir -p /etc/alidns

cat <<EOF > /etc/alidns/credentials
ENABLE_ALIDNS=${ENABLE_ALIDNS}
ALIBABA_CLOUD_AK_ID=${AK_ID}
ALIBABA_CLOUD_AK_SECRET=${AK_SECRET}
DOMAIN=${ALI_DOMAIN}
RR=${ALI_RR}

ENABLE_CLOUDFLARE=${ENABLE_CLOUDFLARE}
CF_API_TOKEN=${CF_TOKEN}
CF_DOMAIN=${CF_DOMAIN}
CF_RR=${CF_RR}
CF_PROXIED=${CF_PROXIED}

INTERFACE=${SELECTED_IF}
PREFER_STABLE_SOURCE=true
EOF

chmod 600 /etc/alidns/credentials
echo -e "${GREEN}✓ 配置文件已保存至 /etc/alidns/credentials (安全权限: 600)${PLAIN}"

# ------------------------------------------
# 步骤 4：部署 Python DDNS 核心代码
# ------------------------------------------
echo -e "\n${YELLOW}[4/6] 正在落地核心脚本 /etc/alidns/alidns-ipv6-ddns.py ...${PLAIN}"

cat << 'EOF' > /etc/alidns/alidns-ipv6-ddns.py
#!/usr/bin/env python3
"""
alidns-ipv6-ddns.py
阿里云 / Cloudflare IPv6 (AAAA) 动态解析更新脚本 (支持双解析)
"""
import ipaddress
import json
import logging
import os
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request

CREDENTIALS_FILE = "/etc/alidns/credentials"
TTL = 600
LOG_FILE = "/var/log/alidns-ipv6-ddns.log"
PUBLIC_IPV6 = ipaddress.IPv6Network("2000::/3")

def setup_logger():
    handlers = [logging.StreamHandler(sys.stdout)]
    try:
        handlers.append(logging.FileHandler(LOG_FILE))
    except (PermissionError, FileNotFoundError):
        pass
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s - %(levelname)s - %(message)s",
        handlers=handlers,
    )
    return logging.getLogger(__name__)

log = setup_logger()

def load_config():
    config = {}
    try:
        with open(CREDENTIALS_FILE, "r", encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if line and not line.startswith("#") and "=" in line:
                    key, value = line.split("=", 1)
                    config[key.strip()] = value.strip()
    except FileNotFoundError:
        log.error(f"凭据文件不存在: {CREDENTIALS_FILE}")
        sys.exit(1)
    return config

def get_ipv6(interface):
    """从指定网卡选择仍为首选状态的非临时公网 IPv6。"""
    try:
        cmd = ["ip", "-j", "-6", "addr", "show", "dev", interface, "scope", "global"]
        result = subprocess.run(cmd, capture_output=True, text=True, check=True, timeout=10)
        links = json.loads(result.stdout)
    except (OSError, subprocess.SubprocessError, ValueError) as error:
        log.warning("无法读取网卡 [%s] 的 IPv6 地址: %s", interface, error)
        return ""

    candidates = []
    for link in links:
        for info in link.get("addr_info", []):
            if info.get("family") != "inet6" or info.get("scope") != "global":
                continue
            if any(info.get(flag) for flag in ("temporary", "deprecated", "tentative", "dadfailed")):
                continue
            preferred = info.get("preferred_life_time", 0)
            if not preferred or not info.get("valid_life_time", 0):
                continue
            address = ipaddress.IPv6Address(info["local"])
            if address in PUBLIC_IPV6 and address.is_global:
                lifetime = float("inf") if preferred == "forever" else int(preferred)
                candidates.append((bool(info.get("mngtmpaddr")), lifetime, address))

    if not candidates:
        return ""
    return str(max(candidates, key=lambda candidate: candidate[:2])[2])

def prefer_stable_ipv6_source(interface):
    """保留临时 IPv6，让系统优先使用非临时 IPv6 作为源地址。"""
    path = f"/proc/sys/net/ipv6/conf/{interface}/use_tempaddr"
    try:
        with open(path, "r", encoding="ascii") as setting:
            preference = int(setting.read().strip())
        if preference > 1:
            with open(path, "w", encoding="ascii") as setting:
                setting.write("1\n")
            log.info("网卡 [%s] 已设为优先使用非临时 IPv6 作为源地址", interface)
    except (OSError, ValueError) as error:
        log.error("无法设置网卡 [%s] 的 IPv6 源地址优先级: %s", interface, error)
        return False
    return True

# ==========================================
# 阿里云 DNS 更新模块
# ==========================================
def sync_aliyun(ak_id, ak_secret, domain, rr, current_ipv6):
    try:
        from alibabacloud_alidns20150109.client import Client as DnsClient
        from alibabacloud_alidns20150109 import models as dns_models
        from alibabacloud_tea_openapi import models as open_api_models
    except ImportError:
        log.error("[Aliyun] 缺少阿里云 SDK，请安装: pip3 install alibabacloud_alidns20150109 alibabacloud_tea_openapi")
        return False

    sub_domain = f"{rr}.{domain}" if rr != "@" else domain
    log.info(f"[Aliyun] 正在检查解析记录: {sub_domain} (AAAA)")

    try:
        config = open_api_models.Config(
            access_key_id=ak_id,
            access_key_secret=ak_secret,
            endpoint="alidns.aliyuncs.com",
        )
        client = DnsClient(config)
        request = dns_models.DescribeSubDomainRecordsRequest(sub_domain=sub_domain, type="AAAA")
        resp = client.describe_sub_domain_records(request)
        records = resp.body.domain_records.record if resp.body.domain_records else []
    except Exception as e:
        log.error(f"[Aliyun] 查询 DNS 解析失败: {e}")
        return False

    if records:
        record = records[0]
        if record.value == current_ipv6:
            log.info(f"[Aliyun] DNS 记录未发生改变 [{sub_domain} AAAA {current_ipv6}]，跳过更新")
            return True
        log.info(f"[Aliyun] 更新解析: {sub_domain} AAAA {record.value} -> {current_ipv6}")
        try:
            update_req = dns_models.UpdateDomainRecordRequest(
                record_id=record.record_id, rr=rr, type="AAAA", value=current_ipv6, ttl=TTL
            )
            client.update_domain_record(update_req)
            log.info("[Aliyun] DNS 更新成功 ✓")
            return True
        except Exception as e:
            log.error(f"[Aliyun] 更新失败: {e}")
            return False
    else:
        log.info(f"[Aliyun] 创建解析: {sub_domain} AAAA {current_ipv6}")
        try:
            add_req = dns_models.AddDomainRecordRequest(
                domain_name=domain, rr=rr, type="AAAA", value=current_ipv6, ttl=TTL
            )
            resp = client.add_domain_record(add_req)
            log.info(f"[Aliyun] DNS 创建成功 ✓ RecordId: {resp.body.record_id}")
            return True
        except Exception as e:
            log.error(f"[Aliyun] 创建失败: {e}")
            return False

# ==========================================
# Cloudflare DNS 更新模块 (内置 REST API)
# ==========================================
def cf_api_request(method, endpoint, token, data=None):
    url = f"https://api.cloudflare.com/client/v4{endpoint}"
    headers = {
        "Authorization": f"Bearer {token}",
        "Content-Type": "application/json",
        "User-Agent": "alidns-cf-ipv6-ddns/1.0"
    }
    body = json.dumps(data).encode("utf-8") if data else None
    req = urllib.request.Request(url, data=body, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        err_msg = e.read().decode("utf-8", errors="ignore")
        raise RuntimeError(f"HTTP {e.code}: {err_msg}")
    except Exception as e:
        raise RuntimeError(str(e))

def get_cf_zone_id(token, zone_name):
    query = urllib.parse.urlencode({"name": zone_name, "status": "active"})
    res = cf_api_request("GET", f"/zones?{query}", token)
    if not res.get("success") or not res.get("result"):
        raise RuntimeError(f"未找到域名 {zone_name} 对应的 Zone ID，请确认 Token 权限或域名是否正确")
    return res["result"][0]["id"]

def sync_cloudflare(token, zone_name, rr, current_ipv6, proxied=False):
    full_domain = zone_name if rr in ("@", "") else f"{rr}.{zone_name}"
    log.info(f"[Cloudflare] 正在检查解析记录: {full_domain} (AAAA)")

    try:
        zone_id = get_cf_zone_id(token, zone_name)
    except Exception as e:
        log.error(f"[Cloudflare] 获取 Zone ID 失败: {e}")
        return False

    try:
        query = urllib.parse.urlencode({"type": "AAAA", "name": full_domain})
        res = cf_api_request("GET", f"/zones/{zone_id}/dns_records?{query}", token)
        records = res.get("result", []) if res.get("success") else []
    except Exception as e:
        log.error(f"[Cloudflare] 查询 DNS 解析记录失败: {e}")
        return False

    if records:
        record = records[0]
        rec_id = record["id"]
        old_ip = record.get("content", "")
        old_proxied = record.get("proxied", False)

        if old_ip == current_ipv6 and old_proxied == proxied:
            log.info(f"[Cloudflare] DNS 记录未发生改变 [{full_domain} AAAA {current_ipv6} proxied={proxied}]，跳过更新")
            return True

        log.info(f"[Cloudflare] 更新解析: {full_domain} AAAA {old_ip} -> {current_ipv6} (proxied={proxied})")
        payload = {
            "type": "AAAA",
            "name": full_domain,
            "content": current_ipv6,
            "ttl": 1 if proxied else TTL,
            "proxied": proxied
        }
        try:
            cf_api_request("PUT", f"/zones/{zone_id}/dns_records/{rec_id}", token, payload)
            log.info("[Cloudflare] DNS 更新成功 ✓")
            return True
        except Exception as e:
            log.error(f"[Cloudflare] 更新失败: {e}")
            return False
    else:
        log.info(f"[Cloudflare] 创建解析: {full_domain} AAAA {current_ipv6} (proxied={proxied})")
        payload = {
            "type": "AAAA",
            "name": full_domain,
            "content": current_ipv6,
            "ttl": 1 if proxied else TTL,
            "proxied": proxied
        }
        try:
            cf_api_request("POST", f"/zones/{zone_id}/dns_records", token, payload)
            log.info("[Cloudflare] DNS 创建成功 ✓")
            return True
        except Exception as e:
            log.error(f"[Cloudflare] 创建失败: {e}")
            return False

def main():
    cfg = load_config()
    interface = cfg.get("INTERFACE", "").strip()
    if not interface:
        log.error("请在 /etc/alidns/credentials 的 INTERFACE 中设置网卡名称")
        sys.exit(1)

    # 阿里云配置
    enable_ali = cfg.get("ENABLE_ALIDNS", "false").lower() == "true"
    ak_id = cfg.get("ALIBABA_CLOUD_AK_ID", "")
    ak_secret = cfg.get("ALIBABA_CLOUD_AK_SECRET", "")
    ali_domain = cfg.get("DOMAIN", "")
    ali_rr = cfg.get("RR", "@")

    # Cloudflare 配置
    enable_cf = cfg.get("ENABLE_CLOUDFLARE", "false").lower() == "true"
    cf_token = cfg.get("CF_API_TOKEN", "")
    cf_domain = cfg.get("CF_DOMAIN", "")
    cf_rr = cfg.get("CF_RR", "@")
    cf_proxied = cfg.get("CF_PROXIED", "false").lower() == "true"

    # 兼容历史无 ENABLE_* 标志但有旧配置的情况
    if not enable_ali and not enable_cf and ak_id and ak_secret and ali_domain:
        enable_ali = True

    if not enable_ali and not enable_cf:
        log.error("未启用任何 DNS 服务商，请检查 /etc/alidns/credentials 配置！")
        sys.exit(1)

    current_ipv6 = get_ipv6(interface=interface)
    if not current_ipv6:
        log.warning("网卡 [%s] 暂无可用的非临时公网 IPv6，保留现有 DNS 记录", interface)
        sys.exit(1)

    if cfg.get("PREFER_STABLE_SOURCE", "false").lower() == "true" and not prefer_stable_ipv6_source(interface):
        log.error("无法设置非临时源地址优先，保留现有 DNS 记录")
        sys.exit(1)

    log.info(f"获取公网 IPv6 地址成功: {current_ipv6} (网卡: {interface})")

    success_all = True
    if enable_ali:
        if not ak_id or not ak_secret or not ali_domain:
            log.error("[Aliyun] 启用但缺少必要配置参数！")
            success_all = False
        else:
            if not sync_aliyun(ak_id, ak_secret, ali_domain, ali_rr, current_ipv6):
                success_all = False

    if enable_cf:
        if not cf_token or not cf_domain:
            log.error("[Cloudflare] 启用但缺少必要配置参数！")
            success_all = False
        else:
            if not sync_cloudflare(cf_token, cf_domain, cf_rr, current_ipv6, proxied=cf_proxied):
                success_all = False

    if not success_all:
        sys.exit(1)

if __name__ == "__main__":
    main()
EOF

chmod +x /etc/alidns/alidns-ipv6-ddns.py
echo -e "${GREEN}✓ 脚本部署完成：/etc/alidns/alidns-ipv6-ddns.py${PLAIN}"

# ------------------------------------------
# 检测运行模式：标准 Linux (systemd) vs chroot/容器 (nohup)
# ------------------------------------------
HAS_SYSTEMD="false"
if command -v systemctl &>/dev/null && [ -d /run/systemd/system ]; then
    HAS_SYSTEMD="true"
fi

# ------------------------------------------
# 步骤 5：设定周期性保底检查频率
# ------------------------------------------
echo -e "\n${YELLOW}[5/6] 设置周期性保底检查频率 (用于防止事件漏触发)...${PLAIN}"
echo "1) 每 15 分钟自动执行 (推荐：防止漏触发)"
echo "2) 每 24 小时自动执行"
echo "3) 每 48 小时自动执行"
echo "4) 每 72 小时自动执行"
echo "5) 每 96 小时自动执行"
echo "6) 不配置周期性保底任务"

CRON_CHOICE=""
read -rp "请选择定时选项 [1-6] (默认 1): " CRON_CHOICE < /dev/tty
CRON_CHOICE=${CRON_CHOICE:-1}

CRON_EXPR=""
FALLBACK_INTERVAL=0
case $CRON_CHOICE in
    1) CRON_EXPR="*/15 * * * *"; FALLBACK_INTERVAL=900 ;;
    2) CRON_EXPR="0 0 * * *"; FALLBACK_INTERVAL=86400 ;;
    3) CRON_EXPR="0 0 */2 * *"; FALLBACK_INTERVAL=172800 ;;
    4) CRON_EXPR="0 0 */3 * *"; FALLBACK_INTERVAL=259200 ;;
    5) CRON_EXPR="0 0 */4 * *"; FALLBACK_INTERVAL=345600 ;;
    6) CRON_EXPR=""; FALLBACK_INTERVAL=0 ;;
    *) CRON_EXPR="*/15 * * * *"; FALLBACK_INTERVAL=900 ;;
esac

PYTHON_BIN="$(command -v python3 || echo /usr/bin/python3)"

# 判断是否使用系统 cron（标准 Linux 或已运行 crond 的环境）
USE_SYSTEM_CRON="false"
if [ "$HAS_SYSTEMD" = "true" ] || pgrep -x cron &>/dev/null || pgrep -x crond &>/dev/null; then
    if command -v crontab &>/dev/null; then
        USE_SYSTEM_CRON="true"
    fi
fi

if [ "$USE_SYSTEM_CRON" = "true" ]; then
    # 清洗旧的定时条目，防止重复
    (crontab -l 2>/dev/null | grep -v "/etc/alidns/alidns-ipv6-ddns.py") | crontab -

    if [ -n "$CRON_EXPR" ]; then
        (crontab -l 2>/dev/null; echo "${CRON_EXPR} ${PYTHON_BIN} /etc/alidns/alidns-ipv6-ddns.py >/dev/null 2>&1") | crontab -
        echo -e "${GREEN}✓ Cron 定时任务添加成功，表达式: [ ${CRON_EXPR} ]${PLAIN}"
    else
        echo -e "${YELLOW}已跳过 Cron 定时任务设置。${PLAIN}"
    fi
    # 系统 cron 已接管保底，监听脚本无需重复轮询
    echo "FALLBACK_INTERVAL=0" >> /etc/alidns/credentials
else
    echo "FALLBACK_INTERVAL=${FALLBACK_INTERVAL}" >> /etc/alidns/credentials
    if [ "$FALLBACK_INTERVAL" -gt 0 ]; then
        echo -e "${YELLOW}提示：当前为 chroot/容器环境（未运行 cron 服务），已将保底检查间隔 (${FALLBACK_INTERVAL}s) 集成至后台监听守护脚本。${PLAIN}"
    else
        echo -e "${YELLOW}已跳过周期性保底任务设置。${PLAIN}"
    fi
fi

# ------------------------------------------
# 步骤 6：配置 IPv6 变动实时监听服务 (兼容 systemd / nohup 双模式)
# ------------------------------------------
install_termux_boot_hooks() {
    command -v nsenter >/dev/null 2>&1 || return 1
    "$PYTHON_BIN" - << 'PY'
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

home = Path("/proc/1/root/data/data/com.termux/files/home")
ubuntu = home / "ubuntu"
# 仅集成拥有当前 Ubuntu chroot 的 Termux 启停脚本。
if not ubuntu.is_dir() or not ubuntu.samefile("/"):
    raise SystemExit(1)

updates = []
for action, gateway_end in (("start", "BOOT"), ("stop", "STOP")):
    path = home / f"ubuntu-{action}.sh"
    if not path.is_file():
        raise SystemExit(1)
    original = path.read_text(encoding="utf-8")
    marker = f"# === ALIDNS_MONITOR_{action.upper()} ==="
    body = (
        'if [ -x "$U/etc/alidns/alidns-ctl.sh" ]; then\n'
        '  chroot "$U" /usr/bin/env -i HOME=/root PATH=/usr/sbin:/usr/bin:/sbin:/bin '
        f'/bin/bash /etc/alidns/alidns-ctl.sh {action}\n'
        'fi\n'
    )
    if marker + "\n" + body in original:
        continue
    anchor = f"# === PIXEL_GW_{gateway_end}_END ===\n"
    if marker in original:
        raise SystemExit(1)
    hook = "\n" + marker + "\n" + body
    if original.count(anchor) == 1:
        updated = original.replace(anchor, anchor + hook, 1)
    else:
        # 支持尚未安装 gateway 的原始 Pixel chroot 启停脚本。
        boundary = "\necho CHROOT_STARTED" if action == "start" else "\nfor m in sdcard run "
        if original.count(boundary) != 1:
            raise SystemExit(1)
        updated = original.replace(boundary, hook + boundary, 1)
    subprocess.run(
        ["nsenter", "-t", "1", "-m", "--", "/system/bin/sh", "-n"],
        input=updated, text=True, check=True,
    )
    updates.append((path, updated))

if updates:
    backup = Path(tempfile.mkdtemp(prefix="boot-backup-", dir="/etc/alidns"))
    staged = []
    replaced = []
    try:
        for path, updated in updates:
            shutil.copy2(path, backup / path.name)
            fd, name = tempfile.mkstemp(prefix=f".{path.name}.", dir=home)
            temporary = Path(name)
            staged.append((path, temporary))
            with os.fdopen(fd, "w", encoding="utf-8") as output:
                output.write(updated)
            owner = path.stat()
            os.chown(temporary, owner.st_uid, owner.st_gid)
            shutil.copystat(path, temporary)
            if "security.selinux" in os.listxattr(path):
                if os.getxattr(temporary, "security.selinux") != os.getxattr(path, "security.selinux"):
                    raise RuntimeError(f"无法保留文件的 SELinux 标签: {path.name}")
        for path, temporary in staged:
            os.replace(temporary, path)
            replaced.append(path)
    except (OSError, RuntimeError):
        for path in reversed(replaced):
            shutil.copy2(backup / path.name, path)
        raise
    finally:
        for _, temporary in staged:
            temporary.unlink(missing_ok=True)
    print(f"Termux 启停脚本已备份至 {backup}")
PY
}

echo -e "\n${YELLOW}[6/6] 配置 IPv6 变动实时监听守护服务...${PLAIN}"
echo -e "开启后将利用内核 Netlink 事件实时监听 IPv6 变动，一旦发生改变将在数秒内立刻触发 DNS 更新。"

ENABLE_MONITOR=""
read -rp "是否开启实时监听守护服务? [Y/n] (默认 Y): " ENABLE_MONITOR < /dev/tty
ENABLE_MONITOR=${ENABLE_MONITOR:-Y}
MONITOR_STARTED="false"
CHROOT_BOOT_HOOKS="false"

if [[ "$ENABLE_MONITOR" =~ ^[Yy]$ ]]; then
    cat << 'EOF' > /etc/alidns/alidns-monitor.sh
#!/usr/bin/env bash

TARGET_SCRIPT="/etc/alidns/alidns-ipv6-ddns.py"
PYTHON_BIN="$(command -v python3 || echo /usr/bin/python3)"
CRED_FILE="/etc/alidns/credentials"

echo "[$(date '+%Y-%m-%d %H:%M:%S')] 启动 IPv6 变动内核事件监听服务..."

INTERFACE=""
FALLBACK_INTERVAL=0
if [ -f "$CRED_FILE" ]; then
    INTERFACE=$(grep "^INTERFACE=" "$CRED_FILE" | cut -d'=' -f2 | tr -d ' "\r')
    RAW_INTERVAL=$(grep "^FALLBACK_INTERVAL=" "$CRED_FILE" | cut -d'=' -f2 | tr -d ' "\r')
    if [[ "$RAW_INTERVAL" =~ ^[0-9]+$ ]]; then
        FALLBACK_INTERVAL="$RAW_INTERVAL"
    fi
fi

FALLBACK_PID=""
cleanup() {
    [ -n "$FALLBACK_PID" ] && kill "$FALLBACK_PID" 2>/dev/null
    pkill -P $$ 2>/dev/null
    exit 0
}
trap cleanup EXIT INT TERM

# 安装或开机启动时先更新一次，之后监听地址变化。
"$PYTHON_BIN" "$TARGET_SCRIPT"

# chroot/容器模式下内置周期保底循环（无需依赖 crond）
if [ "$FALLBACK_INTERVAL" -gt 0 ]; then
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] 已启用内置周期保底检查，间隔: ${FALLBACK_INTERVAL}s"
    (
        while true; do
            sleep "$FALLBACK_INTERVAL"
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] 触发周期性保底检查..."
            "$PYTHON_BIN" "$TARGET_SCRIPT"
        done
    ) &
    FALLBACK_PID=$!
fi

MONITOR_CMD=(ip -6 monitor address)
if [ -n "$INTERFACE" ]; then
    MONITOR_CMD+=(dev "$INTERFACE")
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] 监听网卡: $INTERFACE"
else
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] 监听所有网卡"
fi

# 外层自重启循环：兼容无 systemd 时的异常恢复与 Netlink 受限降级
while true; do
    "${MONITOR_CMD[@]}" 2>&1 | while read -r line; do
        # 只要包含全球单播前缀 (2xxx 或 3xxx)，说明公网 IPv6 发生增删变动
        if echo "$line" | grep -qE "inet6 (2|3)"; then
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] 检测到 IPv6 地址变动: $line"

            # 防抖：等待 3 秒等待网络配置稳定，合并瞬时多次事件
            sleep 3
            # 丢弃缓冲队列中因同一次重拨产生的多余通知
            while read -t 1 -r _; do :; done

            echo "[$(date '+%Y-%m-%d %H:%M:%S')] 触发 DDNS 记录更新..."
            "$PYTHON_BIN" "$TARGET_SCRIPT"
        fi
    done

    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ip monitor 监听进程退出，5 秒后重试..."
    sleep 5
done
EOF
    chmod +x /etc/alidns/alidns-monitor.sh

    if [ "$HAS_SYSTEMD" = "true" ]; then
        cat << 'EOF' > /etc/systemd/system/alidns-monitor.service
[Unit]
Description=Aliyun & Cloudflare IPv6 DDNS Realtime Monitor Service
After=network.target network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/bin/bash /etc/alidns/alidns-monitor.sh
Restart=always
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF

        if systemctl daemon-reload && systemctl enable alidns-monitor.service && systemctl restart alidns-monitor.service; then
            MONITOR_STARTED="true"
            echo -e "${GREEN}✓ [systemd 模式] 实时监听服务已启动并设为开机自启 (alidns-monitor.service)${PLAIN}"
        fi
    else
        cat << 'EOF' > /etc/alidns/alidns-ctl.sh
#!/usr/bin/env bash

PID_FILE="/var/run/alidns-monitor.pid"
LOG_FILE="/var/log/alidns-monitor.log"
MONITOR_SCRIPT="/etc/alidns/alidns-monitor.sh"

mkdir -p /var/run /var/log

is_running() {
    if [ -f "$PID_FILE" ]; then
        local pid
        pid=$(cat "$PID_FILE" 2>/dev/null)
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            return 0
        fi
    fi
    return 1
}

case "${1:-status}" in
    start)
        if is_running; then
            echo "alidns-monitor 已在运行中 (PID: $(cat "$PID_FILE"))"
            exit 0
        fi
        nohup /bin/bash "$MONITOR_SCRIPT" >> "$LOG_FILE" 2>&1 < /dev/null &
        echo $! > "$PID_FILE"
        sleep 1
        if is_running; then
            echo "✓ alidns-monitor 启动成功 (PID: $(cat "$PID_FILE"))"
        else
            echo "✗ alidns-monitor 启动失败，请检查日志: $LOG_FILE"
            exit 1
        fi
        ;;
    stop)
        if is_running; then
            pid=$(cat "$PID_FILE")
            pkill -P "$pid" 2>/dev/null
            kill "$pid" 2>/dev/null
            rm -f "$PID_FILE"
            echo "✓ alidns-monitor 已停止"
        else
            rm -f "$PID_FILE"
            echo "alidns-monitor 未在运行"
        fi
        ;;
    restart)
        "$0" stop
        sleep 1
        "$0" start
        ;;
    status)
        if is_running; then
            echo "alidns-monitor 运行中 (PID: $(cat "$PID_FILE"))"
        else
            echo "alidns-monitor 未运行"
            exit 1
        fi
        ;;
    logs)
        tail -n 50 -f "$LOG_FILE"
        ;;
    *)
        echo "用法: $0 {start|stop|restart|status|logs}"
        exit 1
        ;;
esac
EOF
        chmod +x /etc/alidns/alidns-ctl.sh
        if /etc/alidns/alidns-ctl.sh restart; then
            MONITOR_STARTED="true"
            echo -e "${GREEN}✓ [chroot/容器 nohup 模式] 实时监听守护进程已启动${PLAIN}"
        fi
        if install_termux_boot_hooks; then
            CHROOT_BOOT_HOOKS="true"
            echo -e "${GREEN}✓ 已配置 Termux chroot 启动和停止时管理 DDNS 监听${PLAIN}"
        fi
    fi
fi

# ------------------------------------------
# 部署完成并尝试首次运行测试
# ------------------------------------------
echo -e "\n${GREEN}==========================================${PLAIN}"
echo -e "${GREEN}               DDNS 部署完成               ${PLAIN}"
echo -e "${GREEN}==========================================${PLAIN}\n"

if [ "$MONITOR_STARTED" = "true" ]; then
    echo "守护进程会在启动时执行首次 DDNS 同步。"
else
    "$PYTHON_BIN" /etc/alidns/alidns-ipv6-ddns.py
fi

echo -e "\n如需手动执行，可运行: ${YELLOW}${PYTHON_BIN} /etc/alidns/alidns-ipv6-ddns.py${PLAIN}"
echo -e "DDNS 更新日志路径: ${YELLOW}/var/log/alidns-ipv6-ddns.log${PLAIN}"

if [ "$HAS_SYSTEMD" = "true" ]; then
    if systemctl is-active --quiet alidns-monitor.service 2>/dev/null; then
        echo -e "实时监听状态: ${GREEN}[systemd] 运行中 (可通过 journalctl -u alidns-monitor -f 查看实时变动)${PLAIN}"
    fi
else
    if [ -x /etc/alidns/alidns-ctl.sh ]; then
        echo -e "守护进程管理: ${YELLOW}/etc/alidns/alidns-ctl.sh {start|stop|restart|status|logs}${PLAIN}"
        echo -e "监听日志路径: ${YELLOW}/var/log/alidns-monitor.log${PLAIN}"
        if [ "$CHROOT_BOOT_HOOKS" != "true" ]; then
            echo -e "开机自启提示: ${YELLOW}请在进入 chroot 后运行 /etc/alidns/alidns-ctl.sh start，并在卸载前运行 stop${PLAIN}"
        fi
    fi
fi
