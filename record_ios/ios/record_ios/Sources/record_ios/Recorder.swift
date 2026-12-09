import Foundation
import AVFoundation
import Flutter

class Recorder {
  private var m_maxAmplitude: Float = -160.0
  private var m_state: RecordState = RecordState.stop
  
  private var m_stateEventHandler: StateStreamHandler
  private var m_recordEventHandler: RecordStreamHandler
  
  private var delegate: AudioRecordingDelegate?
  
  private var manageAudioSession = true
  
  init(stateEventHandler: StateStreamHandler, recordEventHandler: RecordStreamHandler) {
    m_stateEventHandler = stateEventHandler
    m_recordEventHandler = recordEventHandler
  }

  func dispose() {
    stop(completionHandler: {(path) -> () in })
    
    manageAudioSession = true
  }
  
  func start(config: RecordConfig, path: String) throws {
    stop(completionHandler: {(path) -> () in })
    
    if !isEncoderSupported(config.encoder) {
      throw RecorderError.error(
        message: "Failed to start recording",
        details: "\(config.encoder) not supported."
      )
    }
    
    let delegate = RecorderFileDelegate(
      manageAudioSession: manageAudioSession,
      onPause: {() -> () in self.updateState(RecordState.pause)},
      onStop: {() -> () in self.updateState(RecordState.stop)}
    )
    
    try delegate.start(config: config, path: path)
    
    self.delegate = delegate
    
    updateState(RecordState.record)
  }
  
  func startStream(config: RecordConfig) throws {
    stop(completionHandler: {(path) -> () in })
    
    if config.encoder != AudioEncoder.pcm16bits.rawValue {
      throw RecorderError.error(
        message: "Failed to start recording",
        details: "\(config.encoder) not supported in streaming mode."
      )
    }
    
    let delegate = RecorderStreamDelegate(
      manageAudioSession: manageAudioSession,
      onPause: {() -> () in self.updateState(RecordState.pause)},
      onStop: {() -> () in self.updateState(RecordState.stop)}
    )
    
    try delegate.start(config: config, recordEventHandler: m_recordEventHandler)
    
    self.delegate = delegate
    
    updateState(RecordState.record)
  }

  func startStreamDual(config: RecordConfig, basePath: String) throws {
    stop(completionHandler: {(path) -> () in })

    if config.encoder != AudioEncoder.pcm16bits.rawValue {
      throw RecorderError.error(
        message: "Failed to start recording",
        details: "\(config.encoder) not supported in dual streaming mode. Use pcm16bits encoder."
      )
    }

    let delegate = RecorderMultiOutputDelegate(
      m4aWriter: M4aFileOutputWriter(outputPath: basePath + ".m4a", bitRate: config.bitRateOutput ?? config.bitRate),
      wavWriter: WavFileOutputWriter(outputPath: basePath + ".wav"),
      manageAudioSession: manageAudioSession,
      onPause: {() -> () in self.updateState(RecordState.pause)},
      onStop: {() -> () in self.updateState(RecordState.stop)},
      onSelfStop: {(code, error) -> () in self.sendSelfStopError(code: code, error: error)}
    )

    try delegate.start(config: config, recordEventHandler: m_recordEventHandler)

    self.delegate = delegate

    updateState(RecordState.record)
  }

  func stopDual(completionHandler: @escaping (_ map: [String: Any?]) -> ()) {
    if let d = delegate as? RecorderMultiOutputDelegate {
      stop { _ in
        completionHandler(d.getOutputResult())
      }
    } else {
      stop { path in
        completionHandler(["m4aPath": path, "wavPath": nil, "m4aError": nil, "wavError": nil])
      }
    }
  }

  func stop(completionHandler: @escaping (_ path: String?) -> ()) {
    if isRecording() {
      delegate?.stop(completionHandler: {(path) -> () in
        completionHandler(path)
        self.updateState(RecordState.stop)
      })
    } else {
      completionHandler(nil)
      updateState(RecordState.stop)
    }
  }
  
  func pause() {
    if m_state == .record {
      delegate?.pause()
      updateState(RecordState.pause)
    }
  }
  
  func resume()  throws {
    if isPaused() {
      try delegate?.resume()
      updateState(RecordState.record)
    }
  }
  
  func isPaused() -> Bool {
    return m_state == .pause
  }
  
  func isRecording() -> Bool {
    return m_state != .stop
  }
  
  func listInputDevices() throws -> [Device] {
    return try listInputs()
  }
  
  func getAmplitude() -> [String : Float] {
    var amp = ["current" : -160.0, "max" : -160.0] as [String : Float]
    
    let current = delegate?.getAmplitude()
    if let current = current {
      if (current > m_maxAmplitude) {
        m_maxAmplitude = current
      }
      
      amp["current"] = min(0.0, max(current, -160.0))
      amp["max"] = min(0.0, max(m_maxAmplitude, -160.0))
    }
    
    return amp
  }
  
  func cancel() throws {
    if isRecording() {
      try delegate?.cancel()
    }
  }
  
  func manageAudioSession(_ manage: Bool) {
    manageAudioSession = manage
  }
  
  func setAudioSessionActive(_ active: Bool) throws {
    let audioSession = AVAudioSession.sharedInstance()
    try audioSession.setActive(active)
  }
  
  func setAudioSessionCategory(_ category: AVAudioSession.Category, options: AVAudioSession.CategoryOptions) throws {
    let audioSession = AVAudioSession.sharedInstance()
    try audioSession.setCategory(category, options: options)
  }

  /// Sends why the recorder stops on its own as an error on the state stream.
  /// It is queued before the stop state, so Dart receives it first.
  private func sendSelfStopError(code: String, error: Error?) {
    guard let eventSink = m_stateEventHandler.eventSink else {
      return
    }
    let flutterError = FlutterError(
      code: code,
      message: error.map(Recorder.errorMessage),
      details: error.map(Recorder.errorDetails)
    )
    DispatchQueue.main.async {
      eventSink(flutterError)
    }
  }

  private static func errorMessage(_ error: Error) -> String {
    if case let .error(message, details) = error as? RecorderError {
      return details.map { "\(message): \($0)" } ?? message
    }
    return error.localizedDescription
  }

  /// "<domain> <code>", plus the four-character code AVFoundation uses (e.g. '!pri').
  private static func errorDetails(_ error: Error) -> String {
    let nsError = error as NSError
    var details = "\(nsError.domain) \(nsError.code)"
    let code = UInt32(truncatingIfNeeded: nsError.code)
    let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
    if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) {
      details += " '\(String(decoding: bytes, as: UTF8.self))'"
    }
    return details
  }

  private func updateState(_ state: RecordState) {
    if (m_state == state) {
      return
    }

    m_state = state
    
    if let eventSink = m_stateEventHandler.eventSink {
      DispatchQueue.main.async {
        eventSink(state.rawValue)
      }
    }
  }

  func isEncoderSupported(_ encoder: String) -> Bool {
    switch(encoder) {
    case AudioEncoder.aacLc.rawValue,
      AudioEncoder.aacEld.rawValue, /*"aacHe", "amrNb", "amrWb", "opus",*/
      AudioEncoder.flac.rawValue,
      AudioEncoder.opus.rawValue,
      AudioEncoder.pcm16bits.rawValue,
      AudioEncoder.wav.rawValue:
      return true
    default:
      return false
    }
  }
}
