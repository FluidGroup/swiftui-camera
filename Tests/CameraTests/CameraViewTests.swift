#if canImport(AppKit)
import AppKit
import Observation
import SwiftUI
import Synchronization
import Testing

@testable import Camera

@Suite(.serialized)
@MainActor
struct CameraViewTests {
  @MainActor
  private final class Screen {
    var statuses: [CameraStatus] = []
    var camera: CameraProxy?
    var photos: [Photo] = []
    var renderedGeneration = 0
    var customizedGenerations: [Int] = []
    var photoGenerations: [Int] = []
    var failureGenerations: [Int] = []
    var shutterCaptureCount = 0
  }

  @MainActor
  @Observable
  fileprivate final class Driver {
    var generation = 0
    var jpeg = true
  }

  /// Every closure it hands the camera captures the generation it was made in.
  private struct GenerationHost: View {
    let driver: Driver
    let screen: Screen
    let processingDelay: Duration

    var body: some View {
      let generation = driver.generation
      var photo: PhotoOptions = driver.jpeg ? .jpeg(quality: 0.8) : .heif
      photo.customizeSettings = { _ in screen.customizedGenerations.append(generation) }
      return Camera(photo: photo) { camera in
        let _ = (screen.camera = camera, screen.renderedGeneration = generation)
        Color.black
      }
      .onPhotoCapture { _ in screen.photoGenerations.append(generation) }
      .onFailure { _ in screen.failureGenerations.append(generation) }
      .cameraSource(.simulated(CameraSimulation(processingDelay: processingDelay)))
    }
  }

  @MainActor
  @Observable
  fileprivate final class Store {
    var a = CameraSettings()
    var b = CameraSettings(position: .front)
    var usesB = false
  }

  private struct StoreHost: View {
    @Bindable var store: Store
    let screen: Screen

    var body: some View {
      Camera(settings: store.usesB ? $store.b : $store.a) { camera in
        let _ = (screen.camera = camera)
        Color.black
      }
      .cameraSource(.simulated(CameraSimulation()))
    }
  }

  /// Changing `driver.jpeg` restarts the session under the same preview and shutter.
  private struct PartsHost: View {
    let driver: Driver
    let screen: Screen
    let onFrame: @Sendable () -> Void

    var body: some View {
      Camera(photo: driver.jpeg ? .jpeg(quality: 0.8) : .heif) { camera in
        let _ = (screen.camera = camera)
        CameraPreview(camera)
          .imageFilter { image in
            onFrame()
            return image
          }
        Shutter(camera) { state in
          let _ = (screen.shutterCaptureCount = state.captureCount)
          Color.clear
        }
      }
      .onPhotoCapture { _ in }
      .cameraSource(.simulated(CameraSimulation(processingDelay: .milliseconds(30))))
    }
  }

  private func restartSession(of driver: Driver, on screen: Screen) async throws {
    try await waitUntil { screen.camera?.shutter.isEnabled == true }
    let replaced = try #require(screen.camera?.model)
    driver.jpeg = false
    try await waitUntil { screen.camera?.model !== replaced }
    try await waitUntil { screen.camera?.shutter.isEnabled == true }
  }

  private func show(_ view: some View) -> NSWindow {
    show(NSHostingView(rootView: view))
  }

  private func show(_ host: NSView) -> NSWindow {
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 240, height: 240), styleMask: [.borderless], backing: .buffered, defer: false)
    // ARC owns the window; `close()` must not release it a second time.
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.orderFrontRegardless()
    return window
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition(), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
  }

  @Test func contentThatStartsEmptyStillRunsTheCamera() async throws {
    let screen = Screen()
    let window = show(
      VStack {
        Camera { camera in
          let _ = screen.statuses.append(camera.status)
          if case .available(.running) = camera.status {
            Text("Running")
          }
        }
      }
      .cameraSource(.simulated(CameraSimulation()))
    )
    defer { window.close() }

    try await waitUntil { screen.statuses.last == .available(.running) }
    #expect(screen.statuses.last == .available(.running))
  }

  @Test func aPhotoFromAHostedCameraReachesOnPhotoCapture() async throws {
    let screen = Screen()
    let window = show(
      Camera(photo: .jpeg(quality: 0.8)) { camera in
        let _ = (screen.camera = camera)
        Color.black
      }
      .onPhotoCapture { photo in screen.photos.append(photo) }
      .cameraSource(.simulated(CameraSimulation(processingDelay: .milliseconds(30))))
    )
    defer { window.close() }

    try await waitUntil { screen.camera?.shutter.isEnabled == true }
    screen.camera?.activateShutter()
    try await waitUntil { !screen.photos.isEmpty }
    #expect(screen.photos.count == 1)
  }

  @Test func changingAWaitingVideosMicrophoneKeepsTheNewerPhotoCameraRunning() async throws {
    let screen = Screen()
    var video: VideoCameraProxy?
    var renderedMicrophone = false

    func stack(microphone: Bool, showsPhoto: Bool) -> some View {
      VStack {
        VideoCamera(microphoneEnabled: microphone) { proxy in
          let _ = (video = proxy, renderedMicrophone = microphone)
          Color.clear
        }
        if showsPhoto {
          Camera { proxy in
            let _ = (screen.camera = proxy)
            Color.clear
          }
          .onPhotoCapture { screen.photos.append($0) }
        }
      }
      .cameraSource(.simulated(.init(processingDelay: .milliseconds(30))))
    }

    let host = NSHostingView(rootView: stack(microphone: false, showsPhoto: false))
    let window = show(host)
    defer { window.close() }
    try await waitUntil { video?.status == .available(.running) }
    try #require(video?.status == .available(.running))
    host.rootView = stack(microphone: false, showsPhoto: true)
    let waiting = CameraStatus.available(.interrupted(.inUseByAnotherCamera))
    try await waitUntil { video?.status == waiting && screen.camera?.shutter.isEnabled == true }
    try #require(video?.status == waiting)

    host.rootView = stack(microphone: true, showsPhoto: true)
    try await waitUntil { renderedMicrophone }
    try #require(renderedMicrophone)
    for count in 1...2 {
      try await waitUntil { screen.camera?.shutter.isEnabled == true }
      screen.camera?.activateShutter()
      try await waitUntil { screen.photos.count == count || video?.status == .available(.running) }
      try #require(screen.photos.count == count)
    }
    #expect(video?.status == waiting)

    host.rootView = stack(microphone: true, showsPhoto: false)
    try await waitUntil { video?.status == .available(.running) }
    #expect(video?.status == .available(.running))
  }

  @Test func aPreviewFilterRunsOnTheFramesThePreviewShows() async throws {
    let calls = Mutex(0)
    let window = show(
      Camera { camera in
        CameraPreview(camera)
          .imageFilter { image in
            calls.withLock { $0 += 1 }
            return image.applyingFilter("CIColorInvert")
          }
      }
      .cameraSource(.simulated(CameraSimulation()))
    )
    defer { window.close() }

    try await waitUntil { calls.withLock { $0 } >= 3 }
    #expect(calls.withLock { $0 } >= 3)
  }

  @Test func aPreviewShowsTheNewCameraAfterTheSessionRestarts() async throws {
    let (driver, screen) = (Driver(), Screen())
    let frames = Mutex(0)
    let window = show(PartsHost(driver: driver, screen: screen) { frames.withLock { $0 += 1 } })
    defer { window.close() }

    try await restartSession(of: driver, on: screen)
    frames.withLock { $0 = 0 }
    try await waitUntil { frames.withLock { $0 } >= 3 }
    #expect(frames.withLock { $0 } >= 3)
  }

  @Test func aShutterShowsTheNewCameraAfterTheSessionRestarts() async throws {
    let (driver, screen) = (Driver(), Screen())
    let window = show(PartsHost(driver: driver, screen: screen) {})
    defer { window.close() }

    try await restartSession(of: driver, on: screen)
    screen.camera?.activateShutter()
    try await waitUntil { screen.shutterCaptureCount == 1 }
    #expect(screen.shutterCaptureCount == 1)
  }

  @Test func aDifferentSettingsBindingTakesOverTheCamera() async throws {
    let (store, screen) = (Store(), Screen())
    let window = show(StoreHost(store: store, screen: screen))
    defer { window.close() }
    try await waitUntil { store.a.lens != nil }

    store.usesB = true
    try await waitUntil { store.b.lens != nil }
    #expect(store.b.lens?.position == .front)
    screen.camera?.exposure.iso.value = ISO(400)
    #expect(store.b.exposure == .isoPriority(ISO(400)))
    #expect(store.a.exposure == .automatic)
  }

  @Test func aNewCustomizeSettingsReachesTheRunningCamera() async throws {
    let (driver, screen) = (Driver(), Screen())
    let window = show(GenerationHost(driver: driver, screen: screen, processingDelay: .milliseconds(30)))
    defer { window.close() }
    try await waitUntil { screen.camera?.shutter.isEnabled == true }
    let model = screen.camera?.model

    driver.generation = 1
    try await waitUntil { screen.renderedGeneration == 1 }
    screen.camera?.activateShutter()
    #expect(screen.camera?.model === model)
    #expect(screen.customizedGenerations == [1])
    try await waitUntil { !screen.photoGenerations.isEmpty }
  }

  @Test func aReplacedModelSendsWhatItHasInFlightToTheLatestClosures() async throws {
    let (driver, screen) = (Driver(), Screen())
    let window = show(GenerationHost(driver: driver, screen: screen, processingDelay: .milliseconds(800)))
    defer { window.close() }
    try await waitUntil { screen.camera?.shutter.isEnabled == true }
    let replaced = try #require(screen.camera?.model)
    replaced.activateShutter()

    driver.jpeg = false
    try await waitUntil { screen.camera?.model !== replaced }
    driver.generation = 1
    try await waitUntil { screen.renderedGeneration == 1 }
    replaced.apply(.failure(CameraFailure(kind: .photoCapture, message: "The photo could not be captured.")))
    try await waitUntil { !screen.photoGenerations.isEmpty }
    #expect(screen.photoGenerations == [1])
    #expect(screen.failureGenerations == [1])
  }
}
#endif
