import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_midi_command/flutter_midi_command.dart';
import 'package:flutter_midi_command/flutter_midi_command_messages.dart';
import 'library.dart';
import 'mic.dart';
import 'sound.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setPreferredOrientations(
      [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]);
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  runApp(MaterialApp(
      title: appName,
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(),
      home: const PianoPage()));
}

class Note {
  Note(this.pitch, this.start, this.length);
  final int pitch;
  final double start, length;
  bool right = true;
}

// Lector MIDI
const appName = 'TeclaViva';
double midiBeat = 0.5; // segundos por pulso (tempo inicial)

List<Note> parseMidi(Uint8List d) {
  var p = 0;
  int u8() => d[p++];
  int numB(int k) {
    var v = 0;
    while (k-- > 0) v = v * 256 + u8();
    return v;
  }
  int vlq() {
    var v = 0, b = 0;
    do {
      b = u8();
      v = v * 128 + (b & 127);
    } while (b >= 128);
    return v;
  }
  if (numB(4) != 0x4D546864) throw const FormatException('No es MIDI');
  final headerLen = numB(4);
  numB(2);
  final count = numB(2), div = numB(2);
  p += headerLen - 6;
  final tempos = <List<int>>[];
  final tracks = <int, List<List<int>>>{};
  for (var i = 0; i < count && p + 8 <= d.length;) {
    final type = numB(4), len = numB(4), end = min(d.length, p + len);
    if (type != 0x4D54726B) {
      p = end;
      continue;
    }
    var tick = 0, status = 0;
    final open = <int, List<int>>{};
    while (p < end) {
      tick += vlq();
      if (d[p] >= 128) status = u8();
      if (status == 255) {
        final t = u8(), l = vlq();
        if (t == 81) {
          tempos.add([tick, numB(3)]);
        } else {
          p += l;
        }
        continue;
      }
      if (status == 240 || status == 247) {
        final l = vlq();
        p += l;
        continue;
      }
      final cmd = status & 240, ch = status & 15, a = u8();
      final b = (cmd == 192 || cmd == 208) ? 0 : u8();
      final key = ch * 128 + a;
      if (cmd == 144 && b > 0) {
        (open[key] ??= []).add(tick);
      } else if ((cmd == 128 || cmd == 144) &&
          (open[key]?.isNotEmpty ?? false)) {
        final on = open[key]!.removeAt(0);
        if (ch != 9) (tracks[i * 16 + ch] ??= []).add([a, on, tick]);
      }
    }
    p = end;
    i++;
  }
  tempos.sort((a, b) => a[0] - b[0]);
  midiBeat = tempos.isEmpty ? 0.5 : tempos.first[1] / 1e6;
  double secs(int tick) {
    var s = 0.0, last = 0, us = 500000;
    for (final t in tempos) {
      if (t[0] >= tick) break;
      s += (t[0] - last) * us;
      last = t[0];
      us = t[1];
    }
    return (s + (tick - last) * us) / div / 1e6;
  }
  final groups = tracks.values
      .map((t) => t
          .map((n) => Note(n[0], secs(n[1]), secs(n[2]) - secs(n[1])))
          .toList())
      .toList();
  double avg(List<Note> g) => g.fold(0, (s, n) => s + n.pitch) / g.length;
  groups.sort((a, b) => avg(b).compareTo(avg(a)));
  for (var i = 0; i < groups.length; i++) {
    for (final n in groups[i]) {
      n.right = groups.length == 1
          ? n.pitch >= 60
          : groups.length == 2
              ? i == 0
              : avg(groups[i]) >= 60;
    }
  }
  return groups.expand((g) => g).toList()
    ..sort((a, b) => a.start.compareTo(b.start));
}

class PianoPage extends StatefulWidget {
  const PianoPage({super.key});
  @override
  State<PianoPage> createState() => _PianoPageState();
}

class _PianoPageState extends State<PianoPage>
    with SingleTickerProviderStateMixin {
  final midi = MidiCommand();
  static const usb = MethodChannel('piano/usb');
  static const usbEvents = EventChannel('piano/usb_events');
  late final Ticker ticker;
  List<Note> notes = [];
  final held = <int>{};
  final pressedAt = <int, int>{};
  final clock = Stopwatch()..start();
  final mic = MicListener();
  final synth = Synth();
  bool micOn = false;
  int waitStart = 0;
  String lastInput = '';
  double time = -2, speed = 1, duration = 1;
  bool playing = false, waitMode = true;
  String hand = 'Ambas', title = '$appName: carga un archivo .mid';
  Duration last = Duration.zero;
  double? waitingAt;
  double? loopA, loopB;
  bool listenMode = false, metronome = false, countIn = true, ramp = false;
  double countLeft = 0; // segundos que faltan de la cuenta regresiva

  void togglePlay() {
    playing = !playing;
    countLeft = playing && countIn ? 4 * midiBeat / speed : 0;
  }

  void openSettings() {
    showModalBottomSheet(
        context: context,
        isScrollControlled: true,
        builder: (_) => StatefulBuilder(builder: (_, refresh) {
              Widget option(String text, bool value, void Function(bool) apply) =>
                  SwitchListTile(
                      dense: true,
                      title: Text(text),
                      value: value,
                      onChanged: (v) => refresh(() => apply(v)));
              return SafeArea(
                  child: ListView(shrinkWrap: true, children: [
                ListTile(
                    title: Text('Velocidad ${(speed * 100).round()}%'),
                    subtitle: Slider(
                        min: 0.25,
                        max: 1.5,
                        divisions: 25,
                        value: speed,
                        onChanged: (v) => refresh(() => speed = v))),
                SegmentedButton<String>(
                    segments: [
                      for (final h in ['Ambas', 'Derecha', 'Izquierda'])
                        ButtonSegment(value: h, label: Text(h))
                    ],
                    selected: {hand},
                    onSelectionChanged: (v) => refresh(() => hand = v.first)),
                option('Escuchar (la app toca todo)', listenMode,
                    (v) => listenMode = v),
                ListTile(
                    leading: const Icon(Icons.volume_up),
                    title: const Text('Probar sonido'),
                    subtitle: Text(micOn
                        ? 'Apaga el micrófono para oír la app'
                        : synth.status),
                    onTap: () => synth.playFor(60, 1)),
                const ListTile(
                    dense: true,
                    title: Text('Sonido: Salamander Grand Piano'),
                    subtitle: Text(
                        'Alexander Holm, licencia CC BY 3.0 (creativecommons.org/licenses/by/3.0)')),
                option('Modo espera', waitMode, (v) => waitMode = v),
                option('Cuenta regresiva', countIn, (v) => countIn = v),
                option('Metrónomo (sin micrófono)', metronome,
                    (v) => metronome = v),
                option('Subir 5% en cada vuelta A-B (con espera)', ramp,
                    (v) => ramp = v),
              ]));
            }));
  }

  // Activa un fragmento de 8 segundos que se ajusta arrastrando la barra
  void toggleLoop() {
    if (loopA != null) {
      loopA = loopB = null;
      return;
    }
    if (notes.isEmpty) {
      message('Carga primero una canción');
      return;
    }
    var start = time.clamp(0.0, duration).toDouble();
    if (duration - start < 8) start = max(0.0, duration - 8);
    loopA = start;
    loopB = min(duration, start + 8);
    seek(start);
  }

  String clockText(double t) =>
      '${t ~/ 60}:${(t.toInt() % 60).toString().padLeft(2, '0')}';

  @override
  void initState() {
    super.initState();
    ticker = createTicker(tick)..start();
    // Al abrir la app se muestra la biblioteca
    WidgetsBinding.instance.addPostFrameCallback((_) => load());
    synth.init().then((_) {
      if (synth.error.isNotEmpty) message(synth.status);
    }).catchError((Object e) {
      synth.error = '$e';
      message(synth.status);
    });
    mic.expected = () {
      final at = waitingAt;
      if (at == null) return <int>{};
      return notes
          .where((n) => mine(n) && n.start >= at && n.start - at < 0.04)
          .map((n) => n.pitch)
          .toSet();
    };
    midi.configureBleTransport(null);
    midi.onMidiDataReceived?.listen((e) {
      final m = e.message;
      if (m is NoteOnMessage && m.velocity > 0) {
        held.add(m.note);
        press(m.note, 'MIDI');
      } else if (m is NoteOnMessage) {
        held.remove(m.note);
        synth.off(m.note);
      } else if (m is NoteOffMessage) {
        held.remove(m.note);
        synth.off(m.note);
      }
    });
    midi.onMidiSetupChanged?.listen((_) => connect());
    connect();
    if (Platform.isAndroid) {
      usbEvents.receiveBroadcastStream().listen((e) {
        final data = List<int>.from(e as List);
        if (data[0] < 0) {
          synth.pedal(data[1] >= 64);
          lastInput = data[1] >= 64 ? 'Pedal pisado' : 'Pedal suelto';
        } else if (data[1] > 0) {
          synth.force = data[1] / 127;
          held.add(data[0]);
          press(data[0], 'MIDI');
        } else {
          held.remove(data[0]);
          synth.off(data[0]);
        }
      });
    }
  }

  void press(int note, String source) {
    pressedAt[note] = clock.elapsedMilliseconds;
    // Con el micrófono activo la app no suena, para no escucharse a sí misma
    if (source == 'MIDI' && !micOn) synth.on(note);
    lastInput = '$source: ${PianoPainter.names[note % 12]}${note ~/ 12 - 1}';
  }

  Future<void> toggleMic() async {
    if (micOn) {
      await mic.stop();
      micOn = false;
      return;
    }
    micOn = await mic.start((note) {
      press(note, 'Mic');
      held.add(note);
      Future.delayed(
          const Duration(milliseconds: 250), () => held.remove(note));
    });
    if (!micOn) message('Falta el permiso del micrófono');
  }

  Future<void> showDevices() async {
    if (Platform.isAndroid) {
      final status = await usb.invokeMethod<String>('connect');
      if (!mounted) return;
      showDialog(
          context: context,
          builder: (_) => AlertDialog(
              title: const Text('Teclado USB'), content: Text(status ?? '')));
      return;
    }
    await connect();
    final list = await midi.devices ?? <MidiDevice>[];
    if (!mounted) return;
    showDialog(
        context: context,
        builder: (_) => AlertDialog(
            title: const Text('Dispositivos MIDI'),
            content: Text(list.isEmpty
                ? 'Android no detecta ningún dispositivo'
                : list
                    .map((d) =>
                        '${d.name} (${d.type}): ${d.connected ? "conectado" : "sin conectar"}')
                    .join('\n'))));
  }

  Future<void> connect() async {
    if (Platform.isAndroid) return; // Android usa MainActivity.kt
    for (final device in await midi.devices ?? <MidiDevice>[]) {
      if (device.connected) continue;
      try {
        await midi.connectToDevice(device);
        message('Conectado: ${device.name}');
      } catch (e) {
        message('No se pudo conectar: $e');
      }
    }
  }

  void message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(text)));
  }

  bool mine(Note n) => hand == 'Ambas' || (hand == 'Derecha') == n.right;

  void seek(double t) {
    time = t;
    waitingAt = null;
    pressedAt.clear();
  }

  void tick(Duration now) {
    final dt = min((now - last).inMicroseconds / 1e6, 0.05);
    last = now;
    if (playing && countLeft > 0) {
      countLeft -= dt;
    } else if (playing) {
      var next = time + dt * speed;
      if (waitMode && !listenMode) {
        // Primer acorde pendiente entre la posición actual y la siguiente
        final due = notes.where(
            (n) => mine(n) && n.start >= time && n.start <= next);
        if (due.isNotEmpty) {
          final at = due.first.start;
          final chord = notes
              .where((n) => mine(n) && n.start >= at && n.start - at < 0.04)
              .toList();
          if (waitingAt != at) {
            waitingAt = at;
            waitStart = clock.elapsedMilliseconds;
          }
          // Acepta teclas pulsadas hasta 350 ms antes de tiempo
          if (chord.every(
              (n) => (pressedAt[n.pitch] ?? -9999) >= waitStart - 350)) {
            for (final n in chord) {
              pressedAt.remove(n.pitch);
            }
            next = at + 0.041;
            waitingAt = null;
          } else {
            next = at;
          }
        }
      }
      if (metronome &&
          !micOn &&
          next >= 0 &&
          (time < 0 || next ~/ midiBeat != time ~/ midiBeat)) {
        synth.click();
      }
      // Acompañamiento: la otra mano, o todo en modo Escuchar
      if (!micOn) {
        for (final n in notes) {
          if (n.start >= time &&
              n.start < next &&
              (listenMode || !mine(n))) {
            synth.playFor(n.pitch, n.length / speed);
          }
        }
      }
      time = next;
      if (loopB != null && time >= loopB!) {
        seek(loopA!);
        if (ramp && waitMode && !listenMode && speed < 1) speed = min(1.0, speed + 0.05);
      }
      if (time > duration + 1) {
        playing = false;
        seek(-2);
      }
    }
    setState(() {});
  }

  Future<void> load() async {
    playing = false;
    final path = await Navigator.push<String>(
        context, MaterialPageRoute(builder: (_) => const LibraryPage()));
    if (path == null) return;
    try {
      final result = parseMidi(await File(path).readAsBytes());
      if (result.isEmpty) throw const FormatException('Sin notas');
      notes = result;
      duration = result.map((n) => n.start + n.length).reduce(max);
      title = File(path)
          .uri
          .pathSegments
          .last
          .replaceAll(RegExp(r'\.midi?$', caseSensitive: false), '');
      loopA = loopB = null;
      seek(-2);
    } catch (e) {
      message('No se pudo leer el archivo: $e');
    }
  }

  @override
  void dispose() {
    ticker.dispose();
    midi.dispose();
    mic.stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(children: [
          Container(
            color: const Color(0xFF222222),
            child: Row(children: [
              IconButton(
                  icon: const Icon(Icons.library_music), onPressed: load),
              IconButton(
                  icon: Icon(playing ? Icons.pause : Icons.play_arrow),
                  onPressed: togglePlay),
              IconButton(
                  icon: const Icon(Icons.replay),
                  onPressed: () => seek(-2)),
              Expanded(child: Text('$title   $lastInput', overflow: TextOverflow.ellipsis)),
              IconButton(
                  icon: Icon(loopA == null ? Icons.repeat : Icons.repeat_on),
                  onPressed: toggleLoop),
              IconButton(
                  icon: Icon(micOn ? Icons.mic : Icons.mic_off),
                  onPressed: toggleMic),
              IconButton(
                  icon: const Icon(Icons.usb), onPressed: showDevices),
              IconButton(
                  icon: const Icon(Icons.tune), onPressed: openSettings),
            ]),
          ),
          SizedBox(
              height: 32,
              child: loopA == null
                  ? Slider(
                      max: duration,
                      value: time.clamp(0.0, duration).toDouble(),
                      onChanged: seek)
                  : Row(children: [
                      Text('  A ${clockText(loopA!)}'),
                      Expanded(
                          child: RangeSlider(
                              max: duration,
                              values: RangeValues(loopA!, loopB!),
                              onChanged: (v) {
                                if (v.end - v.start < 1) return;
                                loopA = v.start;
                                loopB = v.end;
                                seek(v.start);
                              })),
                      Text('B ${clockText(loopB!)}  '),
                    ])),
          Expanded(
              child: CustomPaint(
                  size: Size.infinite, painter: PianoPainter(this))),
        ]),
      ),
    );
  }
}

class PianoPainter extends CustomPainter {
  PianoPainter(this.s);
  final _PianoPageState s;
  static const names = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'];
  bool isBlack(int n) => const [1, 3, 6, 8, 10].contains(n % 12);

  @override
  void paint(Canvas canvas, Size size) {
    var lo = 60, hi = 84;
    if (s.notes.isNotEmpty) {
      lo = s.notes.map((n) => n.pitch).reduce(min) ~/ 12 * 12;
      hi = max(lo + 24, (s.notes.map((n) => n.pitch).reduce(max) ~/ 12 + 1) * 12);
    }
    final whites = [for (var n = lo; n < hi; n++) if (!isBlack(n)) n].length;
    final w = size.width / whites, top = size.height * 0.55;
    final keys = <int, Rect>{};
    var x = 0.0;
    for (var n = lo; n < hi; n++) {
      if (isBlack(n)) {
        keys[n] = Rect.fromLTWH(x - w * 0.3, top, w * 0.6, (size.height - top) * 0.6);
      } else {
        keys[n] = Rect.fromLTWH(x, top, w, size.height - top);
        x += w;
      }
    }
    final paint = Paint();
    for (final e in keys.entries) {
      paint.color = Color(isBlack(e.key) ? 0xFF000000 : 0xFF121212);
      canvas.drawRect(Rect.fromLTWH(e.value.left, 0, e.value.width, top), paint);
    }
    canvas.save();
    canvas.clipRect(Rect.fromLTWH(0, 0, size.width, top));
    final pps = top / 5; // 5 segundos de anticipación
    final lit = <int, Color>{};
    for (final n in s.notes) {
      final k = keys[n.pitch];
      final bottom = top - (n.start - s.time) * pps;
      final color = Color(n.right ? 0xFFFFBB33 : 0xFF35D0C0);
      if (n.start <= s.time && s.time < n.start + n.length) {
        lit[n.pitch] = color;
      }
      if (k == null || bottom < 0 || bottom - n.length * pps > top) continue;
      paint.color = color
          .withAlpha(s.mine(n) ? 255 : 80);
      canvas.drawRRect(
          RRect.fromLTRBR(k.left + 1, bottom - n.length * pps, k.right - 1,
              bottom - 2, const Radius.circular(4)),
          paint);
      // Nombre de la nota en el borde inferior de la barra
      final label = TextPainter(
          text: TextSpan(
              text: k.width < 24
                  ? names[n.pitch % 12]
                  : '${names[n.pitch % 12]}${n.pitch ~/ 12 - 1}',
              style: const TextStyle(
                  color: Colors.black,
                  fontSize: 10,
                  fontWeight: FontWeight.bold)),
          textDirection: TextDirection.ltr)
        ..layout();
      if (n.length * pps >= label.height) {
        label.paint(canvas,
            Offset(k.center.dx - label.width / 2, bottom - label.height - 2));
      }
    }
    canvas.restore();
    if (s.countLeft > 0) {
      final count = TextPainter(
          text: TextSpan(
              text: '${(s.countLeft / (midiBeat / s.speed)).ceil()}',
              style: const TextStyle(color: Colors.white, fontSize: 64)),
          textDirection: TextDirection.ltr)
        ..layout();
      count.paint(canvas, Offset((size.width - count.width) / 2, top / 3));
    }
    for (final black in [false, true]) {
      for (final e in keys.entries.where((e) => isBlack(e.key) == black)) {
        paint.color = s.held.contains(e.key)
            ? const Color(0xFF8F7BFF)
            : lit[e.key] ??
                Color(black ? 0xFF111111 : 0xFFFEFEF8);
        canvas.drawRRect(
            RRect.fromRectAndRadius(e.value.deflate(0.7), const Radius.circular(4)),
            paint);
        if (black) continue;
        final octave = e.key ~/ 12 - 1;
        final text = TextPainter(
            text: TextSpan(
                text: '${names[e.key % 12]}$octave',
                style: TextStyle(
                    color: Colors.black,
                    fontSize: min(11.0, w * 0.4),
                    backgroundColor: const [
                      Color(0xFFF5EDB0),
                      Color(0xFFBBFABB),
                      Color(0xFF80DED9),
                      Color(0xFF99B7F2)
                    ][(octave - 3).clamp(0, 3)])),
            textDirection: TextDirection.ltr)
          ..layout();
        text.paint(canvas,
            Offset(e.value.center.dx - text.width / 2, size.height - 18));
      }
    }
  }

  @override
  bool shouldRepaint(PianoPainter old) => true;
}