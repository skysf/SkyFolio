# M8 Word 只读真机检查

[Fixtures/Documents](../../Fixtures/Documents/SOURCE.md) 中的五份 Word 样例均由 Microsoft Word 保存。
将这些样例复制到三端各测一次，保留原始样例用于比较。

1. 在 Mac 从 Finder 或「File → Open…」打开，在 iPad、iPhone 分别从本地 Files 和 iCloud Drive 打开。
   确认系统预览能翻阅正文，在 `WordTable.docx` 能看见四格表。确认关闭预览后能照常打开工作簿。
2. Mac 上用 `skyfolio` 打开文件并用 `get_status` 确认只读。用 `read_document table=t1` 读取
   `WordTable.docx`，右下格是「Bottom right」。用 `find_in_document` 找到该表，`show` 将 Quick Look 窗口移到前面。
3. 分别为 `WordFootnotes.docx`、`WordComments.docx` 和 `WordRevisions.docx` 传 `include` 的
   `footnotes`、`comments` 或 `revisions`。核对脚注、批注正文及其所在块，核对修订作者和接受后的正文。修订样例显示「2」，删除的「1」在修订里。
4. 关闭预览后，核对 Mac 的保存、另存和复原菜单禁用。逐一用 `cmp` 将三端用过的 Word 文件和原样例比较。
