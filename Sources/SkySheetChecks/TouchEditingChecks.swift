import Foundation
import SkySheetCore
import SkySheetDisplay

/// iPhone、iPad 上写公式的省事规则（FormulaTouchEntry）和深色外观的格子配色（CellPalette），都是 2026-12-17 作者定的。
/// 跑法：`swift run --arch arm64 SkySheetChecks --touch-editing`。
@MainActor
func touchEditingChecks() {
    group("touch formula entry: opening a call, staying inside it, closing parentheses") {
        func caret(_ text: String) -> NSRange { NSRange(location: text.utf16.count, length: 0) }
        func opened(_ text: String) -> String? { FormulaTouchEntry.openingCall(in: text, selection: caret(text))?.text }

        checkEqual(opened("=sum"), "=sum(", "a typed function name gets its parenthesis")
        checkEqual(opened("=SUMIF"), "=SUMIF(", "upper case works too")
        checkEqual(opened("=A1+average"), "=A1+average(", "after an operator")
        checkEqual(opened("=IF(A1>0,sum"), "=IF(A1>0,sum(", "after a comma inside another call")
        checkEqual(FormulaTouchEntry.openingCall(in: "=sum", selection: caret("=sum")).map(\.caret),
                   NSRange(location: 5, length: 0), "caret lands after the parenthesis")
        check(opened("=sum(") == nil, "already open")
        check(opened("=summ") == nil, "not a supported function")
        check(opened("=myTotal") == nil, "defined names stay as typed")
        check(opened("=Sheet1!SUM") == nil, "a sheet-qualified name is not a function call")
        check(opened("=\"sum") == nil, "inside a text literal")
        check(opened("sum") == nil, "plain text, not a formula")
        let middle = "=sum+A1"
        check(FormulaTouchEntry.openingCall(in: middle, selection: NSRange(location: 4, length: 0)) != nil,
              "an operator after the caret still allows it")
        check(FormulaTouchEntry.openingCall(in: "=sumA1", selection: NSRange(location: 4, length: 0)) == nil,
              "an operand after the caret blocks it")
        check(FormulaTouchEntry.openingCall(in: "=sum", selection: NSRange(location: 1, length: 3)) == nil,
              "a selection, not a caret")

        check(FormulaTouchEntry.isInsideCall("=sum(A2", at: 5), "right after the parenthesis")
        check(FormulaTouchEntry.isInsideCall("=sum(A1,(A2", at: 9) == false, "a bare parenthesis inside the call")
        check(FormulaTouchEntry.isInsideCall("=sum(A1)+A2", at: 9) == false, "after the call closed")
        check(FormulaTouchEntry.isInsideCall("=A2", at: 1) == false, "no call at all")
        check(FormulaTouchEntry.isInsideCall("=IF(A1>0,SUM(A2", at: 13), "the innermost call counts")

        checkEqual(FormulaTouchEntry.closingParentheses("=sum(A2:A7"), "=sum(A2:A7)", "one missing")
        checkEqual(FormulaTouchEntry.closingParentheses("=IF(A1>0,SUM(A2:A7"), "=IF(A1>0,SUM(A2:A7))", "two missing")
        checkEqual(FormulaTouchEntry.closingParentheses("=SUM(A2:A7)"), "=SUM(A2:A7)", "balanced stays")
        checkEqual(FormulaTouchEntry.closingParentheses("=SUM(A2))"), "=SUM(A2))", "extra closing stays for the user to see")
        checkEqual(FormulaTouchEntry.closingParentheses("=\"(\"&A1"), "=\"(\"&A1", "parentheses in text do not count")
        checkEqual(FormulaTouchEntry.closingParentheses("hello ("), "hello (", "plain text is untouched")
        checkEqual(FormulaTouchEntry.closingParentheses("=\"open"), "=\"open", "unreadable formulas are untouched")
    }

    group("cell palette: light unchanged, dark cells readable") {
        let navy = RGBAColor(hex: "2C2E86")!, beige = RGBAColor(hex: "F7E3C5")!, red = RGBAColor(hex: "FF0000")!
        checkEqual(CellPalette.light.text(navy, fill: nil), navy, "light keeps the file's colors")
        checkEqual(CellPalette.light.edge(.black), .black, "light keeps border colors")
        checkEqual(CellPalette.light.fill(nil), .white, "light cells are white")

        let dark = CellPalette.dark
        checkEqual(dark.fill(nil), dark.background, "dark cells use the dark paper")
        checkEqual(dark.fill(beige), beige, "a file's own fill stays")
        checkEqual(dark.text(.black, fill: beige), .black, "text on a file's fill stays as the file has it")
        checkEqual(dark.text(.black, fill: nil), RGBAColor(hex: "FFEBDC")!, "default black text becomes the dark ink")
        for (name, color) in [("navy", navy), ("red", red), ("dark gray", RGBAColor(hex: "333333")!), ("brown", RGBAColor(hex: "664E49")!)] {
            let shown = dark.text(color, fill: nil)
            check(CellPalette.contrast(shown, dark.background) >= 6.99, "\(name) text is readable on dark cells")
        }
        let white = RGBAColor.white
        checkEqual(dark.text(white, fill: nil), white, "already light text stays")
        check(CellPalette.contrast(dark.edge(.black), dark.background) >= 4.49, "black borders show on dark cells")
        let lifted = dark.text(navy, fill: nil)
        check(lifted.blue > lifted.red && lifted.blue > lifted.green, "lightened navy keeps its hue")
    }
}
