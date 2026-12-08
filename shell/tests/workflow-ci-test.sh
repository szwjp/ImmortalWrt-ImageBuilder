#!/bin/sh
# CI 工作流的构建稳定性约定断言(纯 shell, 不联网, 秒级)
#
# 用法: sh shell/tests/workflow-ci-test.sh
# 退出码 0 = 全部通过; 1 = 有失败
#
# 这些约定改坏了不会让任何单个脚本报错, 只会在某次构建里以"卡住/互相覆盖/
# 日志泄露/release 消失"的形式出现, 而且往往要等到下一次发布才发现。
# 所以把每一条都做成硬断言。
set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH='' cd -- "$SCRIPT_DIR/../.." && pwd)
WORKFLOW="$REPO_ROOT/.github/workflows/build-x86-64.yml"
CLEAN="$REPO_ROOT/.github/workflows/clean-workflow.yml"
TEST_WF="$REPO_ROOT/.github/workflows/test.yml"
BUILD_SH="$REPO_ROOT/x86-64/build.sh"

pass=0
fail=0
ok()  { pass=$((pass + 1)); echo "  ✅ $1"; }
bad() { fail=$((fail + 1)); echo "  ❌ $1"; }

for f in "$WORKFLOW" "$CLEAN" "$TEST_WF" "$BUILD_SH"; do
  [ -f "$f" ] || { echo "❌ 找不到 $f" >&2; exit 1; }
done

# ================================================================
# 1. 并发控制: release tag 是固定的, 并发跑会互相覆盖同名资产
# ================================================================
if grep -q '^concurrency:' "$WORKFLOW" && grep -q 'cancel-in-progress: false' "$WORKFLOW"; then
  ok "构建 workflow 有串行化的 concurrency(且不取消进行中的构建)"
else
  bad "构建 workflow 缺少 concurrency 或会 cancel-in-progress: 并发 dispatch 会互相覆盖 release 资产"
fi

# ================================================================
# 2. 超时: 没有 timeout 时 docker/apt 挂起会按默认 360 分钟占机
# ================================================================
n_timeout=$(grep -c '^    timeout-minutes:' "$WORKFLOW" || true)
if [ "${n_timeout:-0}" -ge 2 ]; then
  ok "两个 job 都设了 timeout-minutes($n_timeout 处)"
else
  bad "构建 workflow 的 job 没有都设 timeout-minutes(实际 $n_timeout 处)"
fi
if grep -q '^    timeout-minutes:' "$CLEAN"; then
  ok "清理 workflow 设了 timeout-minutes"
else
  bad "清理 workflow 没有 timeout-minutes"
fi
if grep -q '^    timeout-minutes:' "$TEST_WF"; then
  ok "测试 workflow 设了 timeout-minutes"
else
  bad "测试 workflow 没有 timeout-minutes"
fi

# ================================================================
# 3. ImageBuilder 镜像按 digest 钉死(与 ISO 链路 debian:buster 的钉法一致)
# ================================================================
for v in 25.12.0 25.12.1 25.12.2; do
  if grep -qE "^\s+${v}\) digest=\"sha256:[0-9a-f]{64}\"" "$WORKFLOW"; then
    ok "ImageBuilder digest 已钉: $v"
  else
    bad "ImageBuilder digest 缺失: $v(该版本构建会被拒绝)"
  fi
done
if grep -qF 'immortalwrt/imagebuilder@${{ steps.ib.outputs.digest }}' "$WORKFLOW"; then
  ok "docker run 使用 digest 而不是 tag"
else
  bad "docker run 没有使用 digest"
fi
if grep -qE 'imagebuilder:x86-64' "$WORKFLOW"; then
  bad "workflow 仍按 tag 拉 ImageBuilder 镜像, 产物不可复现"
else
  ok "没有按 tag 拉 ImageBuilder 镜像的残留"
fi

# ================================================================
# 4. 凭据不进日志: 必须走 env:, 且引用时加引号
# ================================================================
for key in LUCI_VERSION PROFILE INCLUDE_DOCKER ENABLE_PPPOE PPPOE_ACCOUNT PPPOE_PASSWORD; do
  if grep -qF "          ${key}: \${{" "$WORKFLOW"; then
    ok "凭据/参数经 env 传入: $key"
  else
    bad "缺少 env 传参: $key(build.sh 会读到空值)"
  fi
done
if grep -qF -- '-e PPPOE_PASSWORD="$PPPOE_PASSWORD"' "$WORKFLOW" \
   && grep -qF -- '-e PPPOE_ACCOUNT="$PPPOE_ACCOUNT"' "$WORKFLOW"; then
  ok "凭据引用方式安全(加引号, 不做分词)"
else
  bad "凭据引用没有加引号, 含空格/引号的值会被 shell 拆错"
fi
# 关键: 脚本里不能再出现 ${{ inputs.pppoe_password }} 这种内联 ——
# Actions 会把 run: 脚本全文回显到日志, 内联等于把密码明文写进日志。
if grep -qF 'PPPOE_PASSWORD=${{' "$WORKFLOW" || grep -qF 'PPPOE_ACCOUNT=${{' "$WORKFLOW"; then
  bad "workflow 仍把 PPPoE 凭据内联进脚本, 会以明文出现在运行日志里"
else
  ok "PPPoE 凭据没有内联进脚本(不会被日志回显)"
fi

# ================================================================
# 5. 发布产物: 必须带校验和与包清单
# ================================================================
if grep -q 'sha256sum' "$WORKFLOW"; then
  ok "发布资产包含 sha256 校验和"
else
  bad "发布资产没有 sha256 校验和, 下载方无法校验完整性"
fi
if grep -qF '.manifest' "$WORKFLOW"; then
  ok "发布资产包含 ImageBuilder 的 .manifest(包清单)"
else
  bad "发布资产没有 .manifest, 看不到固件内装了哪些包"
fi

# ================================================================
# 6. release 兜底: draft 往返失败后必须能被捞回来
# ================================================================
if grep -qF -- '--ensure-published' "$WORKFLOW"; then
  ok "workflow 有 draft 兜底发布步骤"
else
  bad "workflow 没有兜底发布: 日期刷新中途失败会把 release 卡在 draft"
fi
if grep -qF 'always()' "$WORKFLOW"; then
  ok "兜底步骤用 always() 保证失败路径也会执行"
else
  bad "兜底步骤没用 always(), 前一步失败时不会执行"
fi

# ================================================================
# 7. profile 输入的下限: 太小会在打包阶段才失败
# ================================================================
if grep -qF 'PROFILE" -lt 256' "$WORKFLOW"; then
  ok "profile 有下限校验"
else
  bad "profile 没有下限校验, 传 1MB 会在 deep 阶段才失败"
fi

# ================================================================
# 8. push/PR 也要跑测试: 只在手动构建里跑等于没有回归保护
# ================================================================
if grep -qE '^\s+push:' "$TEST_WF" && grep -qE '^\s+pull_request:' "$TEST_WF"; then
  ok "测试 workflow 在 push / pull_request 上触发"
else
  bad "测试 workflow 没有在 push/pull_request 上触发, 规则写坏了没人发现"
fi
if grep -q 'sh shell/tests/run-all.sh' "$TEST_WF"; then
  ok "测试 workflow 跑的是同一套 run-all.sh"
else
  bad "测试 workflow 没有调用 run-all.sh, 与本地/构建流程不一致"
fi

# ================================================================
# 9. action 运行时: Node20 已被弃用(runner 会强行拉起到 Node24)
# ================================================================
if grep -qE 'actions/checkout@v[0-4]$|action-gh-release@v2' "$WORKFLOW" "$TEST_WF"; then
  bad "仍在使用 Node20 时代的 action 版本(checkout@v4 或 action-gh-release@v2)"
else
  ok "action 版本已避开 Node20 弃用线"
fi

# ================================================================
# 10. 镜像与包集合的接口: build.sh 必须真的消费这些环境变量
# ================================================================
for key in LUCI_VERSION PROFILE INCLUDE_DOCKER ENABLE_PPPOE PPPOE_ACCOUNT PPPOE_PASSWORD; do
  # 两种写法都算: $KEY 与 ${KEY}/${KEY:-} / ${KEY:+...}
  if grep -q "\$${key}" "$BUILD_SH" || grep -q "\${${key}" "$BUILD_SH"; then
    ok "build.sh 消费 $key"
  else
    bad "build.sh 没有使用 $key, workflow 传了也白传"
  fi
done

# ================================================================
# 11. 输入注入: run: 里不得出现 ${{ inputs.* }}, 必须经 env: 传入
# ================================================================
# 表达式替换发生在 shell 解析之前。输入若内联进 run:, 引号/分号/换行/$()
# 会直接改写脚本文本, 事后的正则校验已经晚了。这里把每个 run: 块抽出来查。
run_bodies=$(awk '
  /^[[:space:]]*run:[[:space:]]*\|/ {
    match($0, /^[[:space:]]*/); ind=RLENGTH; inrun=1; next
  }
  inrun && /^[[:space:]]*$/ { next }
  inrun {
    match($0, /^[[:space:]]*/)
    if (RLENGTH <= ind) { inrun=0; next }
    print
  }
' "$WORKFLOW")

if printf '%s\n' "$run_bodies" | grep -qE '\$\{\{[[:space:]]*inputs\.'; then
  bad 'run: 脚本里仍内联 ${{ inputs.* }}, 输入可改写脚本结构'
else
  ok 'run: 脚本里没有内联 ${{ inputs.* }}(输入只经 env 传入)'
fi

if grep -qF 'sh shell/validate-ip.sh "$CUSTOM_ROUTER_IP"' "$WORKFLOW"; then
  ok "管理地址校验走共享脚本 shell/validate-ip.sh"
else
  bad "管理地址校验没有走 shell/validate-ip.sh"
fi

# 版本 allowlist 必须与 digest 映射一致, 否则会出现"校验放行但取不到 digest"
choice_versions=$(sed -n 's/^          - \(25\.12\.[0-9]*\)$/\1/p' "$WORKFLOW" | sort)
digest_versions=$(sed -n 's/^            \(25\.12\.[0-9]*\)) digest=.*/\1/p' "$WORKFLOW" | sort)
if [ -n "$choice_versions" ] && [ "$choice_versions" = "$digest_versions" ]; then
  ok "版本 allowlist 与 digest 映射一致"
else
  bad "版本 allowlist 与 digest 映射不一致(choice 放行的版本必须有 digest)"
fi

# ================================================================
# 12. 供应链: 第三方 action 固定到 40 位 commit SHA, 更新走 Dependabot
# ================================================================
bad_actions=$(grep -hE '^[[:space:]]+uses:' "$WORKFLOW" "$TEST_WF" "$CLEAN" \
  | grep -vE '@[0-9a-f]{40}([[:space:]]|$)' || true)
if [ -z "$bad_actions" ]; then
  ok "所有 action 都固定到 commit SHA"
else
  bad "以下 action 没固定到 SHA: $bad_actions"
fi

DEPENDABOT="$REPO_ROOT/.github/dependabot.yml"
if [ -f "$DEPENDABOT" ] && grep -q 'github-actions' "$DEPENDABOT"; then
  ok "Dependabot 配置了 github-actions 更新"
else
  bad "没有 dependabot.yml, SHA 固定后版本更新会断掉"
fi

# 分组 + 并发上限: 不加分组时每个 action 各提一个 PR, 没合的那些分支会一直挂在
# 分支列表里(2026-12 就出现过一次); 上限则是防止某周集中升级把 PR 列表铺满。
if grep -q '^    groups:$' "$DEPENDABOT" 2>/dev/null &&
   grep -q '^          - "\*"$' "$DEPENDABOT" 2>/dev/null &&
   grep -q '^    open-pull-requests-limit: 2$' "$DEPENDABOT" 2>/dev/null; then
  ok "Dependabot 按组提 PR, 且 open-pull-requests-limit=2"
else
  bad "Dependabot 没分组或没限制并发, 升级会散成一堆独立分支"
fi

# ================================================================
# 13. 构建元数据: build-info.json 必须由脚本生成并随 release 上传
# ================================================================
if [ -f "$REPO_ROOT/shell/build-info.sh" ]; then
  ok "存在 shell/build-info.sh"
else
  bad "缺少 shell/build-info.sh"
fi
if [ "$(grep -c 'sh shell/build-info.sh' "$WORKFLOW")" -ge 2 ]; then
  ok "img 与 ISO 两条链路都生成 build-info.json"
else
  bad "只有一条链路生成 build-info.json(img/ISO 需各一处)"
fi
if grep -qF 'dist/*' "$WORKFLOW"; then
  ok "build-info.json 随 dist/* 一起上传"
else
  bad "发布资产没有覆盖 dist/*, build-info.json 不会上传"
fi

# ================================================================
# 14. ISO 装机不设 root 密码: 构建期标记必须由 iso 链路写入
# ================================================================
# ISO 装出来的系统要求 root 空密码(装机时人就在本机); 固件侧靠一个标记文件判断,
# 标记由 workflow 在构建 iso 时写进 files/。两侧文件名必须对齐, 否则固件会照常
# 生成随机密码, 而发布说明写着"密码 无" —— 用户在单网口机器上会被锁在外面。
if grep -qF 'files/etc/imm-iso-installer.flag' "$WORKFLOW" \
   && grep -qF '/etc/imm-iso-installer.flag' "$REPO_ROOT/files/etc/uci-defaults/99-custom.sh"; then
  ok "ISO 免密码标记: 构建侧与固件侧文件名一致"
else
  bad "ISO 免密码标记两侧文件名不一致(files/etc/imm-iso-installer.flag 必须映射到 /etc/imm-iso-installer.flag)"
fi

# 标记只能给 iso 链路: 写多了会让 img 直刷的固件也不设密码, 单网口设备直接空密码接入上游网段。
if grep -A2 'name: Mark ISO-installed firmware' "$WORKFLOW" | grep -qF "if: inputs.output_format == 'iso'"; then
  ok "免密码标记只在 output_format=iso 时写入"
else
  bad "免密码标记没有被 output_format=iso 约束, img 直刷会跟着不设密码"
fi

# 标记文件误提交 = 所有 img 固件都不再设密码(单网口设备空密码接上游网段), 必须被忽略。
if grep -qxF '/files/etc/imm-iso-installer.flag' "$REPO_ROOT/.gitignore"; then
  ok "免密码标记被 .gitignore 排除(误提交会让 img 固件也不设密码)"
else
  bad "免密码标记没进 .gitignore, 误提交后所有 img 固件都不再设密码"
fi

echo
echo "workflow-ci-test: 通过 $pass, 失败 $fail"
[ "$fail" -eq 0 ] || exit 1
