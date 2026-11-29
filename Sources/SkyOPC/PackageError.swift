import SkyZip

public enum PackageError: Error, Equatable, Sendable {
    case passwordProtected
    case legacyOLE
    case zip(ZipError)
    case missingPart(String)
    case malformedXML(part: String, line: Int, reason: String)
    case partLimit(String)
}
