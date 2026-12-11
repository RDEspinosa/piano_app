import 'dart:io';
import 'package:flutter/material.dart';
import 'package:file_selector/file_selector.dart';
import 'package:path_provider/path_provider.dart';
import 'main.dart';

/// Biblioteca: guarda copias de los .mid dentro de la app.
/// Devuelve la ruta de la canción elegida.
class LibraryPage extends StatefulWidget {
  const LibraryPage({super.key});
  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  List<File>? songs;

  @override
  void initState() {
    super.initState();
    refresh();
  }

  Future<Directory> folder() async {
    final docs = await getApplicationDocumentsDirectory();
    return Directory('${docs.path}/songs').create(recursive: true);
  }

  String nameOf(File f) => f.uri.pathSegments.last
      .replaceAll(RegExp(r'\.midi?$', caseSensitive: false), '');

  Future<void> refresh() async {
    final files = (await folder()).listSync().whereType<File>().toList()
      ..sort((a, b) =>
          nameOf(a).toLowerCase().compareTo(nameOf(b).toLowerCase()));
    if (mounted) setState(() => songs = files);
  }

  Future<void> add() async {
    final picked = await openFiles();
    if (picked.isEmpty) return;
    final dir = await folder();
    final failed = <String>[];
    for (final file in picked) {
      final beat = midiBeat; // validar no debe cambiar el tempo actual
      try {
        final bytes = await file.readAsBytes();
        if (parseMidi(bytes).isEmpty) throw const FormatException();
        var name = file.name.replaceAll(RegExp(r'[/\\]'), '_');
        if (!RegExp(r'\.midi?$', caseSensitive: false).hasMatch(name)) {
          name = '$name.mid';
        }
        await File('${dir.path}/$name').writeAsBytes(bytes);
      } catch (_) {
        failed.add(file.name);
      }
      midiBeat = beat;
    }
    await refresh();
    if (mounted && failed.isNotEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('No se pudo agregar: ${failed.join(', ')}')));
    }
  }

  Future<void> remove(File song) async {
    final ok = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
                title: Text('¿Borrar "${nameOf(song)}"?'),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(dialog, false),
                      child: const Text('Cancelar')),
                  TextButton(
                      onPressed: () => Navigator.pop(dialog, true),
                      child: const Text('Borrar')),
                ]));
    if (ok != true) return;
    await song.delete();
    await refresh();
  }

  @override
  Widget build(BuildContext context) {
    final list = songs;
    return Scaffold(
      appBar: AppBar(title: const Text('$appName: mis canciones')),
      floatingActionButton: FloatingActionButton.extended(
          onPressed: add,
          icon: const Icon(Icons.add),
          label: const Text('Agregar .mid')),
      body: list == null
          ? const Center(child: CircularProgressIndicator())
          : list.isEmpty
              ? const Center(child: Text('Agrega tu primera canción'))
              : ListView.builder(
                  padding: const EdgeInsets.only(bottom: 88),
                  itemCount: list.length,
                  itemBuilder: (_, i) => ListTile(
                      leading: const Icon(Icons.music_note,
                          color: Color(0xFFFFBB33)),
                      title: Text(nameOf(list[i])),
                      onTap: () => Navigator.pop(context, list[i].path),
                      trailing: IconButton(
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () => remove(list[i])))),
    );
  }
}
