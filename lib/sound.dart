import 'dart:math';
import 'dart:typed_data';
import 'package:flutter_soloud/flutter_soloud.dart';

/// Piano real: muestras Salamander Grand Piano de Alexander Holm (CC BY 3.0).
/// Hay una grabación cada 3 semitonos; las demás notas se afinan al vuelo.
class Synth {
  final _sources = <int, AudioSource>{};
  final _playing = <int, SoundHandle>{};
  final _sustained = <SoundHandle>[];
  bool _pedal = false;
  String error = '';
  int _real = 0; // grabaciones reales cargadas
  String get status => 'Grabaciones: $_real de 30. Respaldo: ${_sources.length - _real}. $error';
  double force = 0.8; // fuerza del último golpe (0 a 1)

  Future<void> init() async {
    if (!SoLoud.instance.isInitialized) {
      await SoLoud.instance.init(bufferSize: 512);
    }
    SoLoud.instance.setMaxActiveVoiceCount(64);
    const names = {0: 'C', 3: 'Ds', 6: 'Fs', 9: 'A'};
    for (var n = 21; n <= 108; n += 3) {
      try {
        _sources[n] = await SoLoud.instance
            .loadAsset('assets/piano/${names[n % 12]}${n ~/ 12 - 1}.mp3');
        _real++;
      } catch (e) {
        error = '$e';
        _sources[n] = await SoLoud.instance.loadMem('s$n.wav', _wav(n));
      }
    }
  }

  // Sonido sintético de respaldo, en formato WAV
  Uint8List _wav(int note) {
    const rate = 22050, count = rate * 3;
    final data = ByteData(44 + count * 2);
    void text(int at, String t) {
      for (var i = 0; i < t.length; i++) {
        data.setUint8(at + i, t.codeUnitAt(i));
      }
    }

    void u32(int at, int v) => data.setUint32(at, v, Endian.little);
    void u16(int at, int v) => data.setUint16(at, v, Endian.little);
    text(0, 'RIFF');
    u32(4, 36 + count * 2);
    text(8, 'WAVEfmt ');
    u32(16, 16);
    u16(20, 1);
    u16(22, 1);
    u32(24, rate);
    u32(28, rate * 2);
    u16(32, 2);
    u16(34, 16);
    text(36, 'data');
    u32(40, count * 2);
    final f = 440 * pow(2, (note - 69) / 12);
    for (var i = 0; i < count; i++) {
      final t = i / rate, w = 2 * pi * f * t;
      final v = sin(w) + 0.4 * sin(2 * w) * exp(-2 * t);
      final envelope = min(1.0, t / 0.005) * exp(-1.5 * t);
      data.setInt16(44 + i * 2, (v * envelope * 9000).round(), Endian.little);
    }
    return data.buffer.asUint8List();
  }

  SoundHandle? _start(int note, double volume) {
    final base = 21 + ((note - 21) / 3).round() * 3;
    final source = _sources[base];
    if (source == null) return null;
    final handle = SoLoud.instance.play(source, volume: volume);
    SoLoud.instance
        .setRelativePlaySpeed(handle, pow(2, (note - base) / 12).toDouble());
    return handle;
  }

  void _fade(SoundHandle handle) {
    const time = Duration(milliseconds: 300);
    SoLoud.instance.fadeVolume(handle, 0, time);
    SoLoud.instance.scheduleStop(handle, time);
  }

  void on(int note) {
    off(note);
    final handle = _start(note, 0.2 + force * 0.8);
    if (handle != null) _playing[note] = handle;
  }

  void off(int note) {
    final handle = _playing.remove(note);
    if (handle == null) return;
    if (_pedal) {
      _sustained.add(handle);
    } else {
      _fade(handle);
    }
  }

  void pedal(bool down) {
    _pedal = down;
    if (down) return;
    _sustained.forEach(_fade);
    _sustained.clear();
  }

  // Nota del acompañamiento: suena y se apaga sola
  void playFor(int note, double seconds) {
    final handle = _start(note, 0.5);
    if (handle == null) return;
    Future.delayed(Duration(milliseconds: (seconds * 1000).round()),
        () => _fade(handle));
  }

  void click() {
    final handle = _start(96, 0.4);
    if (handle == null) return;
    SoLoud.instance.scheduleStop(handle, const Duration(milliseconds: 40));
  }
}