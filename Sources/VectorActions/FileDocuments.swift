import Foundation
import AppKit
import PDFKit

/// Text in and out of files: plain text, the rich formats AppKit knows, and PDF (read only).
enum FileDocuments {
    static func write(_ text: String, to u: URL) throws {
        switch u.pathExtension.lowercased() {
        case "rtf", "docx", "doc", "odt", "html", "htm", "rtfd":
            let s = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 13)])
            let type: NSAttributedString.DocumentType
            switch u.pathExtension.lowercased() {
            case "docx": type = .officeOpenXML
            case "doc": type = .docFormat
            case "odt": type = .openDocument
            case "html", "htm": type = .html
            case "rtfd": type = .rtfd
            default: type = .rtf
            }
            let w = try s.fileWrapper(from: NSRange(location: 0, length: s.length), documentAttributes: [.documentType: type])
            try w.write(to: u, options: .atomic, originalContentsURL: nil)
        default:
            try text.write(to: u, atomically: true, encoding: .utf8)
        }
    }

    /// `spoken` is how errors name the file.
    static func readText(_ u: URL, spoken: @autoclosure () -> String) throws -> String {
        let ext = u.pathExtension.lowercased()
        if ext == "pdf" {
            guard let d = PDFDocument(url: u) else { throw FileOpError("cannot open the PDF \(spoken())") }
            return (d.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if ["rtf", "rtfd", "doc", "docx", "odt", "html", "htm", "webarchive", "pages"].contains(ext) {
            if let s = try? NSAttributedString(url: u, options: [:], documentAttributes: nil) { return s.string }
            // textutil knows a few more (and is what Finder's Quick Look uses for some).
            if let t = FinderQuery.run("/usr/bin/textutil", ["-convert", "txt", "-stdout", u.path], timeout: 5) { return t }
            throw FileOpError("cannot read the text of \(spoken())")
        }
        var enc = String.Encoding.utf8
        if let s = try? String(contentsOf: u, usedEncoding: &enc) { return s }
        if let s = try? String(contentsOf: u, encoding: .isoLatin1) { return s }
        throw FileOpError("\(spoken()) is not a text file")
    }
}
