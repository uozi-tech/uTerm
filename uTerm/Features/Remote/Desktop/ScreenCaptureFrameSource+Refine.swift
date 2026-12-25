import CoreGraphics
import CoreVideo
import Foundation
import ScreenCaptureKit

// MARK: - 静止精修源图

nonisolated extension ScreenCaptureFrameSource {
    func refinedImage(of frame: CVPixelBuffer) -> CVPixelBuffer? {
        lock.lock()
        let raw = lastScaled === frame ? lastRaw : nil
        let region = lastRegion, crop = lastCrop
        let scaler = refineScaler
        let wants444 = stillChroma444
        let targetW = width, targetH = height
        lock.unlock()
        guard let raw else { return nil }
        if wants444 {
            return convertStillBGRAto444(raw, targetW: targetW, targetH: targetH, region: region, crop: crop)
        }
        return refineScaleLock.withLock {
            guard let scaler, let refined = scaler.scale(raw, crop: crop) else { return nil }
            RemoteFrameRegionTag.set(region, on: refined)
            return refined
        }
    }

    func fetchRefinedImage(of frame: CVPixelBuffer, completion: @escaping @Sendable (CVPixelBuffer?) -> Void) {
        let state = lock.withLock {
            (hasHeldRaw: lastScaled === frame && lastRaw != nil,
             wants444: stillChroma444,
             hasScaler: refineScaler != nil,
             active: stream != nil,
             filter: contentFilter,
             sourceRect: contentSourceRect,
             isWindow: display.windowID != nil,
             contentFraction: currentContentFraction)
        }
        if state.hasHeldRaw {
            // 只读这张图来重新缩一份，不改它。
            nonisolated(unsafe) let frame = frame
            refineWorkQueue.async { [weak self] in
                completion(self?.refinedImage(of: frame))
            }
            return
        }
        guard state.wants444, !state.hasScaler, state.active, let filter = state.filter else {
            completion(nil)
            return
        }
        if state.isWindow,
           abs(state.contentFraction.width - 1) > 0.01 || abs(state.contentFraction.height - 1) > 0.01 {
            completion(nil)
            return
        }
        let targetW = CVPixelBufferGetWidth(frame)
        let targetH = CVPixelBufferGetHeight(frame)
        guard targetW > 0, targetH > 0 else {
            completion(nil)
            return
        }
        let shotConfig = SCStreamConfiguration()
        shotConfig.width = targetW
        shotConfig.height = targetH
        shotConfig.pixelFormat = kCVPixelFormatType_32BGRA
        shotConfig.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        shotConfig.colorSpaceName = CGColorSpace.displayP3
        shotConfig.showsCursor = false
        if display.windowID != nil {
            shotConfig.ignoreShadowsSingleWindow = true
            shotConfig.ignoreShadowsDisplay = true
            shotConfig.shouldBeOpaque = true
            shotConfig.sourceRect = state.sourceRect
            if #available(macOS 14.2, *), preferFollowWindowCapture {
                shotConfig.includeChildWindows = false
            }
        }
        shotConfig.scalesToFit = true
        shotConfig.capturesAudio = false
        SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: shotConfig) { [weak self] sampleBuffer, _ in
            guard let self,
                  let sampleBuffer, CMSampleBufferIsValid(sampleBuffer),
                  let bgra = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                completion(nil)
                return
            }
            // 截图回调交来的这一张只在下面这一处读。
            nonisolated(unsafe) let still = bgra
            self.refineWorkQueue.async {
                let isActive = self.lock.withLock { self.stream != nil }
                guard isActive else {
                    completion(nil)
                    return
                }
                completion(self.convertStillBGRAto444(still, targetW: targetW, targetH: targetH, region: nil, crop: nil))
            }
        }
    }

    private func convertStillBGRAto444(_ raw: CVPixelBuffer, targetW: Int, targetH: Int,
                                       region: RemoteDesktopRegion?, crop: CGRect?) -> CVPixelBuffer? {
        let (stillMetal, stillFast, stillFallback, tenBit) = lock.withLock {
            (stillRefineMetalScaler, stillRefineFastScaler, stillRefineFallbackScaler, self.tenBit)
        }
        return refineScaleLock.withLock {
            let downscaled = CVPixelBufferGetWidth(raw) != targetW || CVPixelBufferGetHeight(raw) != targetH || crop != nil
            let stillFormat = Self.outputPixelFormat(tenBit: tenBit, chroma444: true)
            let refined: CVPixelBuffer?
            if downscaled {
                let metal = (stillMetal?.width == targetW && stillMetal?.height == targetH)
                    ? stillMetal : RemoteMetalLanczosScaler(width: targetW, height: targetH, outputFormat: stillFormat)
                refined = metal?.scale(raw, crop: crop)
            } else {
                let fast = (stillFast?.width == targetW && stillFast?.height == targetH)
                    ? stillFast : RemoteFastFrameScaler(width: targetW, height: targetH, outputFormat: stillFormat)
                if let converted = fast?.scale(raw, crop: crop) {
                    refined = converted
                } else {
                    let fb = (stillFallback?.width == targetW && stillFallback?.height == targetH)
                        ? stillFallback : RemoteFrameScaler(width: targetW, height: targetH, outputFormat: stillFormat)
                    refined = fb?.scale(raw, crop: crop)
                }
            }
            guard let refined else { return nil }
            RemoteFrameRegionTag.set(region, on: refined)
            return refined
        }
    }
}
