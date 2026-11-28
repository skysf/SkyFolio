# md4c

- 上游 [mity/md4c](https://github.com/mity/md4c)，标签 v0.6.0，提交 [7fc1815](https://github.com/mity/md4c/commit/7fc1815a5eeba2af7d6120a76202bf59f3b6e6e4)。
- 2026-11-29 由 Codex 核对上游并收录。MIT，原许可证见 [LICENSE](LICENSE)。复制解析器和实体表，头文件移入 `include/`，新增 Clang 模块表供 SwiftPM 导入。HTML 由 Swift 按共用文档模型和预览规则生成。
- 回移上游 [f353ad6](https://github.com/mity/md4c/commit/f353ad670e3b)，避免脚注互相引用时把标签表指向的定义移走。
