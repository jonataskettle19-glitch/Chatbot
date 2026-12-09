import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_pcm_sound/flutter_pcm_sound.dart';

class PcmChunkStats {
  const PcmChunkStats({required this.rms, required this.zcr, required this.samples});

  final double rms;
  final double zcr;
  final int samples;
}

PcmChunkStats measurePcmChunk(Uint8List pcmBytes) {
  final int samples = pcmBytes.lengthInBytes ~/ 2;
  if (samples <= 0) return const PcmChunkStats(rms: 0, zcr: 0, samples: 0);
  final ByteData view = ByteData.sublistView(pcmBytes, 0, samples * 2);
  double sumSq = 0;
  int zc = 0;
  bool prevPos = true;
  for (int i = 0; i < samples; i++) {
    final double v = view.getInt16(i * 2, Endian.little) / 32768.0;
    sumSq += v * v;
    final bool isPos = v >= 0;
    if (i > 0 && isPos != prevPos) zc++;
    prevPos = isPos;
  }
  return PcmChunkStats(rms: math.sqrt(sumSq / samples), zcr: zc / samples, samples: samples);
}

bool isVoiceBargeInChunk(PcmChunkStats stats) =>
    stats.samples > 0 && stats.rms >= 0.065 && stats.zcr >= 0.015 && stats.zcr <= 0.36;

abstract class PcmSink {
  Future<void> open(int sampleRate);
  Future<void> write(Uint8List pcm);
  Future<void> flushImmediate() => close();
  Future<void> close();
}

class NativeHiFiPcmSink implements PcmSink {
  static const MethodChannel _channel = MethodChannel('com.chatbot/hifi_audio');

  bool get _isAndroid => defaultTargetPlatform == TargetPlatform.android;

  @override
  Future<void> open(int sampleRate) {
    if (_isAndroid) {
      return _channel.invokeMethod<void>('open', <String, Object?>{
        'sampleRate': sampleRate,
        'channelCount': 1,
      });
    }
    return FlutterPcmSound.setup(sampleRate: sampleRate, channelCount: 1);
  }

  @override
  Future<void> write(Uint8List pcm) {
    final Uint8List exact = (pcm.offsetInBytes == 0 && pcm.lengthInBytes == pcm.buffer.lengthInBytes)
        ? pcm
        : Uint8List.fromList(pcm);
    if (_isAndroid) {
      return _channel.invokeMethod<void>('write', <String, Object?>{'bytes': exact});
    }
    return FlutterPcmSound.feed(PcmArrayInt16(bytes: exact.buffer.asByteData()));
  }

  @override
  Future<void> flushImmediate() {
    if (_isAndroid) {
      return _channel.invokeMethod<void>('flushImmediate');
    }
    return close();
  }

  @override
  Future<void> close() {
    if (_isAndroid) {
      return _channel.invokeMethod<void>('close');
    }
    return FlutterPcmSound.release();
  }
}

class HiFiStreamPlayer {
  HiFiStreamPlayer({
    this.sampleRate = 24000,
    PcmSink? sink,
    DateTime Function()? now,
  })  : _sink = sink ?? NativeHiFiPcmSink(),
        _now = now ?? DateTime.now;

  static const int baseBufferMs = 140;
  static const Duration _tail = Duration(milliseconds: 220);

  final int sampleRate;
  final PcmSink _sink;
  final DateTime Function() _now;

  final List<Uint8List> _held = <Uint8List>[];
  int _heldBytes = 0;
  int? _carryByte;
  Timer? _holdTimer;
  DateTime _playEnd = DateTime.fromMillisecondsSinceEpoch(0);
  bool _opened = false;
  bool _broken = false;
  int _epoch = 0;
  Future<void> _chain = Future<void>.value();

  Future<void> get idle => _chain;
  bool get isSpeaking => _heldBytes > 0 || _now().isBefore(_playEnd.add(_tail));

  Duration get remainingPlayback {
    final DateTime end = _playEnd.add(_tail);
    final DateTime now = _now();
    if (_heldBytes > 0 && !end.isAfter(now)) {
      return Duration(microseconds: _heldBytes * 1000000 ~/ (sampleRate * 2)) + _tail;
    }
    return end.isAfter(now) ? end.difference(now) : Duration.zero;
  }

  void warmUp() => _enqueue(_ensureOpen);

  void add(Uint8List chunk) {
    if (_broken) return;
    final Uint8List pcm = _alignToSamples(chunk);
    if (pcm.isEmpty) return;
    _held.add(pcm);
    _heldBytes += pcm.length;
    if (_now().isBefore(_playEnd) || _heldBytes >= sampleRate * 2 * baseBufferMs ~/ 1000) {
      _commit();
    } else {
      _holdTimer ??= Timer(const Duration(milliseconds: 420), _commit);
    }
  }

  void endTurn() => _commit();

  void flushImmediate() {
    _dropQueued();
    if (_opened) {
      _enqueue(() => _sink.flushImmediate(), always: true);
    } else {
      _enqueue(_ensureOpen);
    }
  }

  void flush({bool keepOpen = false}) {
    _dropQueued();
    _enqueue(_closeSink, always: true);
    if (keepOpen) _enqueue(_ensureOpen);
  }

  Future<void> dispose() {
    flush();
    return _chain;
  }

  void _dropQueued() {
    _epoch++;
    _holdTimer?.cancel();
    _holdTimer = null;
    _held.clear();
    _heldBytes = 0;
    _carryByte = null;
    _playEnd = DateTime.fromMillisecondsSinceEpoch(0);
  }

  void _commit() {
    _holdTimer?.cancel();
    _holdTimer = null;
    if (_heldBytes == 0) return;
    final Uint8List out = Uint8List(_heldBytes);
    int at = 0;
    for (final Uint8List part in _held) {
      out.setRange(at, at + part.length, part);
      at += part.length;
    }
    _held.clear();
    _heldBytes = 0;

    final DateTime now = _now();
    final DateTime start = _playEnd.isAfter(now) ? _playEnd : now;
    _playEnd = start.add(Duration(microseconds: out.length * 1000000 ~/ (sampleRate * 2)));

    final int epoch = _epoch;
    _enqueue(() async {
      if (epoch != _epoch) return;
      await _ensureOpen();
      if (epoch != _epoch) return;
      await _sink.write(out);
    });
  }

  Uint8List _alignToSamples(Uint8List data) {
    final int? lead = _carryByte;
    _carryByte = null;
    final int total = data.length + (lead == null ? 0 : 1);
    final Uint8List out = Uint8List(total);
    if (lead != null) out[0] = lead;
    out.setRange(total - data.length, total, data);
    if (!total.isOdd) return out;
    _carryByte = out[total - 1];
    return Uint8List.sublistView(out, 0, total - 1);
  }

  Future<void> _ensureOpen() async {
    if (_opened) return;
    await _sink.open(sampleRate);
    _opened = true;
  }

  Future<void> _closeSink() async {
    if (!_opened) return;
    _opened = false;
    await _sink.close();
  }

  void _enqueue(Future<void> Function() op, {bool always = false}) {
    _chain = _chain.then((_) async {
      if (_broken && !always) return;
      try {
        await op().timeout(const Duration(seconds: 3));
      } catch (_) {
        if (!always) _broken = true;
      }
    });
  }
}
