import AppKit
import Foundation
import RDProtocol

/// Puts clipboard content sent by a client on this Mac's general pasteboard.
enum ClipboardWriter {
    static func apply(_ payload: ClipboardPayload) {
        DispatchQueue.main.async {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            for item in payload.items {
                switch item.type {
                case .plainText:
                    if let s = String(data: item.data, encoding: .utf8) { pasteboard.setString(s, forType: .string) }
                case .url:
                    if let s = String(data: item.data, encoding: .utf8) { pasteboard.setString(s, forType: .URL) }
                case .rtf:
                    pasteboard.setData(item.data, forType: .rtf)
                case .html:
                    pasteboard.setData(item.data, forType: .html)
                case .png:
                    pasteboard.setData(item.data, forType: .png)
                }
            }
        }
    }
}
