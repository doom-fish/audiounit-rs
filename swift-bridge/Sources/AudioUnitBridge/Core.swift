import AudioToolbox
import AVFAudio
import CoreFoundation
import Foundation

let AU_OK: Int32 = 0
let AU_INVALID_ARGUMENT: Int32 = -1
let AU_INSTANTIATE_FAILED: Int32 = -2
let AU_TIMED_OUT: Int32 = -3
let AU_PROPERTY_ERROR: Int32 = -4
let AU_UNAVAILABLE: Int32 = -5
let AU_UNKNOWN: Int32 = -99

final class Box<T> {
    let value: T

    init(_ value: T) {
        self.value = value
    }
}

@inline(__always)
func retainBox<T>(_ value: T) -> UnsafeMutableRawPointer {
    Unmanaged.passRetained(Box(value)).toOpaque()
}

@inline(__always)
func borrowBox<T>(_ ptr: UnsafeMutableRawPointer, as _: T.Type) -> T {
    Unmanaged<Box<T>>.fromOpaque(ptr).takeUnretainedValue().value
}

@inline(__always)
func releaseBox<T>(_ ptr: UnsafeMutableRawPointer, as _: T.Type) {
    Unmanaged<Box<T>>.fromOpaque(ptr).release()
}

public typealias RustContextRelease = @convention(c) (UnsafeMutableRawPointer?) -> Void

func fileURL(from path: UnsafePointer<CChar>) -> URL? {
    let length = strlen(path)
    return path.withMemoryRebound(to: UInt8.self, capacity: length + 1) { bytes in
        CFURLCreateFromFileSystemRepresentation(kCFAllocatorDefault, bytes, length, false) as URL?
    }
}

final class RustContext {
    let pointer: UnsafeMutableRawPointer
    private let release: RustContextRelease

    init(_ pointer: UnsafeMutableRawPointer, _ release: @escaping RustContextRelease) {
        self.pointer = pointer
        self.release = release
    }

    deinit {
        release(pointer)
    }
}

func adoptRustContext(
    _ context: UnsafeMutableRawPointer?,
    _ release: RustContextRelease?
) -> RustContext? {
    guard let context, let release else {
        return nil
    }
    return RustContext(context, release)
}

final class AssociatedValue<T> {
    let value: T

    init(_ value: T) {
        self.value = value
    }
}

func associatedValue<T>(_ object: AnyObject, _ key: UnsafeRawPointer, as _: T.Type) -> T? {
    (objc_getAssociatedObject(object, key) as? AssociatedValue<T>)?.value
}

func setAssociatedValue<T>(_ object: AnyObject, _ key: UnsafeRawPointer, _ value: T?) {
    objc_setAssociatedObject(
        object,
        key,
        value.map { AssociatedValue($0) },
        .OBJC_ASSOCIATION_RETAIN
    )
}

@inline(__always)
func ffiString(_ string: String?) -> UnsafeMutablePointer<CChar>? {
    guard let string else { return nil }
    return strdup(string)
}

@_cdecl("au_string_free")
public func au_string_free(_ ptr: UnsafeMutablePointer<CChar>?) {
    guard let ptr else { return }
    free(ptr)
}

@inline(__always)
func makeDesc(
    _ type: UInt32,
    _ subtype: UInt32,
    _ manufacturer: UInt32,
    _ flags: UInt32,
    _ flagsMask: UInt32
) -> AudioComponentDescription {
    AudioComponentDescription(
        componentType: type,
        componentSubType: subtype,
        componentManufacturer: manufacturer,
        componentFlags: flags,
        componentFlagsMask: flagsMask
    )
}

func makeBridgeError(_ description: String, code: Int = Int(AU_UNKNOWN)) -> NSError {
    NSError(
        domain: "fish.doom.audiounit.bridge",
        code: code,
        userInfo: [NSLocalizedDescriptionKey: description]
    )
}

func setError(_ outError: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>, _ message: String) {
    outError.pointee = ffiString(message)
}

func encodeComponentDescription(_ desc: AudioComponentDescription) -> [String: Any] {
    [
        "componentType": desc.componentType,
        "componentSubType": desc.componentSubType,
        "componentManufacturer": desc.componentManufacturer,
        "componentFlags": desc.componentFlags,
        "componentFlagsMask": desc.componentFlagsMask,
    ]
}

func encodeAudioFormat(_ format: AVAudioFormat) -> [String: Any] {
    [
        "sampleRate": format.sampleRate,
        "channelCount": Int(format.channelCount),
        "commonFormat": Int(format.commonFormat.rawValue),
        "interleaved": format.isInterleaved,
        "standard": format.isStandard,
        "settingsDescription": String(describing: format.settings),
    ]
}

func encodePreset(_ preset: AUAudioUnitPreset) -> [String: Any] {
    [
        "number": preset.number,
        "name": preset.name,
    ]
}

func jsonCString(_ object: Any) -> UnsafeMutablePointer<CChar>? {
    guard JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: []),
          let string = String(data: data, encoding: .utf8) else {
        return ffiString("null")
    }
    return ffiString(string)
}

func plistString(_ object: Any?) -> String? {
    guard let object,
          let data = try? PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0),
          let string = String(data: data, encoding: .utf8) else {
        return nil
    }
    return string
}

func jsonValue(_ value: Any?) -> Any {
    value ?? NSNull()
}

func jsonCompatible(_ value: Any?) -> Any {
    guard let value else { return NSNull() }

    switch value {
    case let string as String:
        return string
    case let number as NSNumber:
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue
        }
        return number
    case let array as [Any]:
        return array.map(jsonCompatible)
    case let dictionary as [String: Any]:
        return dictionary.mapValues(jsonCompatible)
    case let dictionary as NSDictionary:
        var converted: [String: Any] = [:]
        for (key, value) in dictionary {
            converted[String(describing: key)] = jsonCompatible(value)
        }
        return converted
    case let data as Data:
        return ["type": "data", "base64": data.base64EncodedString()]
    case let url as URL:
        return url.path
    case let date as Date:
        return ISO8601DateFormatter().string(from: date)
    default:
        return String(describing: value)
    }
}

func jsonObject(from json: UnsafePointer<CChar>?) -> Any? {
    guard let json,
          let data = String(cString: json).data(using: .utf8) else {
        return nil
    }
    return try? JSONSerialization.jsonObject(with: data, options: [])
}

func instantiateAVAudioUnitSync(
    description: AudioComponentDescription,
    options: AudioComponentInstantiationOptions,
    timeoutSeconds: TimeInterval = 15
) -> Result<AVAudioUnit, Error> {
    final class ResultBox<T>: @unchecked Sendable {
        let lock = NSLock()
        var value: Result<T, Error>?
    }
    let semaphore = DispatchSemaphore(value: 0)
    let box = ResultBox<AVAudioUnit>()

    AVAudioUnit.instantiate(with: description, options: options) { unit, error in
        let outcome: Result<AVAudioUnit, Error>
        if let unit {
            outcome = .success(unit)
        } else if let error {
            outcome = .failure(error)
        } else {
            outcome = .failure(makeBridgeError("AVAudioUnit instantiation returned nil without an error", code: Int(AU_INSTANTIATE_FAILED)))
        }
        box.lock.lock()
        box.value = outcome
        box.lock.unlock()
        semaphore.signal()
    }

    if semaphore.wait(timeout: .now() + timeoutSeconds) == .timedOut {
        return .failure(makeBridgeError("AVAudioUnit instantiation timed out after \(timeoutSeconds)s", code: Int(AU_TIMED_OUT)))
    }

    box.lock.lock()
    let result = box.value
    box.lock.unlock()
    return result ?? .failure(makeBridgeError("AVAudioUnit instantiation completed without a result", code: Int(AU_UNKNOWN)))
}

func instantiateAUAudioUnitSync(
    description: AudioComponentDescription,
    options: AudioComponentInstantiationOptions,
    timeoutSeconds: TimeInterval = 15
) -> Result<AUAudioUnit, Error> {
    final class ResultBox<T>: @unchecked Sendable {
        let lock = NSLock()
        var value: Result<T, Error>?
    }
    let semaphore = DispatchSemaphore(value: 0)
    let box = ResultBox<AUAudioUnit>()

    AUAudioUnit.instantiate(with: description, options: options) { unit, error in
        let outcome: Result<AUAudioUnit, Error>
        if let unit {
            outcome = .success(unit)
        } else if let error {
            outcome = .failure(error)
        } else {
            outcome = .failure(makeBridgeError("AUAudioUnit instantiation returned nil without an error", code: Int(AU_INSTANTIATE_FAILED)))
        }
        box.lock.lock()
        box.value = outcome
        box.lock.unlock()
        semaphore.signal()
    }

    if semaphore.wait(timeout: .now() + timeoutSeconds) == .timedOut {
        return .failure(makeBridgeError("AUAudioUnit instantiation timed out after \(timeoutSeconds)s", code: Int(AU_TIMED_OUT)))
    }

    box.lock.lock()
    let result = box.value
    box.lock.unlock()
    return result ?? .failure(makeBridgeError("AUAudioUnit instantiation completed without a result", code: Int(AU_UNKNOWN)))
}

// MARK: - ABI Layout Verification

/// Cross-language ABI check consumed by `tests/legacy_layout_tests.rs`.
///
/// Returns `true` only if the Swift `MemoryLayout` (size and alignment) of the
/// real `AudioToolbox` / `CoreAudioTypes` structs matches the values pinned on
/// the Rust side in `src/legacy.rs`. A `false` return means the Rust `#[repr(C)]`
/// definitions disagree with the OS ABI, which is a real marshalling bug.
@_cdecl("au_verify_ffi_layout")
public func au_verify_ffi_layout() -> Bool {
    return MemoryLayout<AURenderCallbackStruct>.size == 16
        && MemoryLayout<AURenderCallbackStruct>.alignment == 8
        && MemoryLayout<AudioTimeStamp>.size == 64
        && MemoryLayout<AudioTimeStamp>.alignment == 8
        && MemoryLayout<AudioBuffer>.size == 16
        && MemoryLayout<AudioBuffer>.alignment == 8
        && MemoryLayout<AudioBufferList>.size == 24
        && MemoryLayout<AudioBufferList>.alignment == 8
        && MemoryLayout<AudioStreamBasicDescription>.size == 40
        && MemoryLayout<AudioStreamBasicDescription>.alignment == 8
        && MemoryLayout<NoteParamsControlValue>.size == 8
        && MemoryLayout<NoteParamsControlValue>.alignment == 4
        && MemoryLayout<MusicDeviceStdNoteParams>.size == 12
        && MemoryLayout<MusicDeviceStdNoteParams>.alignment == 4
        && MemoryLayout<MusicDeviceNoteParams>.size == 20
        && MemoryLayout<MusicDeviceNoteParams>.alignment == 4
        && MemoryLayout<AudioUnitParameterEvent>.size == 32
        && MemoryLayout<AudioUnitParameterEvent>.alignment == 4
}
