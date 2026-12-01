# 外部审视第 1 轮：新人构建路径

只读以下入口，以及它们直接引用的脚本与文档：
- README.md、docs/README.md
- asr/tools/HARMONY_TOOLCHAIN.md、asr/tools/*.sh
- docs/android-sdk-delivery-runbook.md、asr/android/README.md、asr/harmony/README.md
- delivery/harmony-dingqiao/delivery/build_install_smoke.sh

问题：
1. 一个没有任何背景的工程师按这些文档，能否从零完成：取得依赖、编译两端 SDK、签名并安装 Demo 到真机？在哪一步会卡住，缺的是什么？
2. 哪些脚本有文档没写的前置条件、副作用或会覆盖其它产物（例如一个脚本顺手替换了另一个库）？
3. 文档之间互相矛盾或已过期的地方。
4. 报错信息能否让新人自己定位问题。
