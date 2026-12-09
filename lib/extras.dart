import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_state.dart';
import 'backends.dart';
import 'models.dart';
import 'pro.dart';
import 'sessions.dart';
import 'store.dart';

void _snack(BuildContext context, String msg) =>
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));

// ------------------------------------------------------- ~/.ssh/config import

/// Turns the text of an OpenSSH config file into connections.
/// Wildcard hosts are skipped; ProxyJump becomes a jump host.
List<Connection> parseSshConfig(String text) {
  final out = <Connection>[];
  final jumpNames = <Connection, String>{};
  var block = <Connection>[];
  final line = RegExp(r'^(\S+?)(?:\s*=\s*|\s+)(.+)$');
  for (final raw in text.split('\n')) {
    final t = raw.trim();
    if (t.isEmpty || t.startsWith('#')) continue;
    final m = line.firstMatch(t);
    if (m == null) continue;
    final key = m.group(1)!.toLowerCase();
    final val = m.group(2)!.trim().replaceAll('"', '');
    if (key == 'host') {
      block = [];
      for (final a in val.split(RegExp(r'\s+'))) {
        if (a.contains('*') || a.contains('?') || a.startsWith('!')) continue;
        final c = Connection(id: newId(), name: a, host: a);
        block.add(c);
        out.add(c);
      }
    } else if (key == 'match') {
      block = [];
    } else {
      for (final c in block) {
        if (key == 'hostname') {
          c.host = val;
        } else if (key == 'user') {
          c.username = val;
        } else if (key == 'port') {
          c.port = int.tryParse(val) ?? 22;
        } else if (key == 'proxyjump') {
          jumpNames[c] = val.split(',').first.trim();
        }
      }
    }
  }
  for (final e in jumpNames.entries) {
    var n = e.value;
    final at = n.lastIndexOf('@');
    if (at >= 0) n = n.substring(at + 1);
    final colon = n.lastIndexOf(':');
    if (colon > 0) n = n.substring(0, colon);
    for (final c in [...out, ...store.connections]) {
      if (c != e.key && (c.name == n || c.host == n)) {
        e.key.jumpId = c.id;
        break;
      }
    }
  }
  return out;
}

Future<void> importSshConfig(BuildContext context) async {
  final data = await Clipboard.getData(Clipboard.kTextPlain);
  final text = data?.text ?? '';
  final found = parseSshConfig(text).where((c) {
    return !store.connections
        .any((e) => e.host == c.host && e.port == c.port && e.username == c.username);
  }).toList();
  if (!context.mounted) return;
  if (found.isEmpty) {
    _snack(context, 'No new hosts found - copy the text of ~/.ssh/config first');
    return;
  }
  final ok = await prompter.confirm('Import ${found.length} host(s)?',
      found.map((c) => '${c.name}  (${c.address})').join('\n'),
      ok: 'Import');
  if (!ok) return;
  for (final c in found) {
    await store.saveConnection(c);
  }
  if (context.mounted) {
    _snack(context, 'Imported ${found.length} connection(s). Set passwords or keys in each one.');
  }
}

// ------------------------------------------------------------ Sync over SFTP

const _syncFile = '.lemonssh-sync.json';

Future<Connection?> _pickServer(BuildContext context) {
  final list = store.connections.where((c) => c.type == ConnType.ssh).toList();
  if (list.isEmpty) {
    _snack(context, 'Add an SSH connection first');
    return Future.value(null);
  }
  return showModalBottomSheet<Connection>(
    context: context,
    builder: (ctx) => SafeArea(
      child: ListView(shrinkWrap: true, children: [
        const ListTile(
            title: Text('Choose your sync server', style: TextStyle(fontWeight: FontWeight.bold))),
        for (final c in list)
          ListTile(
            leading: const Icon(Icons.dns),
            title: Text(c.label),
            subtitle: Text(c.address),
            onTap: () => Navigator.pop(ctx, c),
          ),
      ]),
    ),
  );
}

/// Pro: keeps connections, snippets and forwards in one file on your own
/// server (~/.lemonssh-sync.json), so a second phone can pull them.
/// Passwords and private keys are never uploaded.
Future<void> syncServer(BuildContext context, {required bool push}) async {
  if (!await requirePro(context, 'Sync')) return;
  if (!context.mounted) return;
  final c = await _pickServer(context);
  if (c == null || !context.mounted) return;
  _snack(context, push ? 'Uploading...' : 'Downloading...');
  SSHClient? client;
  try {
    client = await connectSsh(c, store, prompter);
    final sftp = await client.sftp();
    if (push) {
      final text = await store.exportJson(secrets: false);
      final f = await sftp.open(_syncFile,
          mode: SftpFileOpenMode.create | SftpFileOpenMode.write | SftpFileOpenMode.truncate);
      await f.write(Stream.value(Uint8List.fromList(utf8.encode(text))));
      await f.close();
      try {
        await client.run('chmod 600 ~/$_syncFile');
      } catch (_) {}
      if (context.mounted) _snack(context, 'Uploaded to ${c.label}');
    } else {
      final f = await sftp.open(_syncFile);
      final b = BytesBuilder();
      await for (final chunk in f.read()) {
        b.add(chunk);
      }
      await f.close();
      final r = await store.importJson(utf8.decode(b.takeBytes()));
      if (context.mounted) _snack(context, 'Downloaded: $r');
    }
  } catch (e) {
    if (context.mounted) {
      _snack(context, push ? 'Upload failed: $e' : 'Download failed (nothing uploaded yet?): $e');
    }
  } finally {
    client?.close();
  }
}

// -------------------------------------------------------- Scrollback tools

String scrollbackText(ActiveSession s) {
  final lines = s.terminal.buffer.lines;
  final out = <String>[];
  for (var i = 0; i < lines.length; i++) {
    out.add(lines[i].getText().trimRight());
  }
  while (out.isNotEmpty && out.last.isEmpty) {
    out.removeLast();
  }
  return out.join('\n');
}

Future<void> searchScrollback(BuildContext context, ActiveSession s) async {
  final q = await prompter.ask('Search the scrollback');
  if (q == null || q.isEmpty || !context.mounted) return;
  final lines = scrollbackText(s).split('\n');
  final ql = q.toLowerCase();
  final hits = <int>[];
  for (var i = 0; i < lines.length; i++) {
    if (lines[i].toLowerCase().contains(ql)) hits.add(i);
  }
  if (hits.isEmpty) {
    _snack(context, 'No matches');
    return;
  }
  final shown = hits.length > 300 ? hits.sublist(hits.length - 300) : hits;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (ctx) => SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.7),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            title: Text('${hits.length} matches for "$q"',
                style: const TextStyle(fontWeight: FontWeight.bold)),
            subtitle: const Text('Tap a line to copy it'),
          ),
          const Divider(height: 1),
          Expanded(
            child: ListView.builder(
              itemCount: shown.length,
              itemBuilder: (c, i) {
                final n = shown[i];
                return ListTile(
                  dense: true,
                  leading: Text('${n + 1}'),
                  title: Text(lines[n],
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: lines[n]));
                    Navigator.pop(ctx);
                    _snack(context, 'Line copied');
                  },
                );
              },
            ),
          ),
        ]),
      ),
    ),
  );
}

Future<void> saveScrollbackLog(BuildContext context, ActiveSession s) async {
  final text = scrollbackText(s);
  final base = s.title.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
  final name = '$base-${DateTime.now().millisecondsSinceEpoch ~/ 1000}.log';
  try {
    final path = await FilePicker.platform.saveFile(
        dialogTitle: 'Save session log',
        fileName: name,
        bytes: Uint8List.fromList(utf8.encode(text)));
    if (context.mounted) _snack(context, path == null ? 'Cancelled' : 'Log saved');
  } catch (e) {
    if (context.mounted) _snack(context, 'Could not save: $e');
  }
}

// ----------------------------------------------------------- Server status

/// Free: one tap shows uptime, load, RAM and disk of the connected server.
Future<void> serverStatus(BuildContext context, ActiveSession s) async {
  final client = s.sshClient;
  if (client == null) {
    _snack(context, 'Only for connected SSH sessions');
    return;
  }
  _snack(context, 'Reading server status...');
  String text;
  try {
    const cmd = r'''echo "Host: $(hostname)"; uptime -p 2>/dev/null; echo "Load: $(cut -d' ' -f1-3 /proc/loadavg)"; free -h | awk '/Mem/{print "RAM: "$3" / "$2}'; df -h / | awk 'NR==2{print "Disk /: "$3" / "$2" ("$5")"}'; true''';
    final bytes = await client.run(cmd).timeout(const Duration(seconds: 20));
    text = utf8.decode(bytes, allowMalformed: true).trim();
    if (text.isEmpty) text = '(no output)';
  } catch (e) {
    text = 'Error: $e';
  }
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(s.title),
      content: SelectableText(text, style: const TextStyle(fontFamily: 'monospace', fontSize: 13)),
      actions: [TextButton(onPressed: () => Navigator.pop(c), child: const Text('OK'))],
    ),
  );
}

// ----------------------------------------------------------- Multi-exec

/// Pro: run one command on several servers and see every result.
class MultiExecScreen extends StatefulWidget {
  const MultiExecScreen({super.key});

  @override
  State<MultiExecScreen> createState() => _MultiExecScreenState();
}

class _MultiExecScreenState extends State<MultiExecScreen> {
  final _cmd = TextEditingController();
  final _picked = <String>{};
  final _results = <String, String>{};
  final _running = <String>{};
  bool _busy = false;

  @override
  void dispose() {
    _cmd.dispose();
    super.dispose();
  }

  Future<void> _runOne(Connection c, String cmd) async {
    SSHClient? client;
    String out;
    try {
      client = await connectSsh(c, store, prompter);
      final bytes = await client.run(cmd).timeout(const Duration(seconds: 60));
      out = utf8.decode(bytes, allowMalformed: true).trimRight();
      if (out.isEmpty) out = '(no output)';
    } catch (e) {
      out = 'Error: $e';
    }
    client?.close();
    if (!mounted) return;
    setState(() {
      _results[c.id] = out;
      _running.remove(c.id);
    });
  }

  Future<void> _run() async {
    final cmd = _cmd.text.trim();
    final targets = store.connections.where((c) => _picked.contains(c.id)).toList();
    if (cmd.isEmpty || targets.isEmpty) {
      _snack(context, 'Pick servers and type a command');
      return;
    }
    final ok = await prompter.confirm('Run on ${targets.length} server(s)?', cmd, ok: 'Run');
    if (!ok || !mounted) return;
    setState(() {
      _busy = true;
      _results.clear();
      _running
        ..clear()
        ..addAll(targets.map((c) => c.id));
    });
    await Future.wait(targets.map((c) => _runOne(c, cmd)));
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final servers = store.connections.where((c) => c.type == ConnType.ssh).toList();
    return Scaffold(
      appBar: AppBar(
        backgroundColor: kBrand,
        foregroundColor: Colors.white,
        title: const Text('Run on many servers'),
      ),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          if (servers.isEmpty)
            const Padding(padding: EdgeInsets.all(16), child: Text('Add SSH connections first.')),
          for (final c in servers)
            CheckboxListTile(
              value: _picked.contains(c.id),
              title: Text(c.label),
              subtitle: Text(c.address),
              onChanged: _busy
                  ? null
                  : (v) => setState(() {
                        if (v == true) {
                          _picked.add(c.id);
                        } else {
                          _picked.remove(c.id);
                        }
                      }),
            ),
          const SizedBox(height: 12),
          TextField(
            controller: _cmd,
            autocorrect: false,
            enableSuggestions: false,
            minLines: 1,
            maxLines: 4,
            decoration: const InputDecoration(labelText: 'Command', border: OutlineInputBorder()),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: _busy ? null : _run,
            icon: const Icon(Icons.play_arrow),
            label: Text(_busy ? 'Running...' : 'RUN ON ${_picked.length} SERVER(S)'),
          ),
          const SizedBox(height: 12),
          for (final c in servers)
            if (_results.containsKey(c.id) || _running.contains(c.id))
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(c.label, style: const TextStyle(fontWeight: FontWeight.bold)),
                      const SizedBox(height: 6),
                      if (_running.contains(c.id))
                        const LinearProgressIndicator()
                      else
                        SelectableText(_results[c.id] ?? '',
                            style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
                    ],
                  ),
                ),
              ),
        ],
      ),
    );
  }
}
