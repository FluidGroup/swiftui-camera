import AVFoundation
import QuartzCore
import SwiftUI
import Testing

@testable import Camera

@MainActor
struct VideoCameraTests {
  @Test func previewReceivesFramesBeforeAndDuringRecording() async throws {
    let hardware = CameraHardware()
    let video = VideoCameraProxy()
    let layer = CALayer()
    #expect(video.makePreviewOutput(for: layer) == nil)
    var movies: [Video] = []
    video.update(.init(deliver: { movies.append($0) }))
    let run = Task {
      await video.run(source: .simulated(.init()), simulationHardware: hardware, microphoneEnabled: false)
    }
    defer { run.cancel() }
    try await wait { video.status == .available(.running) }
    let output = try #require(video.makePreviewOutput(for: layer))
    var first: VideoPreviewFrame?
    try await wait {
      first = output.takeLatestFrame()
      return first != nil
    }
    let frame = try #require(first)
    #expect(frame.orientation == .up)
    #expect(frame.presentationTime.isNumeric)
    video.startRecording()
    try await wait {
      guard let next = output.takeLatestFrame() else { return false }
      return next.presentationTime.seconds - frame.presentationTime.seconds > 0.6
    }
    video.stopRecording()
    try await wait { movies.count == 1 }
    #expect(movies[0].profile == .standard)
  }

  @Test func eachPreviewConsumesOnlyItsNewestUnreadSample() throws {
    let frames = VideoPreviewFrames()
    var pool = PixelBufferPool()
    let allocated = pool.buffer(width: 16, height: 16)
    let buffer = try #require(allocated)
    let first = frames.subscribe()
    let second = frames.subscribe()
    frames.offer(buffer, at: .zero)
    #expect(frames.take(first)?.time == .zero)
    #expect(frames.take(first) == nil)
    frames.unsubscribe(first)
    let time = CMTime(value: 1, timescale: 30)
    frames.offer(buffer, at: time)
    #expect(frames.take(first) == nil)
    #expect(frames.take(second)?.time == time)
    #expect(frames.take(second) == nil)
  }

  @Test func stoppingSynchronouslyDuringTouchDownReleasesTheCamera() async throws {
    let hardware = CameraHardware()
    let video = VideoCameraProxy()
    video.update(.init(deliver: { _ in }))
    let run = Task {
      await video.run(source: .simulated(.init()), simulationHardware: hardware, microphoneEnabled: false)
    }
    defer { run.cancel() }
    try await wait { video.status == .available(.running) }

    withObservationTracking {
      _ = video.recordingState
    } onChange: {
      MainActor.assumeIsolated { video.stopRecording() }
    }
    video.startRecording()
    #expect(video.recordingState == .finishing)
    try await wait { video.recordingState == .idle }

    let next = VideoCameraProxy()
    let nextRun = Task {
      await next.run(source: .simulated(.init()), simulationHardware: hardware, microphoneEnabled: false)
    }
    defer { nextRun.cancel() }
    try await wait { next.status == .available(.running) }
  }

  @Test func dismissalDuringTouchDownReleasesTheCamera() async throws {
    let hardware = CameraHardware()
    let video = VideoCameraProxy()
    video.update(.init(deliver: { _ in }))
    let run = Task {
      await video.run(
        source: .simulated(.init()), simulationHardware: hardware, microphoneEnabled: false)
    }
    defer { run.cancel() }
    try await wait { video.status == .available(.running) }

    // Dismiss synchronously when the press changes state, before begin returns.
    withObservationTracking {
      _ = video.recordingState
    } onChange: {
      run.cancel()
    }
    video.startRecording()
    await run.value

    let next = VideoCameraProxy()
    let nextRun = Task {
      await next.run(
        source: .simulated(.init()), simulationHardware: hardware, microphoneEnabled: false)
    }
    defer { nextRun.cancel() }
    try await wait { next.status == .available(.running) }
  }

  @Test func handoffDeliversOneSilentMovieAndRestoresThePhotoCamera() async throws {
    let hardware = CameraHardware()
    let recording = RecorderProbe()
    let video = VideoCameraProxy(makeRecorder: recording.makeRecorder)
    var movies: [Video] = []
    let videoRun = Task {
      await video.run(
        source: .simulated(.init()), simulationHardware: hardware, microphoneEnabled: false)
    }
    defer { videoRun.cancel() }
    try await wait { video.status == .available(.running) }
    // Installing a delivery closure after the session starts enables capture.
    video.startRecording()
    #expect(video.recordingState == .idle)
    video.update(
      .init(
        minimumDuration: 0.5, deliver: { _ in Issue.record("Stale delivery") },
        failure: { Issue.record("Recording failed: \($0)") }))
    video.startRecording()
    video.stopRecording()
    try await wait { video.recordingState == .idle }
    #expect(movies.isEmpty)
    video.startRecording()
    try await wait { try await recording.duration() >= 0.5 }

    // A render during the hold changes the recipient. This clip keeps the
    // duration policy from touch-down.
    video.update(
      .init(
        minimumDuration: 60, deliver: { movies.append($0) },
        failure: { Issue.record("Recording failed: \($0)") }))
    let photo = CameraModel(
      configuration: .init(
        photo: .heif, lensSelection: .wide, mirroring: .matchesPreview, cameraControl: []),
      source: .simulated(.init()), settings: .constant(.init()), handlers: SessionHandlers(),
      simulationHardware: hardware)
    let photoRun = Task { await photo.run() }
    defer { photoRun.cancel() }
    try await wait { photo.status == .available(.interrupted(.inUseByAnotherCamera)) }
    #expect(video.status == .available(.running))
    // Closing the screen and releasing the shutter converge on the same finish.
    video.stopRecording()
    videoRun.cancel()
    await videoRun.value
    try await wait { photo.status == .available(.running) }
    #expect(movies.count == 1)
    let clip = try #require(movies.first)
    #expect(clip.profile == .standard)
    let asset = AVURLAsset(url: clip.file.url)
    #expect(try await asset.loadTracks(withMediaType: .audio).isEmpty)
    #expect(try await asset.loadTracks(withMediaType: .video).count == 1)
    #expect(try await asset.load(.duration).seconds >= 0.5)
  }

  @Test func aClipFromANewConfigurationWaitsForTheEarlierClipToBeDelivered() async throws {
    let hardware = CameraHardware()
    let recording = RecorderProbe()
    let video = VideoCameraProxy(makeRecorder: recording.makeRecorder)
    var started = 0
    var finished = 0
    var overlapped = false
    let (saving, finishSaving) = AsyncStream<Void>.makeStream()
    defer { finishSaving.finish() }
    video.update(.init(
      deliver: { _ in
        started += 1
        if started == 1 {
          var save = saving.makeAsyncIterator()
          _ = await save.next()
        } else if finished == 0 {
          overlapped = true
        }
        finished += 1
      },
      failure: { Issue.record("Recording failed: \($0)") }
    ))

    for microphoneEnabled in [false, true] {
      let run = Task {
        await video.run(
          source: .simulated(.init()), simulationHardware: hardware, microphoneEnabled: microphoneEnabled)
      }
      defer { run.cancel() }
      try await wait { video.status == .available(.running) }
      video.startRecording()
      try await wait { try await recording.duration() > 0 }
      video.stopRecording()
      try await wait { video.recordingState == .idle && started > 0 }
      run.cancel()
      try await wait { video.status == .available(.stopped) }
      #expect(started == 1)
    }
    finishSaving.finish()
    try await wait { finished == 2 }
    #expect(!overlapped)
  }

  @Test func consecutiveTouchesAndHandoffCanFinishWhileSavingTheFirstMovie() async throws {
    let hardware = CameraHardware()
    let recording = RecorderProbe()
    let video = VideoCameraProxy(makeRecorder: recording.makeRecorder)
    var movies: [Video] = []
    let (saving, finishSaving) = AsyncStream<Void>.makeStream()
    defer { finishSaving.finish() }
    video.update(.init(
      deliver: { movie in
        movies.append(movie)
        if movies.count == 1 {
          var save = saving.makeAsyncIterator()
          _ = await save.next()
        }
      },
      failure: { Issue.record("Recording failed: \($0)") }
    ))
    let run = Task {
      await video.run(
        source: .simulated(.init()), simulationHardware: hardware, microphoneEnabled: false)
    }
    defer { run.cancel() }
    try await wait { video.status == .available(.running) }

    for clip in 1...2 {
      video.begin(.touch)
      guard case .recording = video.recordingState else {
        Issue.record("Touch \(clip) did not start a recording")
        return
      }
      try await wait { try await recording.duration() > 0 }
      video.end(.touch)
      video.end(.touch)
      try await wait { video.recordingState == .idle }
      if clip == 1 { try await wait { movies.count == 1 } }
    }

    let next = VideoCameraProxy()
    let nextRun = Task {
      await next.run(source: .simulated(.init()), simulationHardware: hardware, microphoneEnabled: false)
    }
    defer { nextRun.cancel() }
    try await wait {
      next.status == .available(.running) && video.status == .available(.interrupted(.inUseByAnotherCamera))
    }
    #expect(movies.count == 1)
    finishSaving.finish()
    try await wait { movies.count == 2 }
    #expect(Set(movies.map(\.file.url)).count == 2)
    for movie in movies {
      let asset = AVURLAsset(url: movie.file.url)
      #expect(try await asset.load(.duration).seconds > 0)
      #expect(try await asset.loadTracks(withMediaType: .video).count == 1)
    }
  }

  #if targetEnvironment(simulator)
  @Test(.enabled(if: AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) == nil))
  @CaptureActor
  func missingVideoDeviceReportsNoCamera() async {
    let (events, sink) = AsyncStream<VideoEvent>.makeStream()
    let (_, commands) = AsyncStream<VideoCommand>.makeStream()
    let engine = VideoEngine(
      hardware: CameraHardware(), simulated: false, includesAudio: false,
      makeRecorder: { CameraRecorder(simulated: false, frames: PreviewFrames()) },
      events: sink, commands: commands, audioDidEnd: {})
    #expect(!engine.startHardware())
    sink.finish()
    var status: CameraStatus?
    for await event in events {
      if case .status(let value) = event { status = value }
    }
    #expect(status == .unavailable(.noCamera))
  }
  #endif

  @CaptureActor
  private final class RecorderProbe {
    private var recorder: CameraRecorder?

    func duration() throws -> TimeInterval { try recorder?.recordedDuration() ?? 0 }

    func makeRecorder(simulated: Bool, frames: PreviewFrames) -> CameraRecorder {
      let recorder = CameraRecorder(simulated: simulated, frames: frames)
      self.recorder = recorder
      return recorder
    }
  }

  private func wait(_ condition: () async throws -> Bool) async throws {
    let timeout = ContinuousClock.now + .seconds(8)
    while !(try await condition()) {
      guard ContinuousClock.now < timeout else { throw Timeout() }
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  private struct Timeout: Error {}
}
