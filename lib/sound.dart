import 'dart:math';
import 'dart:typed_data';
import 'package:flutter_soloud/flutter_soloud.dart';

/// Genera un sonido parecido a un piano, sin archivos de audio.
class Synth {
  static const rate = 22050;
  final _sources = <int, AudioSource>{};
  final _playing = <int, SoundHandle>{};

  Future<void> init() async {
    if (!SoLoud.instance.isInitialized) {
      await SoLoud.instance.init(bufferSize: 512);
    }
    for (var n = 21; n <= 108; n++) {
      _sources[n] = await SoLoud.instance.loadMem('note$n.wav', _wav(n));
      await Future.delayed(Duration.zero);
    }
  }

  Uint8List _wav(int note) {
    const count = rate * 3;
    final data = ByteData(44 + count * 2);
    void text(int at, String t) {
      for (var i = 0; i < t.length; i++) {
        data.setUint8(at + i, t.codeUnitAt(i));
      }
    }
    text(0, 'RIFF');
    data.setUint32(4, 36 + count * 2, Endian.little);
    text(8, 'WAVEfmt ');
    data.setUint32(16, 16, Endian.little);
    data.setUint16(20, 1, Endian.little);
    data.setUint16(22, 1, Endian.little);
    data.setUint32(24, rate, Endian.little);
    data.setUint32(28, rate * 2, Endian.little);
    data.setUint16(32, 2, Endian.little);
    data.setUint16(34, 16, Endian.little);
    text(36, 'data');
    data.setUint32(40, count * 2, Endian.little);
    final f = 440 * pow(2, (note - 69) / 12);
    for (var i = 0; i < count; i++) {
      final t = i / rate, w = 2 * pi * f * t;
      final v = sin(w) +
          0.4 * sin(2 * w) * exp(-2 * t) +
          0.2 * sin(3 * w) * exp(-3 * t);
      final envelope = min(1.0, t / 0.005) * exp(-1.5 * t);
      data.setInt16(44 + i * 2, (v * envelope * 9000).round(), Endian.little);
    }
    return data.buffer.asUint8List();
  }

  void on(int note) {
    final source = _sources[note];
    if (source == null) return;
    _playing[note] = SoLoud.instance.play(source);
  }

  // Nota del acompañamiento: suena y se apaga sola
  void playFor(int note, double seconds) {
    final source = _sources[note];
    if (source == null) return;
    final handle = SoLoud.instance.play(source, volume: 0.6);
    final end = Duration(milliseconds: (seconds * 1000).round() + 150);
    SoLoud.instance.scheduleStop(handle, end);
  }

  void click() {
    final source = _sources[96];
    if (source == null) return;
    final handle = SoLoud.instance.play(source, volume: 0.4);
    SoLoud.instance.scheduleStop(handle, const Duration(milliseconds: 40));
  }

  void off(int note) {
    final handle = _playing.remove(note);
    if (handle == null) return;
    const fade = Duration(milliseconds: 200);
    SoLoud.instance.fadeVolume(handle, 0, fade);
    SoLoud.instance.scheduleStop(handle, fade);
  }
}