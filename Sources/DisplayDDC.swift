import ColorSync
import CoreGraphics
import Foundation
import IOKit

// DDC/CI framing for Apple's IOAVService is based on BrightKeys (MIT).
enum DisplayDDC {
    struct Device {
        let id: CGDirectDisplayID
        let storageKey: String
        fileprivate let service: CFTypeRef
    }

    struct Brightness {
        let value: Int
        let maximum: Int
    }

    private typealias CreateService = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias Transfer = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    private struct Transport {
        let create: CreateService
        let read: Transfer
        let write: Transfer
    }

    private static let transport: Transport? = {
        guard let framework = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
              let create = dlsym(framework, "IOAVServiceCreateWithService"),
              let read = dlsym(framework, "IOAVServiceReadI2C"),
              let write = dlsym(framework, "IOAVServiceWriteI2C") else { return nil }
        return Transport(create: unsafeBitCast(create, to: CreateService.self),
                         read: unsafeBitCast(read, to: Transfer.self),
                         write: unsafeBitCast(write, to: Transfer.self))
    }()

    private static let deviceAddress: UInt32 = 0x37
    private static let brightnessCode: UInt8 = 0x10

    static func readBrightness(_ device: Device) -> Brightness? {
        guard let transport, send([brightnessCode], to: device) else { return nil }
        // MCCS Get VCP replies are asynchronous on the display bus.
        usleep(45_000)
        var reply = [UInt8](repeating: 0, count: 11)
        let status = reply.withUnsafeMutableBytes { bytes in
            transport.read(device.service, deviceAddress, 0, bytes.baseAddress!, UInt32(bytes.count))
        }
        guard status == kIOReturnSuccess, reply[0] == 0x6e, reply[1] == 0x88,
              reply[2] == 0x02, reply[3] == 0, reply[4] == brightnessCode,
              reply.dropLast().reduce(0x50, ^) == reply.last else { return nil }
        let maximum = Int(reply[6]) << 8 | Int(reply[7])
        let value = Int(reply[8]) << 8 | Int(reply[9])
        guard maximum > 0, maximum < 0xffff, value <= maximum else { return nil }
        return Brightness(value: value, maximum: maximum)
    }

    static func writeBrightness(_ value: Int, to device: Device) -> Bool {
        let raw = UInt16(clamping: value)
        return send([brightnessCode, UInt8(raw >> 8), UInt8(truncatingIfNeeded: raw)], to: device)
    }

    private static func send(_ payload: [UInt8], to device: Device) -> Bool {
        guard let transport else { return false }
        // IOAVService writes the host address separately and expects this Apple-specific framing.
        var packet = [0x80 | UInt8(payload.count + 1), UInt8(payload.count)] + payload
        let checksumSeed: UInt8 = payload.count == 1 ? 0x6e : 0x6e ^ 0x51
        packet.append(packet.reduce(checksumSeed, ^))
        var succeeded = false
        for _ in 0..<2 {
            usleep(8_000)
            let status = packet.withUnsafeMutableBytes { bytes in
                transport.write(device.service, deviceAddress, 0x51, bytes.baseAddress!, UInt32(bytes.count))
            }
            succeeded = succeeded || (status == kIOReturnSuccess)
        }
        return succeeded
    }

    static func devices(for ids: [CGDirectDisplayID]) -> [Device] {
        guard !ids.isEmpty, let transport else { return [] }
        struct Framebuffer {
            let vendor: UInt32
            let model: UInt32
            let serial: UInt32
            let edid: String?
        }
        var framebuffers: [String: Framebuffer] = [:]
        for framebufferClass in ["AppleCLCD2", "IOMobileFramebufferShim"] {
            visitServices(framebufferClass) { entry in
                guard let port = parentName(of: entry),
                      let attributes = property(entry, "DisplayAttributes") as? [String: Any],
                      let product = attributes["ProductAttributes"] as? [String: Any],
                      let vendor = (product["LegacyManufacturerID"] as? NSNumber)?.uint32Value,
                      let model = (product["ProductID"] as? NSNumber)?.uint32Value else { return }
                framebuffers[port] = Framebuffer(vendor: vendor, model: model,
                                                 serial: (product["SerialNumber"] as? NSNumber)?.uint32Value ?? 0,
                                                 edid: property(entry, "EDID UUID") as? String)
            }
        }

        var candidates: [Device] = []
        visitServices("DCPAVServiceProxy") { entry in
            guard property(entry, "Location") as? String == "External",
                  let port = parentName(of: entry)?.split(separator: ":").first,
                  let framebuffer = framebuffers[String(port)] else { return }
            let matches = ids.filter { id in
                CGDisplayIsBuiltin(id) == 0
                    && CGDisplayVendorNumber(id) == framebuffer.vendor
                    && CGDisplayModelNumber(id) == framebuffer.model
                    && (framebuffer.serial == 0 || CGDisplaySerialNumber(id) == framebuffer.serial)
            }
            // Never guess the order of physical endpoints when multiple displays look alike.
            guard matches.count == 1, let id = matches.first,
                  let service = transport.create(kCFAllocatorDefault, entry)?.takeRetainedValue() else { return }
            let uuid = CGDisplayCreateUUIDFromDisplayID(id).map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String }
            let key = framebuffer.edid ?? uuid ?? "\(framebuffer.vendor)-\(framebuffer.model)-\(framebuffer.serial)"
            candidates.append(Device(id: id, storageKey: key, service: service))
        }
        let grouped = Dictionary(grouping: candidates, by: \.id)
        return candidates.filter { grouped[$0.id]?.count == 1 }
    }

    private static func visitServices(_ name: String, visit: (io_service_t) -> Void) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(name), &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }
        while case let entry = IOIteratorNext(iterator), entry != IO_OBJECT_NULL {
            visit(entry)
            IOObjectRelease(entry)
        }
    }

    private static func parentName(of entry: io_registry_entry_t) -> String? {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(parent) }
        var buffer = [CChar](repeating: 0, count: 128)
        guard IORegistryEntryGetName(parent, &buffer) == KERN_SUCCESS else { return nil }
        return String(cString: buffer)
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> CFTypeRef? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
