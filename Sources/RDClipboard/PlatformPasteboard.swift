import Foundation
import RDConnection

#if os(macOS)
import AppKit

/// `NSPasteboard.general` adapter. Must be used on the main queue.
public final class SystemPasteboard: PasteboardAdapter {
    private let pasteboard: NSPasteboard

    public init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    public var changeCount: Int { pasteboard.changeCount }

    public func readItems(maxBytes: Int) -> [ClipboardItem] {
        var items: [ClipboardItem] = []
        var total = 0
        func add(_ type: ClipboardItemType, _ data: Data?) {
            guard let data, !data.isEmpty, total + data.count <= maxBytes else { return }
            total += data.count
            items.append(ClipboardItem(type: type, data: data))
        }
        // Text-like representations first: they are small and the most common.
        add(.plainText, pasteboard.string(forType: .string).map { Data($0.utf8) })
        add(.url, pasteboard.string(forType: .URL).map { Data($0.utf8) })
        add(.rtf, pasteboard.data(forType: .rtf))
        add(.html, pasteboard.data(forType: .html))
        if let png = pasteboard.data(forType: .png) {
            add(.png, png)
        } else if let tiff = pasteboard.data(forType: .tiff),
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) {
            add(.png, png)
        }
        return items
    }

    @discardableResult
    public func write(_ items: [ClipboardItem]) -> Int {
        pasteboard.clearContents()
        for item in items {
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
        return pasteboard.changeCount
    }
}

#elseif canImport(UIKit)
import UIKit

/// `UIPasteboard.general` adapter. Must be used on the main queue.
public final class SystemPasteboard: PasteboardAdapter {
    public init() {}

    public var changeCount: Int { UIPasteboard.general.changeCount }

    public func readItems(maxBytes: Int) -> [ClipboardItem] {
        var items: [ClipboardItem] = []
        var total = 0
        func add(_ type: ClipboardItemType, _ data: Data?) {
            guard let data, !data.isEmpty, total + data.count <= maxBytes else { return }
            total += data.count
            items.append(ClipboardItem(type: type, data: data))
        }
        let pb = UIPasteboard.general
        if pb.hasStrings { add(.plainText, pb.string.map { Data($0.utf8) }) }
        if pb.hasURLs { add(.url, pb.url.map { Data($0.absoluteString.utf8) }) }
        if pb.hasImages { add(.png, pb.image?.pngData()) }
        return items
    }

    @discardableResult
    public func write(_ items: [ClipboardItem]) -> Int {
        var dict: [String: Any] = [:]
        for item in items {
            switch item.type {
            case .plainText: dict["public.utf8-plain-text"] = String(data: item.data, encoding: .utf8)
            case .url: dict["public.url"] = String(data: item.data, encoding: .utf8).flatMap(URL.init(string:))
            case .rtf: dict["public.rtf"] = item.data
            case .html: dict["public.html"] = item.data
            case .png: dict["public.png"] = item.data
            }
        }
        UIPasteboard.general.items = [dict.compactMapValues { $0 }]
        return UIPasteboard.general.changeCount
    }
}
#endif
