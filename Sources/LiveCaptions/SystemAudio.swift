import CoreAudio
import Foundation

// A single tap producer and one inference consumer. Never wait for inference on the I/O thread.
final class AudioRing {
    private let lock = NSLock()
    private var samples: [Float]
    private var head = 0, count = 0
    private var overflow = false
    private var closed = false

    init(capacity: Int) { samples = Array(repeating: 0, count: capacity) }

    func write(_ input: UnsafeBufferPointer<Float>) {
        guard lock.try() else { return }
        defer { lock.unlock() }
        guard !closed else { return }
        guard input.count <= samples.count - count else { overflow = true; return }
        let position = (head + count) % samples.count
        let first = min(input.count, samples.count - position)
        samples.withUnsafeMutableBufferPointer { dest in
            guard let out = dest.baseAddress, let src = input.baseAddress else { return }
            (out + position).update(from: src, count: first)
            if input.count > first { out.update(from: src + first, count: input.count - first) }
        }
        count += input.count
    }

    func read(into frame: inout [Float]) throws -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard !overflow else { throw CaptionError.overloaded }
        guard !closed, count >= frame.count else { return nil }
        let first = min(frame.count, samples.count - head)
        frame.withUnsafeMutableBufferPointer { dest in
            samples.withUnsafeBufferPointer { src in
                dest.baseAddress!.update(from: src.baseAddress! + head, count: first)
                if dest.count > first { (dest.baseAddress! + first).update(from: src.baseAddress!, count: dest.count - first) }
            }
        }
        head = (head + frame.count) % samples.count
        count -= frame.count
        return count
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        closed = true
        samples = []
        count = 0
        overflow = false
    }
}

protocol CaptionAudioSource: AnyObject {
    var rate: Int { get }
    var ring: AudioRing? { get }
    func start() throws
    func checkOutput() throws
    func cancel()
    func stop()
}

final class SystemAudio: CaptionAudioSource {
    private let state = NSLock()
    private var cancelled = false
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var io: AudioDeviceIOProcID?
    private var device: AudioObjectID = 0
    private(set) var rate = 0
    private(set) var ring: AudioRing?

    static func check(_ code: OSStatus) throws {
        if code == kAudioDevicePermissionsError || code == -54 || code == 0x7065726D { throw CaptionError.permission }
        if code != noErr { throw CaptionError.disconnected }
    }

    private func read<T>(_ object: AudioObjectID, _ property: AudioObjectPropertySelector,
                         _ value: inout T, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                         pid: pid_t? = nil) throws {
        var address = AudioObjectPropertyAddress(mSelector: property, mScope: scope, mElement: 0)
        var size = UInt32(MemoryLayout<T>.size)
        var qualifier = pid ?? 0
        try withUnsafeMutablePointer(to: &value) { pointer in
            try Self.check(AudioObjectGetPropertyData(object, &address, pid == nil ? 0 : UInt32(MemoryLayout<pid_t>.size),
                                                       &qualifier, &size, pointer))
        }
    }

    private func output() throws -> AudioObjectID {
        var id: AudioObjectID = 0
        try read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, &id)
        guard id != 0 else { throw CaptionError.disconnected }
        return id
    }

    func checkOutput() throws {
        guard try output() == device else { throw CaptionError.disconnected }
        var current: Double = 0
        try read(aggregate, kAudioDevicePropertyNominalSampleRate, &current)
        guard current == Double(rate) else { throw CaptionError.disconnected }
    }

    // Never set the default device, attach a microphone, mute playback or request screen access.
    func start() throws {
        var own: AudioObjectID = 0
        try? read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyTranslatePIDToProcessObject, &own, pid: getpid())
        try start(CATapDescription(monoGlobalTapButExcludeProcesses: own == 0 ? [] : [own]))
    }

    // Permission dialogs can block a Core Audio call. Cancellation never waits for that call,
    // and prevents a later grant from admitting frames to a discarded session.
    func cancel() {
        state.withLock {
            cancelled = true
            ring?.close()
        }
    }

    private func checkCancellation() throws {
        if state.withLock({ cancelled }) { throw CaptionError.disconnected }
    }

    func start(_ description: CATapDescription) throws {
        try checkCancellation()
        device = try output()
        description.name = "OneBox 实时字幕"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try Self.check(AudioHardwareCreateProcessTap(description, &tap))
        try checkCancellation()
        let config: [String: Any] = [
            kAudioAggregateDeviceNameKey: description.name,
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                                kAudioSubTapDriftCompensationKey: true]]
        ]
        try Self.check(AudioHardwareCreateAggregateDevice(config as CFDictionary, &aggregate))
        try checkCancellation()
        var format = AudioStreamBasicDescription()
        try read(aggregate, kAudioDevicePropertyStreamFormat, &format, scope: kAudioObjectPropertyScopeInput)
        guard format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32, format.mChannelsPerFrame == 1,
              (8000...96000).contains(format.mSampleRate), format.mSampleRate.truncatingRemainder(dividingBy: 50) == 0
        else { throw CaptionError.disconnected }
        rate = Int(format.mSampleRate)
        let buffer = AudioRing(capacity: rate * 2)
        try state.withLock {
            guard !cancelled else { throw CaptionError.disconnected }
            ring = buffer
        }
        try Self.check(AudioDeviceCreateIOProcIDWithBlock(&io, aggregate, nil) { _, input, _, _, _ in
            guard input.pointee.mNumberBuffers == 1 else { return }
            let mono = input.pointee.mBuffers
            guard mono.mNumberChannels == 1, let data = mono.mData else { return }
            buffer.write(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: Int(mono.mDataByteSize) / 4))
        })
        try checkCancellation()
        try Self.check(AudioDeviceStart(aggregate, io))
        try checkCancellation()
    }

    func stop() {
        cancel()
        if let io {
            AudioDeviceStop(aggregate, io)
            AudioDeviceDestroyIOProcID(aggregate, io)
            self.io = nil
        }
        if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate); aggregate = 0 }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 }
    }
    deinit { stop() }
}
