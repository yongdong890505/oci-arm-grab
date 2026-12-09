#!/usr/bin/env bash
# =============================================================================
#  甲骨文 Oracle Cloud —— Always Free ARM 实例自动抢机脚本
#  目标机型: VM.Standard.A1.Flex   4 OCPU / 24 GB   (Always Free 上限)
#  适用: 已在 home region 开通账号(PAYG 或免费均可)，本地已配置好 OCI CLI
#
#  在你自己的机器上运行:
#      bash grab-a1.sh                    # 前台跑，Ctrl+C 停
#  Cloud Shell 里挂后台:
#      nohup bash grab-a1.sh > grab.log 2>&1 &
#      tail -f grab.log                   # 看进度
#
#  可调环境变量:
#      OCPUS=4 MEM_GB=24 BOOT_GB=100 SLEEP_SEC=60
#      NAME_PREFIX=free-arm  SSH_KEY_FILE=~/.ssh/oci-arm  MAX_ATTEMPTS=0
#      SKIP_CHECK=1        # 跳过"已有 ARM 实例"提醒
#      REGION=ap-osaka-1   # 一般不用改，默认取 home region
# =============================================================================

set -uo pipefail

OCPUS="${OCPUS:-4}"
MEM_GB="${MEM_GB:-24}"
BOOT_GB="${BOOT_GB:-100}"
SLEEP_SEC="${SLEEP_SEC:-60}"
NAME_PREFIX="${NAME_PREFIX:-free-arm}"
SSH_KEY_FILE="${SSH_KEY_FILE:-$HOME/.ssh/oci-arm}"
MAX_ATTEMPTS="${MAX_ATTEMPTS:-0}"
SKIP_CHECK="${SKIP_CHECK:-0}"

log() { printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*"; }
die() { log "❌ $*"; exit 1; }

command -v oci  >/dev/null 2>&1 || die "未找到 oci 命令。请先安装并配置 OCI CLI（或直接在 Oracle Cloud Shell 中运行）。"
command -v jq   >/dev/null 2>&1 || die "未找到 jq 命令，请先安装 jq。"

# ---------------------------------------------------------------- 1. 基础信息
T=$(oci iam availability-domain list --query 'data[0]."compartment-id"' --raw-output 2>/dev/null | tr -d '"')
[ -n "$T" ] || die "拿不到 tenancy OCID，请先确认 OCI CLI 登录正常（执行 oci iam region list 试试）。"
log "Tenancy : ${T:0:32}...  （日志对外可见，仅显示前缀）"

REGION="${REGION:-$(oci iam region-subscription list --query 'data[0]."region-name"' --raw-output 2>/dev/null | tr -d '"')}"
log "Region  : $REGION  （Always Free 资源只能建在 home region）"

mapfile -t ADS < <(oci iam availability-domain list --query 'data[*].name' --raw-output 2>/dev/null | tr -d '[]" ' | sed '/^$/d')
[ "${#ADS[@]}" -gt 0 ] || die "拿不到可用域(AD)列表。"
log "可用域  : ${#ADS[@]} 个 -> $(printf '%s ' "${ADS[@]##*:}")"

# ---------------------------------------------------------------- 2. 镜像
IMG=$(oci compute image list -c "$T" \
        --operating-system "Canonical Ubuntu" \
        --operating-system-version "24.04" \
        --shape "VM.Standard.A1.Flex" \
        --sort-by TIMECREATED --sort-order DESC \
        --query 'data[0].id' --raw-output 2>/dev/null | tr -d '"')

if [ -z "$IMG" ] || [ "$IMG" = "null" ]; then
  IMG=$(oci compute image list -c "$T" \
          --operating-system "Canonical Ubuntu" \
          --shape "VM.Standard.A1.Flex" \
          --sort-by TIMECREATED --sort-order DESC \
          --query 'data[0].id' --raw-output 2>/dev/null | tr -d '"')
fi
[ -n "$IMG" ] && [ "$IMG" != "null" ] || die "找不到 A1 可用的 Ubuntu 镜像，请检查账号权限。"
log "镜像    : Ubuntu (A1)  ${IMG:0:40}..."

# ---------------------------------------------------------------- 3. 额度提醒
if [ "$SKIP_CHECK" != "1" ]; then
  EXIST=$(oci compute instance list -c "$T" --all \
            --query 'data[?shape==`VM.Standard.A1.Flex` && "lifecycle-state"!=`TERMINATED`].{name:name,ocpus:"shape-config".ocpus,mem:"shape-config"."memory-in-gbs"}' \
            --raw-output 2>/dev/null)
  if [ -n "$EXIST" ] && [ "$EXIST" != "[]" ]; then
    log "⚠️  检测到已有 ARM 实例："
    printf '%s\n' "$EXIST" | jq -c '.[]' 2>/dev/null | while read -r l; do log "     $l"; done
    log "⚠️  Always Free 总额度只有 4 OCPU / 24 GB / 200 GB 存储，超了会计费。"
    log "⚠️  确认继续请设 SKIP_CHECK=1 重跑；否则现在 Ctrl+C。"
    sleep 10
  fi
fi

# ---------------------------------------------------------------- 4. SSH 密钥
# 本地跑：没有密钥就自动生成一对，私钥留在本机。
# GitHub Actions 跑：通过 SSH_PUBKEY 环境变量传入已有公钥（私钥在你手里）。
if [ -n "${SSH_PUBKEY:-}" ]; then
  PUBKEY="$SSH_PUBKEY"
  log "使用环境变量 SSH_PUBKEY 提供的公钥"
else
  if [ ! -f "$SSH_KEY_FILE" ]; then
    mkdir -p "$(dirname "$SSH_KEY_FILE")"
    # Cloud Shell 开启 FIPS 合规模式，禁止 ed25519，必须用 RSA
    ssh-keygen -t rsa -b 2048 -N "" -C "oci-arm" -f "$SSH_KEY_FILE" >/dev/null 2>&1 || die "生成 SSH 密钥失败。"
    log "已生成 SSH 密钥: $SSH_KEY_FILE"
  fi
  PUBKEY=$(cat "${SSH_KEY_FILE}.pub")
fi
META=$(printf '%s' "$PUBKEY" | jq -Rs '{ssh_authorized_keys: .}')

# ---------------------------------------------------------------- 5. 子网
SUBNET=$(oci network subnet list -c "$T" --query 'data[0].id' --raw-output 2>/dev/null | tr -d '"')
if [ -z "$SUBNET" ] || [ "$SUBNET" = "null" ]; then
  log "没找到子网，正在自动创建 VCN / 子网 / 网关 ..."
  VCN=$(oci network vcn create -c "$T" --cidr-block 10.0.0.0/16 \
          --display-name arm-vcn --dns-label armvcn \
          --wait-for-state AVAILABLE --query 'data.id' --raw-output | tr -d '"') || die "创建 VCN 失败。"
  IGW=$(oci network internet-gateway create -c "$T" --vcn-id "$VCN" --is-enabled true \
          --display-name arm-igw --wait-for-state AVAILABLE \
          --query 'data.id' --raw-output | tr -d '"') || die "创建 Internet Gateway 失败。"
  RT=$(oci network vcn get --vcn-id "$VCN" --query 'data."default-route-table-id"' --raw-output | tr -d '"')
  oci network route-table update --rt-id "$RT" --force >/dev/null \
    --route-rules "[{\"destination\":\"0.0.0.0/0\",\"destinationType\":\"CIDR_BLOCK\",\"networkEntityId\":\"$IGW\"}]" \
    || die "配置默认路由失败。"
  SUBNET=$(oci network subnet create -c "$T" --vcn-id "$VCN" --cidr-block 10.0.0.0/24 \
             --display-name arm-subnet --dns-label armsubnet \
             --wait-for-state AVAILABLE --query 'data.id' --raw-output | tr -d '"') || die "创建子网失败。"
  log "网络就绪: $SUBNET"
fi
log "子网    : $SUBNET"

# ---------------------------------------------------------------- 6. 开始抢
ATTEMPT=0
START=$(date +%s)

while true; do
  # 防重复：Cloud Shell 与 GitHub Actions 可能同时跑，两端都查一次已有实例。
  # 只要 tenancy 里已存在任何非终止状态的 A1 实例，就不再创建，避免超免费额度扣费。
  EXISTING=$(oci compute instance list -c "$T" --all \
    --query 'data[?shape==`VM.Standard.A1.Flex` && "lifecycle-state"!=`TERMINATED`] | length(@)' \
    --raw-output 2>/dev/null | tr -d '"')
  if [[ "$EXISTING" =~ ^[0-9]+$ ]] && [ "$EXISTING" -ge 1 ]; then
    log "已存在 ${EXISTING} 台 A1 实例，免费额度已满，停止轮询（exit 0）。"
    exit 0
  fi

  for AD in "${ADS[@]}"; do
    ATTEMPT=$((ATTEMPT + 1))
    AD_SHORT="${AD##*:}"
    log "第 ${ATTEMPT} 次尝试 | AD=${AD_SHORT} | ${OCPUS} OCPU / ${MEM_GB} GB"

    ERR=$(mktemp)
    if OUT=$(oci compute instance launch \
              --availability-domain "$AD" \
              --compartment-id "$T" \
              --shape "VM.Standard.A1.Flex" \
              --shape-config "{\"ocpus\":${OCPUS},\"memoryInGBs\":${MEM_GB}}" \
              --image-id "$IMG" \
              --subnet-id "$SUBNET" \
              --assign-public-ip true \
              --boot-volume-size-in-gbs "$BOOT_GB" \
              --display-name "${NAME_PREFIX}-$(date +%m%d%H%M)" \
              --metadata "$META" 2>"$ERR"); then

      ID=$(printf '%s' "$OUT" | jq -r '.data.id')
      log "✅ 抢到了！Instance OCID: $ID"
      log "等待实例进入 RUNNING ..."
      oci compute instance get --instance-id "$ID" --wait-for-state RUNNING \
        --max-wait-seconds 600 >/dev/null 2>&1
      IP=$(oci compute instance list-vnics --instance-id "$ID" \
             --query 'data[0]."public-ip"' --raw-output 2>/dev/null | tr -d '"')
      log "🎉 公网 IP : ${IP:-获取中，稍后到控制台看}"
      log "🔑 SSH     : ssh -i ${SSH_KEY_FILE} ubuntu@${IP}"
      log "耗时      : $(( $(date +%s) - START )) 秒"
      rm -f "$ERR"
      exit 0
    else
      MSG=$(tr '\n' ' ' < "$ERR")
      rm -f "$ERR"
      if printf '%s' "$MSG" | grep -qiE 'out of host capacity|OutOfCapacity|capacity'; then
        log "   └ 容量不足，继续轮询"
      elif printf '%s' "$MSG" | grep -qiE 'TooManyRequests|429|too many'; then
        log "   └ 请求频率过高，稍后重试"
      elif printf '%s' "$MSG" | grep -qiE 'NotAuthenticated|NotAuthorized|InvalidParameter|QuotaExceeded|LimitExceeded|Forbidden'; then
        log "   └ 致命错误: $MSG"
        die "出现无法自动恢复的错误，请先修好配置再重跑。"
      else
        log "   └ 其他错误: $MSG"
      fi
    fi

    if [ "$MAX_ATTEMPTS" != "0" ] && [ "$ATTEMPT" -ge "$MAX_ATTEMPTS" ]; then
      log "本轮已达最大尝试次数 ${MAX_ATTEMPTS}，正常结束（定时任务下不算失败）。"
      exit 0
    fi
  done

  log "本轮结束，${SLEEP_SEC}s 后进入下一轮（Ctrl+C 停止）"
  sleep "$SLEEP_SEC"
done
