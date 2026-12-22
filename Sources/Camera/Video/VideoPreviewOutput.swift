@preconcurrency import AVFoundation
import ImageIO
import QuartzCore
import Synchronization

/// A read-only view of one video sample, before the movie writer encodes it.
///
/// The camera and encoder share this buffer. Never modify its pixels or
/// attachments. Release it as soon as the display has consumed the frame.
public struct VideoPreviewFrame {
  public let pixelBuffer: CVPixelBuffer
  public let presentationTime: CMTime
  /// Apply this orientation once to display the sensor-native buffer.
  public let orientation: CGImagePropertyOrientation
}

/// A pull-based preview for custom renderers. Each display tick consumes at
/// most one sample. Unread frames are replaced, even while recording.
@MainActor
public final class VideoPreviewOutput {
  private let frames: VideoPreviewFrames
  private let id: UUID
  private let rotation: AVCaptureDevice.RotationCoordinator?

  init(frames: VideoPreviewFrames, device: AVCaptureDevice?, layer: CALayer) {
    self.frames = frames
    self.id = frames.subscribe()
    self.rotation = device.map {
      AVCaptureDevice.RotationCoordinator(device: $0, previewLayer: layer)
    }
  }

  deinit { frames.unsubscribe(id) }

  /// Returns nil when the camera has not produced another frame.
  public func takeLatestFrame() -> VideoPreviewFrame? {
    guard let sample = frames.take(id) else { return nil }
    let angle = rotation?.videoRotationAngleForHorizonLevelPreview ?? 0
    return VideoPreviewFrame(
      pixelBuffer: sample.buffer,
      presentationTime: sample.time,
      orientation: FrameOrientation(angle: angle, isMirrored: false).imageOrientation
    )
  }
}

extension VideoCameraProxy {
  /// Creates a reader for this running configuration. Bind the layer used
  /// for presentation so rotation follows that display. Release the reader
  /// when the camera stops and create a new one when it returns to running.
  public func makePreviewOutput(for layer: CALayer) -> VideoPreviewOutput? {
    guard status == .available(.running), let previewFrames else { return nil }
    return VideoPreviewOutput(frames: previewFrames, device: preview?.device, layer: layer)
  }
}

/// One mailbox per display, scoped to a single recorder configuration.
final class VideoPreviewFrames: Sendable {
  /// Core Video buffers are shared for reading only, as with the movie writer.
  struct Sample: @unchecked Sendable {
    let buffer: CVPixelBuffer
    let time: CMTime
  }

  private struct Mailbox {
    var latest: Sample?
  }

  private let readers = Mutex<[UUID: Mailbox]>([:])

  func subscribe() -> UUID {
    let id = UUID()
    readers.withLock { $0[id] = Mailbox() }
    return id
  }

  func unsubscribe(_ id: UUID) {
    readers.withLock { $0[id] = nil }
  }

  func take(_ id: UUID) -> Sample? {
    readers.withLock { readers in
      defer { readers[id]?.latest = nil }
      return readers[id]?.latest
    }
  }

  /// Drop the preview sample on contention. Capture never waits for display.
  func offer(_ buffer: CVPixelBuffer, at time: CMTime) {
    readers.withLockIfAvailable { readers in
      for id in readers.keys {
        readers[id]?.latest = Sample(buffer: buffer, time: time)
      }
    }
  }
}
