import Foundation
import VideoToolbox
import QuartzCore

final class Encoder {
    private var session: VTCompressionSession?
    private let onFrame: (Data, Bool) -> Void
    private let statLock = NSLock()
    private var latencySum = 0.0
    private var latencyCount = 0

    private let fps: Int
    private let bitrateMbps: Int
    private(set) var width = 0
    private(set) var height = 0

    init(fps: Int, bitrateMbps: Int, onFrame: @escaping (Data, Bool) -> Void) {
        self.fps = fps
        self.bitrateMbps = bitrateMbps
        self.onFrame = onFrame
    }

    func configure(width: Int, height: Int) throws {
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        session = nil
        let lowLatency: [CFString: Any] = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true]
        var s: VTCompressionSession?
        var status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
            encoderSpecification: lowLatency as CFDictionary, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        if status != noErr {
            log("low-latency H.264 encoder unavailable (\(status)), using the standard one")
            status = VTCompressionSessionCreate(
                allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
                encoderSpecification: nil, imageBufferAttributes: nil,
                compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        }
        guard status == noErr, let s else { throw Failure("VTCompressionSessionCreate failed: \(status)") }
        session = s
        self.width = width
        self.height = height

        let bps = bitrateMbps * 1_000_000
        let props: [(CFString, Any)] = [
            (kVTCompressionPropertyKey_RealTime, true),
            (kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, true),
            (kVTCompressionPropertyKey_AllowFrameReordering, false),
            (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel),
            (kVTCompressionPropertyKey_AverageBitRate, bps),
            (kVTCompressionPropertyKey_DataRateLimits, [bps * 3 / 2 / 8, 1] as CFArray),
            (kVTCompressionPropertyKey_ExpectedFrameRate, fps),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, fps * 2),
            (kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 2),
        ]
        for (key, value) in props {
            let st = VTSessionSetProperty(s, key: key, value: value as CFTypeRef)
            if st != noErr { log("encoder property \(key) not applied (\(st))") }
        }
        VTCompressionSessionPrepareToEncodeFrames(s)
    }

    func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime, forceKey: Bool, done: @escaping () -> Void) {
        guard let session else { return done() }
        let opts = forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let start = CACurrentMediaTime()
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
                                                     duration: .invalid, frameProperties: opts, infoFlagsOut: nil) { [weak self] status, _, sbuf in
            defer { done() }
            guard status == noErr, let sbuf, let self else { return }
            let elapsed = CACurrentMediaTime() - start
            self.statLock.withLock { self.latencySum += elapsed; self.latencyCount += 1 }
            if let (data, key) = Encoder.annexB(sbuf) { self.onFrame(data, key) }
        }
        if status != noErr { done() }
    }

    func takeLatencyMs() -> Double {
        statLock.withLock {
            defer { latencySum = 0; latencyCount = 0 }
            return latencyCount > 0 ? latencySum / Double(latencyCount) * 1000 : 0
        }
    }

    func invalidate() {
        if let session { VTCompressionSessionInvalidate(session) }
        session = nil
    }

    private static let startCode: [UInt8] = [0, 0, 0, 1]

    private static func annexB(_ sbuf: CMSampleBuffer) -> (Data, Bool)? {
        guard let block = CMSampleBufferGetDataBuffer(sbuf),
              let format = CMSampleBufferGetFormatDescription(sbuf) else { return nil }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sbuf, createIfNecessary: false) as? [[CFString: Any]]
        let key = !((attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)

        var out = Data()
        var count = 0
        var headerLen: Int32 = 4
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                           parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                           nalUnitHeaderLengthOut: &headerLen)
        if key {
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                      parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                      nalUnitHeaderLengthOut: nil) == noErr, let ptr {
                    out.append(contentsOf: startCode)
                    out.append(ptr, count: size)
                }
            }
        }

        let total = CMBlockBufferGetDataLength(block)
        var avcc = [UInt8](repeating: 0, count: total)
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: total, destination: &avcc) == noErr else { return nil }
        let h = Int(headerLen)
        var i = 0
        while i + h <= total {
            var n = 0
            for j in 0..<h { n = (n << 8) | Int(avcc[i + j]) }
            i += h
            guard n > 0, i + n <= total else { break }
            out.append(contentsOf: startCode)
            out.append(contentsOf: avcc[i..<(i + n)])
            i += n
        }
        return (out, key)
    }
}

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

func log(_ s: String) {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    FileHandle.standardError.write("[\(f.string(from: Date()))] \(s)\n".data(using: .utf8)!)
}
