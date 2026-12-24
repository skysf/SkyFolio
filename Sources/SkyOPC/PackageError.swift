import SkyZip

public enum PackageError: Error, Equatable, Sendable {
    case passwordProtected
    case legacyOLE
    case zip(ZipError)
    case missingPart(String)
    case malformedXML(part: String, line: Int, reason: String)
    case partLimit(String)
    /// 重新打的包读回来和要写的对不上：哪个部件。
    case rewriteMismatch(String)
}
