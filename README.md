# 钥匙库

本地优先的 iOS 个人凭据与 AI Key 管理 App，可选自建 Mac 后端。项目仍在开发中。当前版本为 v43。这是源码快照，不含签名、配对资料或可安装包。

## v37–v43 的变化

状态会定时免费重验。上次检查结果过期后，不再显示为绿色；只有旧模型可用或属于免费账号时标黄。判定时会区分账号暂停和只拒绝特定请求的情况。

## 构建与测试

在安装了 Xcode 和 iOS 模拟器平台的 Mac 上，打开 ios-vault/Vault.xcodeproj，选择 Vault 和 iOS 17 或更高版本的模拟器运行。真机需要自行配置签名和唯一的 Bundle ID。

从仓库根目录执行以下命令。后端使用 Python 3 和 Swift；仅运行 iOS 本地模式不需要启动后端。

~~~sh
swiftc mac-vault/vault_crypto.swift -o mac-vault/vault-crypto
mac-vault/vault-crypto self-test
/usr/bin/python3 -B mac-vault/tests/run_all.py
zsh ios-vault/VaultTests/check.sh
~~~

Swift 检查会读取 mac-vault/tests/verdicts.json，并核对手机和 Mac 的判定是否一致。修改 mac-vault/verdict_rules.json 后，运行 `python3 mac-vault/tests/sync_verdicts.py` 更新手机端规则，再重新测试。

## 目录

- ios-vault/Vault：App 源码和资源。VaultTests 是独立 Swift 逻辑检查，VaultUITests 是 Xcode 界面测试；部分界面测试依赖一次性模拟后端，缺少环境时会跳过。
- mac-vault：可选后端和加密辅助程序。tests、v2 和 v2-sync 包含隔离测试及其模拟数据；relay_engine 是第三方组件的离线适配。

示例标识和存储位置与原安装不同。后端的隧道监听需要显式设置 KEYVAULT_TAIL_HOST，本快照不含部署配置。请先用合成数据验证，不要直接连接已有凭据库。

暂未选定开源许可。第三方素材和组件的条款见两个子目录中的 THIRD_PARTY_NOTICES.md。
