// swift-tools-version: 6.0
import PackageDescription
import Foundation

// 自检换入口、共用生产源文件，由 SPM 正常链接；不依赖任何构建目录里的对象文件布局。
let uiChecks = ProcessInfo.processInfo.environment["SKYSHEET_UI_CHECKS"] == "1"
let otherChecks = (try? FileManager.default.contentsOfDirectory(atPath: "Sources/SkySheetChecks"))?
    .filter { $0 != "UI" && $0 != "Harness.swift" }.map { "SkySheetChecks/" + $0 } ?? []

// SkySheet：给 AI 用的轻量 macOS 表格。模块怎么分、为什么这么分见设计第三节
// （docs/plans/2026-10-08-skysheet-design.md）。
// 不从包管理器下载第三方依赖（设计第 7 条）。压缩用 Compression，SQL 查询用 SQLite3。
let package = Package(
    name: "SkySheet",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        // Mac 文档和 iPhone / iPad 共用的文件、公式与显示规则。移动端只链接这个产品。
        .library(name: "SkyFolioWorkbook", targets: ["SkySheetCore", "SkySheetFiles", "SkySheetDisplay"]),
        .library(name: "SkyFolioTheme", targets: ["SkyFolioTheme"]),
        .library(name: "SkyFolioDocuments", targets: ["SkyDocs", "SkyMarkdown", "SkyRichText", "SkyWord", "SkySlides", "SkyDocumentPreview", "SkyText", "SkyPDF", "SkyPDFEditor", "SkyOfficeEditor"]),
        .executable(name: "SkySheet", targets: ["SkySheet"]),
        // AI 客户端启动的 MCP 小程序，打包进 SkyFolio.app/Contents/Helpers/。
        .executable(name: "skyfolio-mcp", targets: ["SkySheetMCP"]),
    ],
    targets: [
        .target(name: "SkyFolioTheme"),
        .target(name: "SkyText"),
        .target(name: "SkyDocs"),
        .target(name: "MD4C", path: "ThirdParty/md4c", exclude: ["LICENSE", "SOURCE.md"]),
        .target(name: "SkyMarkdown", dependencies: ["SkyDocs", "SkyText", "MD4C"]),
        // Word 和 PPT 共用的：文字里的位置、格式改动、要加的内容、编辑会话、画网页的零碎。
        .target(name: "SkyRichText", dependencies: ["SkyDocs", "SkyOPC"]),
        .target(name: "SkyWord", dependencies: ["SkyDocs", "SkyOPC", "SkyRichText"]),
        // PPT：打开、改、画成网页、给 AI 读。
        .target(name: "SkySlides", dependencies: ["SkyDocs", "SkyOPC", "SkyRichText"]),
        .target(name: "SkyDocumentPreview", dependencies: ["SkyDocs", "SkyMarkdown"]),
        // PDF：标注模型、导出、草稿、给 AI 读的文字。只用系统的 PDFKit，三端共用。
        .target(name: "SkyPDF", dependencies: ["SkyDocs"]),
        // PDF 的编辑界面（SwiftUI），三端共用；文件、面板和窗口由各端宿主负责。
        .target(name: "SkyPDFEditor", dependencies: ["SkyPDF", "SkyFolioTheme"]),
        // Word、PPT 的编辑界面，三端共用：网页视图负责显示和输入，改动都在 SkyWord、SkySlides 里做；工具栏是 SwiftUI。
        .target(name: "SkyOfficeEditor", dependencies: ["SkyRichText", "SkyWord", "SkySlides", "SkyDocs", "SkySheetFiles", "SkyFolioTheme"]),
        // zip 读写：xlsx 本质上是一个 zip 包。
        .target(name: "SkyZip"),
        .target(name: "SkyOPC", dependencies: ["SkyZip"]),
        // 值类型的工作簿模型、公式引擎和函数库、数字格式。不碰任何文件格式。
        .target(name: "SkySheetCore"),
        // xlsx、csv 读写：把文件变成 SkySheetCore 的模型。
        .target(name: "SkySheetFiles", dependencies: ["SkySheetCore", "SkyZip", "SkyOPC", "SkyText", "SkyDocs", "SkyRichText", "SkyWord", "SkySlides"]),
        // 画表格要做的决定：颜色换算、样式继承、行列几何、格子显示成什么。和 AppKit 无关，自检能测。
        .target(name: "SkySheetDisplay", dependencies: ["SkySheetCore"]),
        // MCP 协议、工具清单（唯一一份）、和 App 之间的通道。小程序和 App 共用，只依赖 Foundation。
        .target(name: "SkySheetMCPKit"),
        // skyfolio-mcp：握手和工具清单当场回，工具调用转给 App。
        .executableTarget(name: "SkySheetMCP", dependencies: ["SkySheetMCPKit"]),
        // App：文档、窗口、表格视图（AppKit + SwiftUI）、AI 层。打包见 scripts/build-app.sh。
        .executableTarget(
            name: "SkySheet",
            dependencies: ["SkySheetCore", "SkySheetFiles", "SkySheetDisplay", "SkySheetMCPKit", "SkyZip", "SkyFolioTheme",
                           "SkyDocs", "SkyMarkdown", "SkyRichText", "SkyWord", "SkySlides", "SkyDocumentPreview", "SkyText", "SkyPDF", "SkyPDFEditor", "SkyOfficeEditor"],
            path: uiChecks ? "Sources" : "Sources/SkySheet",
            exclude: uiChecks ? ["SkySheet/App/main.swift", "SkySheetCore", "SkySheetFiles", "SkySheetDisplay", "SkySheetMCPKit",
                                 "SkyZip", "SkyOPC", "SkySheetMCP", "SkyFolioTheme", "SkyText", "SkyDocs",
                                 "SkyMarkdown", "SkyRichText", "SkyWord", "SkySlides", "SkyDocumentPreview", "SkyPDF", "SkyPDFEditor", "SkyOfficeEditor"] + otherChecks : [],
            sources: uiChecks ? ["SkySheet", "SkySheetChecks/UI", "SkySheetChecks/Harness.swift"] : nil
        ),
        // 自检。本机只有命令行工具，没有 XCTest，也没有 Swift Testing（设计第十二节），
        // 所以是一个可执行程序：全过退出码 0。scripts/check-all.sh 调它，CI 也跑同一个。
    ] + (uiChecks ? [] : [
        .executableTarget(
            name: "SkySheetChecks",
            dependencies: ["SkyZip", "SkyOPC", "SkySheetCore", "SkySheetFiles", "SkySheetDisplay", "SkySheetMCPKit",
                           "SkyDocs", "SkyMarkdown", "SkyRichText", "SkyWord", "SkySlides", "SkyText", "SkyPDF"],
            // AppKit 自检使用另一个入口；主自检不需要 AppKit。
            exclude: ["UI"]
        ),
    ])
)
