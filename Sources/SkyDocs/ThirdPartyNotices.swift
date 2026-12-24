import Foundation

/// 搬进 `ThirdParty/` 的开源代码的许可声明（设计第 7 条）。MIT 这类许可证要求分发时带上版权声明：
/// Mac 的关于窗口、iPhone 和 iPad 的「About」显示的都是这一份；App 包和 DMG 里的 THIRD-PARTY-NOTICES.txt 由
/// `scripts/build-app.sh` 直接从 `ThirdParty/*/LICENSE` 拼。
///
/// 写成代码、不做成资源文件：Mac 的 App 是脚本组装的，移动端是 Xcode 工程，一份字符串两边都不用另外配资源。
/// 自检逐字核对它和 `ThirdParty/` 里的原文件（ThirdPartyNoticeChecks）：搬了新代码忘了写在这里，自检会红。
public struct ThirdPartyNotice: Identifiable, Sendable {
    /// `ThirdParty/` 里的文件夹名。
    public let name: String
    public let use: String
    public let license: String

    public var id: String { name }

    public static let all: [ThirdPartyNotice] = [
        ThirdPartyNotice(name: "md4c", use: "Markdown parser", license: """
            # The MIT License (MIT)

            Copyright © 2016-2026 Martin Mitáš

            Permission is hereby granted, free of charge, to any person obtaining a
            copy of this software and associated documentation files (the “Software”),
            to deal in the Software without restriction, including without limitation
            the rights to use, copy, modify, merge, publish, distribute, sublicense,
            and/or sell copies of the Software, and to permit persons to whom the
            Software is furnished to do so, subject to the following conditions:

            The above copyright notice and this permission notice shall be included
            in all copies or substantial portions of the Software.

            THE SOFTWARE IS PROVIDED “AS IS”, WITHOUT WARRANTY OF ANY KIND, EXPRESS
            OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
            FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL
            THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
            LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
            FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS
            IN THE SOFTWARE.
            """),
    ]
}
