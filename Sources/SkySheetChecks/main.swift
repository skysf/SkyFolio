import Foundation

// 崩溃和超时输入隔离运行，普通断言留在当前进程。
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--bounded-check" {
    boundedCheckCase(CommandLine.arguments[2])
    finishChecks()
}
// 拿一整个文件夹由 Excel 存的工作簿对照（比如 IronCalc 的 calc_tests），列出算得和 Excel 不一样的。查函数时在本机用，CI 不跑。
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--compare-excel" {
    compareFolderWithExcel(URL(fileURLWithPath: CommandLine.arguments[2]))
    exit(0)
}
if CommandLine.arguments.contains("--table-blocks") {
    tableBlockRegressionChecks()
    finishChecks()
}

if CommandLine.arguments.contains("--format-regressions") {
    formatRegressionChecks()
    finishChecks()
}
if CommandLine.arguments.contains("--formula-support") {
    formulaCompatibilityChecks()
    formulaChecks()
    circularChecks()
    functionChecks()
    storedFormulaChecks()
    mcpChecks()
    finishChecks()
}
if CommandLine.arguments.contains("--formula-checks") {
    tableReferenceChecks()
    arrayFormulaChecks()
    formulaChecks()
    functionChecks()
    finishChecks()
}
if CommandLine.arguments.contains("--financial-regressions") {
    financialRegressionChecks()
    financialChecks()
    finishChecks()
}

if CommandLine.arguments.contains("--workspace") {
    workspaceChecks()
    mcpChecks()
    claudeDesktopConfigChecks()
    workBuddyConfigChecks()
    thirdPartyNoticeChecks()
    boundedLineReaderChecks()
    finishChecks()
}

// 拿一整个文件夹的 .pptx 试着打开、乱改、存出来，另外用别的程序检查。
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--try-slides" {
    trySlides(in: URL(fileURLWithPath: CommandLine.arguments[2]))
    finishChecks()
}
if CommandLine.arguments.contains("--slide-editing") {
    slideChecks()
    finishChecks()
}
if CommandLine.arguments.contains("--word-editing") {
    wordChecks()
    wordEditChecks()
    finishChecks()
}

if CommandLine.arguments.contains("--markdown-writing") {
    markdownChecks()
    markdownWritingChecks()
    mcpChecks()
    finishChecks()
}

if CommandLine.arguments.contains("--touch-editing") {
    touchEditingChecks()
    finishChecks()
}

if CommandLine.arguments.contains("--pdf") {
    pdfChecks()
    finishChecks()
}
// 重新生成 PDF 样例。输出和仓库里的样例逐字节比（PDFTextChecks）。
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--write-pdf-sample" {
    do { try harborGuidePDF().write(to: URL(fileURLWithPath: CommandLine.arguments[2])) } catch { print(error); exit(1) }
    exit(0)
}

if CommandLine.arguments.contains("--readers") {
    markdownChecks()
    wordChecks()
    pdfChecks()
    workspaceChecks()
    mcpChecks()
    xlsxReadChecks()
    namespaceChecks()
    exactTextChecks()
    xlsxWriteChecks()
    csvRegressionChecks()
    finishChecks()
}

// 全部自检的入口（设计第十二节）。每一块写在自己的 *Checks.swift 里，这里只按顺序调用。
// 跑法：swift run --arch arm64 SkySheetChecks（或 scripts/check-all.sh，CI 跑的也是它）。

zipChecks()
formatChecks()
formulaChecks()
formulaCompatibilityChecks()
tableReferenceChecks()
arrayFormulaChecks()
circularChecks()
functionChecks()
conditionalRegressionChecks()
textRegressionChecks()
tableBlockRegressionChecks()
dateRegressionChecks()
formatRegressionChecks()
lookupRegressionChecks()
inputRegressionChecks()
csvRegressionChecks()
financialRegressionChecks()
functionRegressionChecks()
financialChecks()
xlsxReadChecks()
namespaceChecks()
editingChecks()
touchEditingChecks()
rowColumnChecks()
xlsxWriteChecks()
storedFormulaChecks()
structureLockChecks()
aiPropertiesChecks()
safetyStoreChecks()
aiCoreChecks()
aiSafetyChecks()
markdownChecks()
markdownWritingChecks()
wordChecks()
wordEditChecks()
pdfChecks()
workspaceChecks()
mcpChecks()
claudeCodeConfigChecks()
claudeDesktopConfigChecks()
workBuddyConfigChecks()
thirdPartyNoticeChecks()
boundedLineReaderChecks()
goldenLoanChecks()
sharedWorkbookChecks()
displayChecks()
csvChecks()
performanceChecks()
largeSheetChecks()
selectionSumChecks()
exactTextChecks()
developerToolChecks()
finishChecks()
