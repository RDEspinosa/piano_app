import 'dart:async';
import 'dart:math';
import 'dart:typed_data';
import 'package:record/record.dart';

/// Detecta ataques de notas (C2 a C7) con el filtro de Goertzel.
class MicListener {
  static const size = 8192, hop = 2048, rate = 44100;
  final _recorder = AudioRecorder();
  StreamSubscription<Uint8List>? _sub;
  final _samples = <double>[];
  double _level = 0;
  int _pending = 0;
  final _reported = <int>{};
  Set<int> Function() expected = () => {};

  Future<bool> start(void Function(int note) onNote) async {
    if (!await _recorder.hasPermission()) return false;
    final stream = await _recorder.startStream(const RecordConfig(
        encoder: AudioEncoder.pcm16bits, sampleRate: rate, numChannels: 1));
    _sub = stream.listen((bytes) {
      final data = ByteData.sublistView(bytes);
      for (var i = 0; i + 1 < bytes.length; i += 2) {
        _samples.add(data.getInt16(i, Endian.little) / 32768);
      }
      while (_samples.length >= size) {
        _analyze(onNote);
        _samples.removeRange(0, hop);
      }
    });
    return true;
  }

  // Espectro de frecuencias (FFT) de la última ventana
  List<double> _spectrum() {
    final re = List<double>.generate(size,
        (i) => _samples[i] * (0.5 - 0.5 * cos(2 * pi * i / size)));
    final im = List<double>.filled(size, 0);
    for (var i = 1, j = 0; i < size; i++) {
      var bit = size >> 1;
      for (; j & bit != 0; bit >>= 1) {
        j ^= bit;
      }
      j ^= bit;
      if (i < j) {
        final t = re[i];
        re[i] = re[j];
        re[j] = t;
      }
    }
    for (var len = 2; len <= size; len <<= 1) {
      for (var k = 0; k < len ~/ 2; k++) {
        final c = cos(-2 * pi * k / len), d = sin(-2 * pi * k / len);
        for (var i = k; i < size; i += len) {
          final j = i + len ~/ 2;
          final x = re[j] * c - im[j] * d, y = re[j] * d + im[j] * c;
          re[j] = re[i] - x;
          im[j] = im[i] - y;
          re[i] += x;
          im[i] += y;
        }
      }
    }
    return List.generate(
        size ~/ 2, (i) => sqrt(re[i] * re[i] + im[i] * im[i]) * 4 / size);
  }

  double _frequency(int note) => 440 * pow(2, (note - 69) / 12).toDouble();

  // Altura del pico más cercano a una frecuencia (0 si no hay pico)
  double _peak(List<double> m, double f) {
    final bin = f * size / rate;
    var best = 0.0;
    for (var i = (bin * 0.975).floor(); i <= (bin * 1.025).ceil(); i++) {
      if (i > 0 && i < m.length - 1 && m[i] >= m[i - 1] && m[i] >= m[i + 1]) {
        best = max(best, m[i]);
      }
    }
    return best;
  }

  // Busca varias notas: elige la más fuerte, borra sus armónicos y repite
  List<int> _notes(List<double> spectrum) {
    final m = List<double>.of(spectrum);
    final minimum = max(0.003, spectrum.reduce(max) * 0.1);
    const weights = [1.0, 0.7, 0.5, 0.35, 0.25];
    final found = <int>[];
    var first = 0.0;
    while (found.length < 5) {
      var best = 0, score = 0.0;
      for (var n = 36; n <= 96; n++) {
        // Descarta octavas y otros armónicos de notas ya encontradas
        if (found.any((f) =>
            f == n || const [12, 19, 24, 28, 31, 36].contains(n - f))) {
          continue;
        }
        final f = _frequency(n);
        if (_peak(m, f) < minimum) continue;
        var total = 0.0;
        for (var h = 0; h < weights.length; h++) {
          total += weights[h] * _peak(m, f * (h + 1));
        }
        if (total > score) {
          score = total;
          best = n;
        }
      }
      if (best == 0 || score < first * 0.3) break;
      if (found.isEmpty) first = score;
      found.add(best);
      for (var h = 1; h <= 8; h++) {
        final bin = _frequency(best) * h * size / rate;
        for (var i = (bin * 0.975).floor() - 1; i <= (bin * 1.025).ceil() + 1; i++) {
          if (i >= 0 && i < m.length) m[i] = 0;
        }
      }
    }
    return found;
  }

  // Algoritmo YIN: encuentra la nota fundamental e ignora sus armónicos
  int? _pitch(List<double> x) {
    const n = 3072, maxTau = 700;
    final d = List<double>.filled(maxTau + 1, 1);
    var sum = 0.0;
    for (var tau = 1; tau <= maxTau; tau++) {
      var e = 0.0;
      for (var i = 0; i < n; i++) {
        final diff = x[size - 4096 + i] - x[size - 4096 + i + tau];
        e += diff * diff;
      }
      sum += e;
      d[tau] = sum == 0 ? 1 : e * tau / sum;
    }
    for (var t = 20; t < maxTau; t++) {
      if (d[t] < 0.15) {
        while (t < maxTau - 1 && d[t + 1] < d[t]) {
          t++;
        }
        final den = 2 * (d[t - 1] - 2 * d[t] + d[t + 1]);
        final shift = den == 0 ? 0.0 : (d[t - 1] - d[t + 1]) / den;
        return (69 + 12 * log(rate / (t + shift) / 440) / ln2).round();
      }
    }
    return null;
  }

  // Analiza solo justo después de un golpe de tecla
  void _analyze(void Function(int) onNote) {
    var energy = 0.0;
    for (var i = size - hop; i < size; i++) {
      energy += _samples[i] * _samples[i];
    }
    final level = sqrt(energy / hop);
    if (level > 0.01 && level > _level * 1.3) {
      _pending = 7;
      _reported.clear();
    }
    _level = level;
    if (_pending == 0) return;
    _pending--;
    if (_pending > 3) return; // espera a que pase el golpe inicial

    final chord = expected();
    if (chord.length > 1) {
      // Modo espera: busca las notas que pide la canción, en varios intentos
      final m = _spectrum();
      final minimum = max(0.003, m.reduce(max) * 0.07);
      for (final n in chord) {
        final f = _frequency(n);
        final present = _peak(m, f) > minimum ||
            (n < 48 && _peak(m, f * 2) > minimum);
        if (present && _reported.add(n)) onNote(n);
      }
      return;
    }
    final found = _notes(_spectrum());
    if (found.length > 1) {
      found.forEach(onNote);
    } else {
      final note = _pitch(_samples) ?? (found.isEmpty ? null : found.first);
      if (note != null) onNote(note);
    }
    _pending = 0;
  }

  Future<void> stop() async {
    await _sub?.cancel();
    await _recorder.stop();
    _samples.clear();
    _pending = 0;
    _level = 0;
  }
}