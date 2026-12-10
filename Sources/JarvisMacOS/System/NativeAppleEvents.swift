import Foundation
import CoreServices

enum NativeAppleEvents {
    typealias Descriptor = NSAppleEventDescriptor

    static func code(_ value: StaticString) -> UInt32 {
        value.withUTF8Buffer { bytes in
            precondition(bytes.count == 4)
            return bytes.reduce(0) { ($0 << 8) | UInt32($1) }
        }
    }

    static func event(_ suite: StaticString, _ action: StaticString,
                      target: Descriptor, direct: Descriptor? = nil) -> Descriptor {
        let event = Descriptor(eventClass: code(suite), eventID: code(action), targetDescriptor: target,
                               returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        if let direct { event.setParam(direct, forKeyword: code("----")) }
        return event
    }

    static func send(_ event: Descriptor, timeout: TimeInterval) throws -> Descriptor? {
        let reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: timeout)
        let status = reply.paramDescriptor(forKeyword: code("errn"))?.int32Value ?? 0
        if status != 0 {
            let message = reply.paramDescriptor(forKeyword: code("errs"))?.stringValue ?? "Apple event failed"
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "\(message) (\(status))"])
        }
        return reply.paramDescriptor(forKeyword: code("----"))
    }

    static func property(_ name: StaticString, of container: Descriptor = .null()) -> Descriptor {
        let record = Descriptor.record()
        record.setDescriptor(Descriptor(typeCode: code("prop")), forKeyword: code("want"))
        record.setDescriptor(Descriptor(enumCode: code("prop")), forKeyword: code("form"))
        record.setDescriptor(Descriptor(typeCode: code(name)), forKeyword: code("seld"))
        record.setDescriptor(container, forKeyword: code("from"))
        return record.coerce(toDescriptorType: code("obj ")) ?? record
    }
}
