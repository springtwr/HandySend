# 隐私声明弹窗真机验证

> 隶属 [permissions.md](../architecture/permissions.md)「运行时权限与首次启动引导」；本文记录隐私托管场景的本地真机验证步骤与临时 metadata 配置。

- 本地调试包或未接入隐私托管时 `getAppPrivacyMgmtInfo` 报 1006700003，`isPrivacyAgreed()` 按已签署处理；模拟器不支持隐私管理服务，普通调试看不到隐私弹窗属正常现象
- 未上架或需本地真机验证时，可在 debug 包的 `entry/src/main/module.json5` 临时添加 `module.metadata`：`appgallery_privacy_hosted` 设为 `1`，`appgallery_privacy_link_privacy_statement` 配置 https 隐私声明链接，可选配置 `appgallery_privacy_link_user_agreement`；
  在真机可用应用市场与联网状态下经 hdc 安装即可模拟隐私托管。验证后必须移除这些临时 metadata，不随发布配置提交
- 验证步骤：全新安装启动后系统先弹标准化隐私弹窗，签署前日志显示等待隐私且不出现权限引导半屏与系统权限弹窗；点击取消应用退出，重启仍弹隐私弹窗；点击同意后系统发出 `usual.event.PRIVACY_STATE_CHANGED`，应用退订并展示首次权限引导半屏且不自动弹权限
- 重复验证可通过调试入口调用 `privacyManager.disableService()` 撤销同意记录，再 force-stop/重启应用，无需重复上传应用市场测试版本
