# 外部审视第 1 轮（新人构建路径）· 审前预计清单

写于 2026-12-01，审视触发之前。放在仓库外，避免被审视会话读到；审后与处置表一起入库。

预计会被指出的点（按我认为的可能性排序）：
1. 鸿蒙签名配置：文档要求 HARMONY_SIGNING_CONFIG 指向 .secure/ 下的文件，但 .secure 不在仓库，没有任何文档说明这些文件怎么生成、找谁要。新人到签名这一步必停。
2. 模型包获取：bundle 在 COS，受限包要客户端解密，密钥在 storage.ini；文档对"第一次怎么拿到模型"没有连贯说明，可能还残留 OBS 时代的路径。
3. 05_package_har_libs.sh 会把派生树里的预编译 libonnxruntime.so 覆盖进 SDK，脚本注释和工具链文档都没写（本周刚撞过）。
4. build_install_smoke.sh 用 cp -cR 整目录拷贝，连 asr/harmony/*/build 缓存一起拷，改了 ArkTS 不删缓存会装到旧代码；文档没写。
5. 安卓 JAVA_HOME：设成 JetBrains Runtime 会失败，文档没有写明要用哪个 JDK；调试包挂测试需要 -PdingqiaoDebugUseReleaseSigning，散落在记忆里而不是文档里。
6. Demo 授权：安卓 Demo 需要 DINGQIAO_DEMO_CERT_SHA256，鸿蒙 Demo 需要设备 ID 文件，新人不知道这两个值从哪来。
7. 派生 sherpa 源码树：prepare_sherpa_source.sh、补丁应用、离线 FetchContent、cmake 4 需要 CMAKE_POLICY_VERSION_MINIMUM，这些坑没有进文档。
8. Python 环境：主机评测需要多个 venv（ORT 1.16.3 / 1.24.3、speaker），各自用途与创建方式没有一处写全；本机 PyPI 不通这类环境假设也没写。
9. 顶层 README 与 docs/README 的索引有过期条目（TTS 版本线、已迁移的文档路径）。
10. HAP 预检报"sherpa native library differs from the verified local library"时，报错没有提示应 make install/strip，新人无法自行定位。
11. asr/tools 里脚本之间的依赖顺序（03 → 04 → 05）只靠文件名编号暗示，缺少一页"从零到安装"的顺序清单。
12. 两端 README 对"最小可运行配置"的描述不一致（鸿蒙要 DevEco CLI 独立 CLT，安卓要 local.properties），没有统一入口。

预计不会被指出但其实存在的：
- 工具链文档里写的 DevEco CLI 版本号可能已落后于实际使用版本（需要审视者去查版本，一般不会）。
