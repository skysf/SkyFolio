# SkyFolio

一个给 AI 用的轻量文件 App。Mac、iPad 和 iPhone 支持读写 Excel（.xlsx）、CSV 和 TSV，读写 Word（.docx）、PowerPoint（.pptx）和 Markdown（.md、.markdown），给 PDF 加文字和图片并导出成新文件。
Mac 上的 AI 可以通过 MCP 读表、计算并把结果写进新工作表，也能按章节读取、搜索和修改 Word、PowerPoint、Markdown。

Mac 和 SkyFolio 移动预览版在编辑提交后自动保存。关闭文件再打开，仍可从 Mac 的「File → Version History」或移动端的「… → Version History」恢复某一步。每次写回前都会核对生成的文件，首次覆盖前会备份原件。PDF 不写回原文件：没导出的标注自动存在本机，导出时另存新文件。其他软件修改过原件时，自己的编辑保留在本机历史里。

Mac 上 AI 在获准的工作表中所做的改动同样自动保存。历史会标出一段 AI 修改开始前的版本，不满意可以恢复到那里。底栏和 AI 看到的是同一个保存状态，没存成时两边都写明原因。

CSV 和 TSV 交给其他软件时带第一张表的值。本机历史另外保留公式、样式和其他工作表，需要把这些内容带到另一台设备时可以另存为 xlsx。

Claude Code 通过 MCP（`skyfolio`，21 个工具）读表、跑 SQL、算公式，把结果写进紫色页签的新 sheet，原始 sheet 对它只读。
它也能按页读 PDF 的文字，读 Word 的表格、脚注、批注和修订，在 Word、PowerPoint 和 Markdown 里改字、加段落、加页、填表格，每一步都能撤销。设置（⌘,）里点「Connect」就连上 Claude Code，
Claude 桌面版的聊天那一行同样一点（重启一次 Claude）。
设计见 [docs/plans/2026-10-08-skysheet-design.md](docs/plans/2026-10-08-skysheet-design.md)。

- Mac 支持 macOS 15 及以上、Apple 芯片。移动目标支持 iOS / iPadOS 18 及以上。
- 构建无需从包管理器下载依赖。Markdown 解析器 [md4c](ThirdParty/md4c/SOURCE.md) 随源代码提供。
- 许可证：AGPL-3.0

---

SkyFolio edits Excel (.xlsx), CSV and TSV workbooks, Word documents (.docx), PowerPoint presentations (.pptx) and Markdown, and adds text and images to PDFs (exported as a new file;
the original never changes), on Mac, iPad and iPhone. Edits autosave with local version history, backups and read-back verification,
and anything SkyFolio doesn't understand in a Word, PowerPoint or Excel file is kept byte for byte.
On Mac, AI clients connect through MCP (`skyfolio`, 21 tools; Settings → Connect) to analyze spreadsheets, write
results to new sheets, and read, search or edit documents.
