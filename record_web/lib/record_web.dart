import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_web_plugins/flutter_web_plugins.dart';
import 'package:record_platform_interface/record_platform_interface.dart';
import 'package:record_web/encoder/wav_encoder.dart';
import 'package:record_web/recorder/recorder.dart';
import 'package:record_web/services/audio_chunks_storage_service.dart';
import 'package:record_web/services/metadata_storage_service.dart';
import 'package:web/web.dart' as web;

class RecordPluginWeb {
  static void registerWith(Registrar registrar) {
    RecordPlatform.instance = RecordPluginWebWrapper();
  }
}

class RecordPluginWebWrapper extends RecordPlatform {
  RecordPluginWebWrapper({
    AudioChunksStorageService? chunksService,
    MetadataStorageService? metadataService,
  })  : _chunksService = chunksService ?? AudioChunksStorageService(),
        _metadataService = metadataService ?? MetadataStorageService();

  // recorders from recorderId
  final _recorders = <String, Recorder>{};

  // Shared storage services for recovery
  final AudioChunksStorageService _chunksService;
  final MetadataStorageService _metadataService;

  Future<void>? _orphanSweep;

  /// The orphan sweep started by the first [create], if any.
  @visibleForTesting
  Future<void>? get orphanSweep => _orphanSweep;

  @override
  Future<void> create(String recorderId) async {
    _recorders[recorderId] = Recorder();
    // Once per page load, so a recording discarded just before a tab closed doesn't wait for the next recording to
    // leave IndexedDB. Safe alongside a live recording in any tab: the sweep only deletes chunks without metadata.
    _orphanSweep ??= _deleteOrphanChunks();
  }

  Future<void> _deleteOrphanChunks() async {
    try {
      await _chunksService.deleteOrphanChunks();
    } catch (e) {
      if (kDebugMode) print('[record_web] Error deleting orphan chunks: $e');
    }
  }

  @override
  Future<void> dispose(String recorderId) async {
    final recorder = _getRecorder(recorderId);
    await recorder.dispose();

    _recorders.remove(recorderId);
  }

  @override
  Future<bool> hasPermission(String recorderId) {
    return _getRecorder(recorderId).hasPermission();
  }

  @override
  Future<bool> isPaused(String recorderId) {
    return _getRecorder(recorderId).isPaused();
  }

  @override
  Future<bool> isRecording(String recorderId) {
    return _getRecorder(recorderId).isRecording();
  }

  @override
  Future<void> pause(String recorderId) {
    return _getRecorder(recorderId).pause();
  }

  @override
  Future<void> resume(String recorderId) {
    return _getRecorder(recorderId).resume();
  }

  @override
  Future<void> start(
    String recorderId,
    RecordConfig config, {
    required String path,
  }) {
    return _getRecorder(recorderId).start(config, path: path);
  }

  @override
  Future<Stream<Uint8List>> startStream(
    String recorderId,
    RecordConfig config,
  ) {
    return _getRecorder(recorderId).startStream(config);
  }

  @override
  Future<Stream<Uint8List>> startStreamDual(
    String recorderId,
    RecordConfig config, {
    required String basePath,
  }) {
    return _getRecorder(recorderId).startStreamDual(config, basePath: basePath);
  }

  @override
  Future<String?> stop(String recorderId) {
    return _getRecorder(recorderId).stop();
  }

  @override
  Future<MultiOutputResult> stopDual(String recorderId) {
    return _getRecorder(recorderId).stopDual();
  }

  @override
  Future<void> cancel(String recorderId) {
    return _getRecorder(recorderId).cancel();
  }

  @override
  Future<List<InputDevice>> listInputDevices(String recorderId) {
    return _getRecorder(recorderId).listInputDevices();
  }

  @override
  Future<bool> isEncoderSupported(String recorderId, AudioEncoder encoder) {
    return _getRecorder(recorderId).isEncoderSupported(encoder);
  }

  @override
  Future<Amplitude> getAmplitude(String recorderId) {
    return _getRecorder(recorderId).getAmplitude();
  }

  @override
  Stream<RecordState> onStateChanged(String recorderId) {
    return _getRecorder(recorderId).onStateChanged();
  }

  Recorder _getRecorder(String recorderId) {
    final recorder = _recorders[recorderId];

    if (recorder == null) {
      throw PlatformException(
        code: 'record',
        message: 'Record has not yet been created or has already been disposed.',
      );
    }

    return recorder;
  }

  /// Recovers a pending recording by path, reconstructed as a complete WAV file
  ///
  /// Returns the complete WAV file as bytes if found, or null if no recording exists.
  /// This is useful for crash recovery - if the app crashed during recording,
  /// you can attempt to recover the audio that was saved to IndexedDB.
  ///
  /// The returned bytes are a complete WAV file with headers, ready to upload or save.
  @override
  Future<Uint8List?> recoverRecording(String path) async {
    // Metadata first: chunks without it are leftovers of a deleted recording, and can be hundreds of MB.
    final metadata = await _metadataService.getMetadata(path);
    if (metadata == null) return null;

    final chunks = await _chunksService.getChunks(path);
    if (chunks.isEmpty) return null;

    final wavEncoder = _createWavEncoderFromMetadata(metadata);
    for (final chunk in chunks) {
      final int16Data = Int16List.view(chunk.buffer);
      wavEncoder.encode(int16Data);
    }
    final wavBlob = wavEncoder.finish();

    // Convert Blob to Uint8List
    final reader = web.FileReader();
    final completer = Completer<Uint8List>();

    reader.onloadend = ((web.Event e) {
      try {
        final result = reader.result;
        final bytes = _convertReaderResultToUint8List(result);
        completer.complete(bytes);
      } catch (e) {
        completer.completeError(e);
      }
    }).toJS;

    reader.onerror = ((web.Event e) {
      completer.completeError('Error reading WAV blob');
    }).toJS;

    reader.readAsArrayBuffer(wavBlob);

    return completer.future;
  }

  WavEncoder _createWavEncoderFromMetadata(Map<String, dynamic> metadata) {
    final sampleRate = metadata['sampleRate'] as int? ?? 44100;
    final numChannels = metadata['numChannels'] as int? ?? 1;
    return WavEncoder(
      sampleRate: sampleRate,
      numChannels: numChannels,
    );
  }

  Uint8List _convertReaderResultToUint8List(JSAny? result) {
    if (result != null) {
      return (result as JSArrayBuffer).toDart.asUint8List();
    } else {
      throw Exception('Failed to read WAV blob');
    }
  }

  /// Whether [path] has a stored recording that [recoverRecording] can rebuild, without reading its audio back.
  @override
  Future<bool> hasRecording(String path) async {
    if (await _metadataService.getMetadata(path) == null) return false;
    return _chunksService.hasChunks(path);
  }

  /// The paths of every stored recording that [recoverRecording] can rebuild, without reading their audio.
  @override
  Future<List<String>> storedRecordings() => _metadataService.getRecordingIds();

  /// Deletes a stored recording by path.
  ///
  /// A stopped recording stays stored until this is called: call it once the audio is no longer needed (e.g. the
  /// server has it) or the user discards the recording.
  @override
  Future<void> deleteRecording(String path) async {
    // Metadata first: chunks left without it if this is interrupted are deleted by the orphan sweep.
    await _metadataService.deleteMetadata(path);
    await _chunksService.deleteChunks(path);
  }
}
