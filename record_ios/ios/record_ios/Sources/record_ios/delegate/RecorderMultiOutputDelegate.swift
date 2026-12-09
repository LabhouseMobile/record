import AVFoundation
import Foundation
import Flutter

/// A recording delegate that supports streaming PCM to Dart while also
/// writing to multiple output files simultaneously using output writers.
class RecorderMultiOutputDelegate: NSObject, AudioRecordingStreamDelegate {
  var config: RecordConfig?
  
  private var audioEngine: AVAudioEngine?
  private var amplitude: Float = -160.0
  private let bus = 0
  private var pcmFormat: AVAudioFormat?
  private var recordEventHandler: RecordStreamHandler?
  private var onPause: () -> ()
  private var onStop: () -> ()
  private var onSelfStop: (String, Error?) -> ()
  private let manageAudioSession: Bool
  private var isResuming = false
  private var isInterrupted = false
  private var isRestartPending = false
  private let m4aWriter: M4aFileOutputWriter
  private let wavWriter: WavFileOutputWriter
  private let outputWriters: [AudioOutputWriter]
  private var currentFramePosition: Int64 = 0
  
  init(
    m4aWriter: M4aFileOutputWriter,
    wavWriter: WavFileOutputWriter,
    manageAudioSession: Bool,
    onPause: @escaping () -> (),
    onStop: @escaping () -> (),
    onSelfStop: @escaping (String, Error?) -> ()
  ) {
    self.m4aWriter = m4aWriter
    self.wavWriter = wavWriter
    self.outputWriters = [m4aWriter, wavWriter]
    self.manageAudioSession = manageAudioSession
    self.onPause = onPause
    self.onStop = onStop
    self.onSelfStop = onSelfStop
  }

  func reportSelfStop(code: String, error: Error?) {
    onSelfStop(code, error)
  }
  
  func start(config: RecordConfig, recordEventHandler: RecordStreamHandler) throws {
    let audioEngine = AVAudioEngine()
    
    try initAVAudioSession(config: config, manageAudioSession: manageAudioSession)
    try setVoiceProcessing(echoCancel: config.echoCancel, autoGain: config.autoGain, audioEngine: audioEngine)
    
    let srcFormat = audioEngine.inputNode.inputFormat(forBus: 0)
    
    // Interleaved PCM for streaming and output writers
    guard let pcm = AVAudioFormat(
      commonFormat: .pcmFormatInt16,
      sampleRate: Double(config.sampleRate),
      channels: AVAudioChannelCount(config.numChannels),
      interleaved: true
    ) else {
      throw RecorderError.error(
        message: "Failed to start recording",
        details: "Unsupported PCM format"
      )
    }
    self.pcmFormat = pcm
    self.recordEventHandler = recordEventHandler
    
    guard let converter = AVAudioConverter(from: srcFormat, to: pcm) else {
      throw RecorderError.error(
        message: "Failed to start recording",
        details: "PCM conversion is not possible."
      )
    }
    converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
    
    // Initialize all output writers
    for writer in outputWriters {
      do {
        try writer.start(pcmFormat: pcm)
      } catch {
        // Writers track their own errors, continue with others
      }
    }
    
    audioEngine.inputNode.installTap(
      onBus: bus,
      bufferSize: AVAudioFrameCount(config.streamBufferSize ?? 1024),
      format: srcFormat
    ) { (buffer, _) -> Void in
      self.processPCMBuffer(
        buffer: buffer,
        pcmFormat: pcm,
        converter: converter,
        recordEventHandler: recordEventHandler
      )
    }
    
    audioEngine.prepare()
    try audioEngine.start()
    
    self.audioEngine = audioEngine
    self.config = config
    
    setupAudioEngineObservers()
  }
  
  private func processPCMBuffer(
    buffer: AVAudioPCMBuffer,
    pcmFormat: AVAudioFormat,
    converter: AVAudioConverter,
    recordEventHandler: RecordStreamHandler
  ) {
    // Convert to PCM 16
    let inputCallback: AVAudioConverterInputBlock = { _, outStatus in
      outStatus.pointee = .haveData
      return buffer
    }
    
    let capacity = (UInt32(pcmFormat.sampleRate) * buffer.frameLength) / UInt32(buffer.format.sampleRate)
    guard let convertedBuffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: capacity) else {
      return
    }
    
    var error: NSError? = nil
    converter.convert(to: convertedBuffer, error: &error, withInputFrom: inputCallback)
    if error != nil {
      return
    }
    
    // Extract Int16 samples and update amplitude
    let audioBuffer = convertedBuffer.audioBufferList.pointee.mBuffers
    if let mData = audioBuffer.mData {
      let actualByteCount = Int(convertedBuffer.frameLength) * Int(pcmFormat.streamDescription.pointee.mBytesPerFrame)
      let sampleCount = actualByteCount / 2
      let int16Pointer = mData.bindMemory(to: Int16.self, capacity: sampleCount)
      let samples = Array(UnsafeBufferPointer(start: int16Pointer, count: sampleCount))
      updateAmplitude(samples)
    }
    
    // Stream PCM to Dart
    if let eventSink = recordEventHandler.eventSink {
      if let channelData = convertedBuffer.int16ChannelData {
        let channelDataPointer = channelData.pointee
        let samples = stride(from: 0,
                             to: Int(convertedBuffer.frameLength),
                             by: convertedBuffer.stride).map{ channelDataPointer[$0] }
        
        let bytes = Data(convertInt16toUInt8(samples))
        
        DispatchQueue.main.async {
          eventSink(FlutterStandardTypedData(bytes: bytes))
        }
      }
    }
    
    // Write to all output writers
    for writer in outputWriters {
      writer.write(buffer: convertedBuffer, framePosition: currentFramePosition)
    }
    
    // Advance frame position for timestamps
    currentFramePosition += Int64(convertedBuffer.frameLength)
  }
  
  func stop(completionHandler: @escaping (String?) -> ()) {
    // Remove observers
    removeAudioEngineObservers()
    
    audioEngine?.inputNode.removeTap(onBus: bus)
    audioEngine?.stop()
    audioEngine = nil
    
    // Stop all output writers in order
    let group = DispatchGroup()
    for writer in outputWriters {
      group.enter()
      writer.stop { group.leave() }
    }
    
    group.notify(queue: .main) { [weak self] in
      // Release all writers
      self?.outputWriters.forEach { $0.release() }
      self?.onStop()
      completionHandler(nil)
    }
    
    config = nil
    pcmFormat = nil
    recordEventHandler = nil
  }
  
  /// The stopDual response; a path is only returned when its writer succeeded
  func getOutputResult() -> [String: Any?] {
    return [
      "m4aPath": m4aWriter.getOutputPath(),
      "wavPath": wavWriter.getOutputPath(),
      "m4aError": m4aWriter.getError(),
      "wavError": wavWriter.getError(),
      "m4aDroppedMs": m4aWriter.droppedMs
    ]
  }
  
  func pause() {
    isInterrupted = true
    audioEngine?.pause()
    onPause()
  }
  
  func resume() throws {
    guard let engine = audioEngine else {
      throw RecorderError.error(message: "Failed to resume", details: "Audio engine is nil")
    }
    
    isInterrupted = false
    isResuming = true
    
    // Re-prepare the engine after interruption
    engine.prepare()
    try engine.start()
    
    // Reset flag after a short delay
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
      self.isResuming = false
    }
  }
  
  func cancel() throws {
    // A failed writer returns no output path, so its file is deleted by the configured one
    let paths = outputWriters.map { $0.configuredPath }
    stop { _ in paths.forEach { try? FileManager.default.removeItem(atPath: $0) } }
  }
  
  func getAmplitude() -> Float {
    return amplitude
  }
  
  func dispose() {
    stop { _ in }
  }
  
  private func updateAmplitude(_ samples: [Int16]) {
    var maxSample: Float = -160.0
    
    for sample in samples {
      let curSample = abs(Float(sample))
      if curSample > maxSample {
        maxSample = curSample
      }
    }
    
    amplitude = 20 * (log(maxSample / 32767.0) / log(10))
  }
  
  private func convertInt16toUInt8(_ samples: [Int16]) -> [UInt8] {
    var bytes: [UInt8] = []
    
    for sample in samples {
      bytes.append(UInt8(sample & 0x00ff))
      bytes.append(UInt8(sample >> 8 & 0x00ff))
    }
    
    return bytes
  }
  
  private func setVoiceProcessing(echoCancel: Bool, autoGain: Bool, audioEngine: AVAudioEngine) throws {
    if #available(iOS 13.0, *) {
      do {
        try audioEngine.inputNode.setVoiceProcessingEnabled(echoCancel)
        audioEngine.inputNode.isVoiceProcessingAGCEnabled = autoGain
      } catch {
        throw RecorderError.error(
          message: "Failed to setup voice processing",
          details: "Echo cancel error: \(error)"
        )
      }
    }
  }
  
  private func setupAudioEngineObservers() {
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleConfigurationChange),
      name: .AVAudioEngineConfigurationChange,
      object: audioEngine
    )
    
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleRouteChange),
      name: AVAudioSession.routeChangeNotification,
      object: nil
    )
    
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleMediaServicesReset),
      name: AVAudioSession.mediaServicesWereResetNotification,
      object: nil
    )
  }
  
  private func removeAudioEngineObservers() {
    NotificationCenter.default.removeObserver(self, name: .AVAudioEngineConfigurationChange, object: audioEngine)
    NotificationCenter.default.removeObserver(self, name: AVAudioSession.routeChangeNotification, object: nil)
    NotificationCenter.default.removeObserver(self, name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
  }
  
  @objc private func handleConfigurationChange(notification: Notification) {
    // NotificationCenter selectors run on the posting thread. Serialize all
    // restart-state reads/writes onto the main queue to avoid data races with
    // attemptRestartAfterConfigChange retry callbacks.
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      NSLog("[Record] Audio engine configuration changed, interrupted=\(self.isInterrupted)")
      
      // Don't try to restart during an active interruption (phone call, etc.)
      // The interruption end handler will take care of resuming
      guard !self.isInterrupted else {
        NSLog("[Record] Skipping restart during interruption")
        return
      }
      
      guard !self.isRestartPending else {
        NSLog("[Record] Restart already in progress, skipping")
        return
      }
      
      guard let engine = self.audioEngine, !engine.isRunning else {
        return
      }
      
      NSLog("[Record] Audio engine stopped after configuration change, attempting restart...")
      self.isRestartPending = true
      
      // 100ms initial delay to let the route change settle (matches interruption handler)
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
        self?.attemptRestartAfterConfigChange(retryCount: 0, maxRetries: 3)
      }
    }
  }
  
  /// Full pipeline reconfigure for route changes (e.g. Bluetooth connect/disconnect).
  /// Input format changes with the route, so we must remove the old tap, create a new
  /// converter for the new source format, install a new tap, then start.
  private func reconfigurePipeline() throws {
    guard let engine = audioEngine,
          let config = config,
          let pcm = pcmFormat,
          let handler = recordEventHandler else {
      throw RecorderError.error(message: "Reconfigure failed", details: "Missing engine, config, or pipeline state")
    }

    engine.inputNode.removeTap(onBus: bus)
    let newSrcFormat = engine.inputNode.inputFormat(forBus: 0)
    guard let converter = AVAudioConverter(from: newSrcFormat, to: pcm) else {
      throw RecorderError.error(message: "Reconfigure failed", details: "PCM conversion not possible for new input format")
    }
    converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue

    engine.inputNode.installTap(
      onBus: bus,
      bufferSize: AVAudioFrameCount(config.streamBufferSize ?? 1024),
      format: newSrcFormat
    ) { (buffer, _) -> Void in
      self.processPCMBuffer(
        buffer: buffer,
        pcmFormat: pcm,
        converter: converter,
        recordEventHandler: handler
      )
    }

    engine.prepare()
    try engine.start()
  }

  private func attemptRestartAfterConfigChange(retryCount: Int, maxRetries: Int) {
    guard let engine = audioEngine, engine.isRunning == false else {
      isRestartPending = false
      return
    }

    do {
      if manageAudioSession {
        try AVAudioSession.sharedInstance().setActive(true)
      }
      try reconfigurePipeline()
      NSLog("[Record] Successfully restarted audio engine after configuration change (\(retryCount) retries)")
      isRestartPending = false
    } catch {
      let nextRetry = retryCount + 1
      if nextRetry < maxRetries {
        let delay = 0.2 * pow(2.0, Double(retryCount))
        NSLog("[Record] Restart attempt \(nextRetry) failed, retrying in \(delay)s: \(error.localizedDescription)")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
          self?.attemptRestartAfterConfigChange(retryCount: nextRetry, maxRetries: maxRetries)
        }
      } else {
        NSLog("[Record] Unable to restart after \(maxRetries) attempts: \(error.localizedDescription)")
        isRestartPending = false
        reportSelfStop(code: "config_change_restart_failed", error: error)
        stop { _ in }
      }
    }
  }
  
  @objc private func handleRouteChange(notification: Notification) {
    guard let userInfo = notification.userInfo,
          let reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
          let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else {
      return
    }
    
    NSLog("[Record] Audio route changed: reason=\(reason.rawValue), interrupted=\(isInterrupted)")
    
    // Purely informational: handleConfigurationChange always fires on the same event
    // and now handles restart with setActive + delay + retries. No restart logic here.
  }
  
  @objc private func handleMediaServicesReset(notification: Notification) {
    NSLog("[Record] Media services were reset, restarting recording...")
    
    // Media services reset requires full restart
    reportSelfStop(code: "media_services_reset", error: nil)
    stop { path in }
  }
}

