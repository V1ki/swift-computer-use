import AppKit
import Foundation
import CUACore

/// Lazy pasteboard item provider synchronized with `NSCondition` so AppKit can
/// request promised data from pasteboard callbacks while `@MainActor` polls.
private final class PasteDataProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    enum Delivery {
        case pending
        case supplied
        case failed
        case closed
    }

    private let payloads: [NSPasteboard.PasteboardType: Data]
    private let condition = NSCondition()
    private var delivery: Delivery = .pending

    init(payloads: [NSPasteboard.PasteboardType: Data]) {
        self.payloads = payloads
    }

    func pasteboard(
        _ pasteboard: NSPasteboard?,
        item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
    ) {
        condition.lock()
        defer { condition.unlock() }
        guard delivery != .closed else { return }
        guard let data = payloads[type] else {
            if case .pending = delivery { delivery = .failed }
            return
        }
        if item.setData(data, forType: type) {
            delivery = .supplied
        } else if case .pending = delivery {
            delivery = .failed
        }
    }

    func close() {
        condition.lock()
        delivery = .closed
        condition.unlock()
    }

    var currentDelivery: Delivery {
        condition.lock()
        defer { condition.unlock() }
        return delivery
    }

    private func pollDelivery(nowNs: UInt64, deadlineNs: UInt64) -> Delivery {
        condition.lock()
        defer { condition.unlock() }
        if case .pending = delivery, nowNs >= deadlineNs {
            delivery = .closed
        }
        return delivery
    }

    @MainActor
    private static func pumpMainRunLoop() {
        _ = CFRunLoopRunInMode(.defaultMode, 0.002, true)
    }

    @MainActor
    func wait(
        timeoutMs: UInt64,
        requireConsumption: Bool,
        isOwned: () -> Bool
    ) async throws {
        let startNs = DispatchTime.now().uptimeNanoseconds
        let deadlineNs = startNs &+ (timeoutMs * 1_000_000)

        while true {
            try Task.checkCancellation()
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let state = pollDelivery(nowNs: nowNs, deadlineNs: deadlineNs)

            switch state {
            case .supplied:
                return
            case .failed:
                throw CUAError(code: .inputRejected, message: "Requested paste data could not be supplied")
            case .closed:
                if requireConsumption {
                    throw CUAError(
                        code: .inputRejected,
                        message: "Paste command was dispatched, but clipboard data was not read within 1000ms"
                    )
                }
                return
            case .pending:
                if !isOwned() {
                    if requireConsumption {
                        throw CUAError(
                            code: .inputRejected,
                            message: "Clipboard was modified externally before paste completed"
                        )
                    }
                    return
                }
                // Pump CFRunLoop sources and sleep 20ms on MainActor (macOS 12.3+ compatible, no ContinuousClock).
                Self.pumpMainRunLoop()
                let afterRunNs = DispatchTime.now().uptimeNanoseconds
                if afterRunNs < deadlineNs {
                    let sleepNs = min(20_000_000, max(1_000_000, deadlineNs - afterRunNs))
                    try await Task.sleep(nanoseconds: sleepNs)
                }
            }
        }
    }
}

/// Monterey-safe lazy clipboard paste with 32 MiB snapshot cap and ownership-guarded restoration.
enum ClipboardPaste {
    static let maxBytes = 33_554_432 // 32 MiB
    static let ownerType = NSPasteboard.PasteboardType("dev.v1ki.swiftcua.clipboard-owner")
    static let markdownType = NSPasteboard.PasteboardType("net.daringfireball.markdown")

    private struct SavedItem: Sendable {
        let values: [(NSPasteboard.PasteboardType, Data)]
    }

    @MainActor
    static func perform(
        pasteboard: NSPasteboard = .general,
        text: String,
        format: CUAPasteFormat,
        maxBytes: Int = ClipboardPaste.maxBytes,
        timeoutMs: UInt64 = 1_000,
        requireConsumption: Bool = true,
        triggerPaste: () throws -> Void
    ) async throws {
        try Task.checkCancellation()
        let utf8 = Data(text.utf8)
        guard utf8.count <= maxBytes else {
            throw CUAError(code: .inputRejected, message: "Paste payload exceeds 32 MiB clipboard limit")
        }

        let types: [NSPasteboard.PasteboardType]
        var payloads: [NSPasteboard.PasteboardType: Data] = [.string: utf8]
        switch format {
        case .text:
            types = [.string]
        case .html:
            types = [.html, .string]
            payloads[.html] = utf8
        case .md:
            types = [markdownType, .string]
            payloads[markdownType] = utf8
        }

        let originalChangeCount = pasteboard.changeCount
        let saved = try snapshot(pasteboard: pasteboard, maxBytes: maxBytes)
        guard pasteboard.changeCount == originalChangeCount else {
            throw CUAError(code: .inputRejected, message: "Clipboard changed while snapshotting; paste aborted")
        }

        let ownerUUID = Data(UUID().uuidString.utf8)
        let provider = PasteDataProvider(payloads: payloads)
        defer { provider.close() }

        let item = NSPasteboardItem()
        guard item.setDataProvider(provider, forTypes: types),
              item.setData(ownerUUID, forType: ownerType) else {
            throw CUAError(code: .inputRejected, message: "Could not prepare lazy pasteboard item")
        }

        let clearedCount = pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else {
            if pasteboard.changeCount == clearedCount {
                restore(saved, to: pasteboard)
            }
            throw CUAError(code: .inputRejected, message: "Could not publish pasteboard item")
        }

        let expectedChangeCount = pasteboard.changeCount
        let isOwned: () -> Bool = {
            pasteboard.changeCount == expectedChangeCount && pasteboard.data(forType: ownerType) == ownerUUID
        }

        do {
            guard isOwned() else {
                throw CUAError(code: .inputRejected, message: "Clipboard changed before paste command was dispatched")
            }
            try triggerPaste()
            try await provider.wait(
                timeoutMs: timeoutMs,
                requireConsumption: requireConsumption,
                isOwned: isOwned
            )
        } catch {
            provider.close()
            if isOwned() {
                restore(saved, to: pasteboard)
            }
            throw error
        }

        provider.close()
        if isOwned() {
            restore(saved, to: pasteboard)
        }
    }

    @MainActor
    private static func snapshot(pasteboard: NSPasteboard, maxBytes: Int) throws -> [SavedItem] {
        var total = 0
        var saved: [SavedItem] = []
        for item in pasteboard.pasteboardItems ?? [] {
            var values: [(NSPasteboard.PasteboardType, Data)] = []
            for type in item.types where type != ownerType {
                guard let data = item.data(forType: type) else { continue }
                guard data.count <= maxBytes - total else {
                    throw CUAError(
                        code: .inputRejected,
                        message: "Existing clipboard exceeds 32 MiB backup limit (\(maxBytes) bytes)"
                    )
                }
                total += data.count
                values.append((type, data))
            }
            if !values.isEmpty {
                saved.append(SavedItem(values: values))
            }
        }
        return saved
    }

    @MainActor
    private static func restore(_ saved: [SavedItem], to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        let items: [NSPasteboardItem] = saved.compactMap { original in
            guard !original.values.isEmpty else { return nil }
            let item = NSPasteboardItem()
            var wroteAny = false
            for (type, data) in original.values {
                if item.setData(data, forType: type) {
                    wroteAny = true
                }
            }
            return wroteAny ? item : nil
        }
        if !items.isEmpty {
            _ = pasteboard.writeObjects(items)
        }
    }
}
