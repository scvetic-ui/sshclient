import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' as cr;
import 'package:dartssh2/dartssh2.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart' as fln;

import 'app_state.dart';
import 'backends.dart';
import 'extras.dart' show parseSshConfig;
import 'lock.dart';
import 'models.dart';
import 'pro.dart';
import 'store.dart';

void _snack(BuildContext context, String msg) =>
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));

// ------------------------------------------------------------ Reading input

/// Lets the user pick where text comes from: a file or the clipboard.
Future<String?> _readSource(BuildContext context) async {
  final src = await showModalBottomSheet<String>(
    context: context,
    builder: (ctx) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(
          leading: const Icon(Icons.folder_open),
          title: const Text('Choose a file'),
          onTap: () => Navigator.pop(ctx, 'file'),
        ),
        ListTile(
          leading: const Icon(Icons.content_paste),
          title: const Text('Paste from clipboard'),
          onTap: () => Navigator.pop(ctx, 'clip'),
        ),
      ]),
    ),
  );
  if (src == 'file') {
    final r = await FilePicker.platform.pickFiles(withData: true);
    final b = r?.files.first.bytes;
    if (b == null) return null;
    return utf8.decode(b, allowMalformed: true);
  }
  if (src == 'clip') return (await Clipboard.getData(Clipboard.kTextPlain))?.text;
  return null;
}

// ---------------------------------------------------- Import from other apps

Connection _mk(String host, {String? name, int port = 22, String user = ''}) => Connection(
      id: newId(),
      name: (name == null || name.isEmpty) ? host : name,
      host: host,
      port: port,
      username: user,
    );

String? _firstStr(Map<String, dynamic> m, List<String> keys) {
  for (final k in keys) {
    final v = m[k];
    if (v is String && v.trim().isNotEmpty) return v.trim();
    if (v is num) return v.toString();
  }
  return null;
}

List<Connection> _fromJson(dynamic j) {
  final out = <Connection>[];
  void walk(dynamic n) {
    if (n is List) {
      for (final e in n) {
        walk(e);
      }
    } else if (n is Map) {
      final m = <String, dynamic>{for (final e in n.entries) e.key.toString().toLowerCase(): e.value};
      final host = _firstStr(m, const ['hostname', 'host', 'address', 'ip', 'server']);
      if (host != null) {
        out.add(_mk(host,
            name: _firstStr(m, const ['label', 'name', 'alias', 'nickname', 'title']),
            port: int.tryParse(_firstStr(m, const ['port']) ?? '') ?? 22,
            user: _firstStr(m, const ['username', 'user', 'login']) ?? ''));
      } else {
        for (final v in n.values) {
          walk(v);
        }
      }
    }
  }

  walk(j);
  return out;
}

List<String> _csvLine(String line) {
  final out = <String>[];
  final cur = StringBuffer();
  var q = false;
  for (var i = 0; i < line.length; i++) {
    final ch = line[i];
    if (ch == '"') {
      if (q && i + 1 < line.length && line[i + 1] == '"') {
        cur.write('"');
        i++;
      } else {
        q = !q;
      }
    } else if (ch == ',' && !q) {
      out.add(cur.toString().trim());
      cur.clear();
    } else {
      cur.write(ch);
    }
  }
  out.add(cur.toString().trim());
  return out;
}

List<Connection> _fromCsv(String t) {
  final lines = t.split('\n').where((l) => l.trim().isNotEmpty).toList();
  if (lines.length < 2) return [];
  final head = _csvLine(lines.first).map((e) => e.toLowerCase()).toList();
  int col(List<String> names) {
    for (final n in names) {
      final i = head.indexOf(n);
      if (i >= 0) return i;
    }
    return -1;
  }

  final h = col(const ['hostname', 'host', 'address', 'ip', 'server']);
  if (h < 0) return [];
  final n = col(const ['label', 'name', 'alias', 'nickname', 'title']);
  final p = col(const ['port']);
  final u = col(const ['username', 'user', 'login']);
  final out = <Connection>[];
  for (final l in lines.skip(1)) {
    final c = _csvLine(l);
    String cell(int i) => i >= 0 && i < c.length ? c[i] : '';
    final host = cell(h);
    if (host.isEmpty) continue;
    out.add(_mk(host, name: cell(n), port: int.tryParse(cell(p)) ?? 22, user: cell(u)));
  }
  return out;
}

/// PuTTY registry export (.reg).
List<Connection> _fromReg(String t) {
  final out = <Connection>[];
  String? name;
  var host = '';
  var port = 22;
  var user = '';
  String unq(String v) => v.trim().replaceAll('"', '');
  void flush() {
    if (name != null && host.isNotEmpty && !name!.startsWith('Default')) {
      out.add(_mk(host, name: Uri.decodeComponent(name!), port: port, user: user));
    }
    host = '';
    port = 22;
    user = '';
  }

  for (final raw in t.split('\n')) {
    final l = raw.trim();
    if (l.startsWith('[')) {
      flush();
      name = RegExp(r'Sessions\\([^\]]+)\]').firstMatch(l)?.group(1);
    } else {
      final m = RegExp(r'^"(\w+)"=(.*)$').firstMatch(l);
      if (m == null) continue;
      final k = m.group(1)!;
      final v = m.group(2)!;
      if (k == 'HostName') {
        host = unq(v);
      } else if (k == 'UserName') {
        user = unq(v);
      } else if (k == 'PortNumber' && v.startsWith('dword:')) {
        port = int.tryParse(v.substring(6), radix: 16) ?? 22;
      }
    }
  }
  flush();
  return out;
}

/// One host per line: user@host:port
List<Connection> _fromLines(String t) {
  final re = RegExp(r'^(?:([\w.\-]+)@)?([\w.\-]+)(?::(\d+))?$');
  final out = <Connection>[];
  for (final l in t.split('\n')) {
    final m = re.firstMatch(l.trim());
    if (m == null) continue;
    out.add(_mk(m.group(2)!, port: int.tryParse(m.group(3) ?? '') ?? 22, user: m.group(1) ?? ''));
  }
  return out;
}

/// Detects the format: JSON (Termius/ConnectBot style exports), CSV,
/// PuTTY .reg, OpenSSH config, or plain user@host:port lines.
List<Connection> parseAny(String text) {
  final t = text.trim();
  if (t.isEmpty) return [];
  if (t.startsWith('{') || t.startsWith('[')) {
    try {
      final r = _fromJson(jsonDecode(t));
      if (r.isNotEmpty) return r;
    } catch (_) {}
  }
  if (t.contains('[HKEY_')) return _fromReg(t);
  final first = t.split('\n').first.toLowerCase();
  if (first.contains(',') && RegExp(r'host|address|\bip\b|server').hasMatch(first)) {
    final r = _fromCsv(t);
    if (r.isNotEmpty) return r;
  }
  final cfg = parseSshConfig(t);
  if (cfg.isNotEmpty) return cfg;
  return _fromLines(t);
}

Future<void> importAny(BuildContext context) async {
  final text = await _readSource(context);
  if (text == null || !context.mounted) return;
  final found = parseAny(text).where((c) {
    return !store.connections
        .any((e) => e.host == c.host && e.port == c.port && e.username == c.username);
  }).toList();
  if (found.isEmpty) {
    _snack(context, 'No new hosts recognised in that text');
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

// ------------------------------------------------------- Encrypted backups

const _encMagic = 'LEMONSSH-ENC1:';
final _pbkdf2 = cr.Pbkdf2(macAlgorithm: cr.Hmac.sha256(), iterations: 60000, bits: 256);
final _gcm = cr.AesGcm.with256bits();

List<int> _rand(int n) {
  final r = Random.secure();
  return List<int>.generate(n, (_) => r.nextInt(256));
}

Future<String> encryptText(String text, String pass) async {
  final salt = _rand(16);
  final key = await _pbkdf2.deriveKeyFromPassword(password: pass, nonce: salt);
  final box = await _gcm.encrypt(utf8.encode(text), secretKey: key);
  return _encMagic + base64Encode([...salt, ...box.concatenation()]);
}

Future<String> decryptText(String data, String pass) async {
  final t = data.trim();
  if (!t.startsWith(_encMagic)) throw const FormatException('this is not an encrypted LemonSSH file');
  final raw = base64Decode(t.substring(_encMagic.length));
  if (raw.length < 40) throw const FormatException('the file is damaged');
  final salt = raw.sublist(0, 16);
  final key = await _pbkdf2.deriveKeyFromPassword(password: pass, nonce: salt);
  final box = cr.SecretBox.fromConcatenation(raw.sublist(16), nonceLength: 12, macLength: 16);
  List<int> clear;
  try {
    clear = await _gcm.decrypt(box, secretKey: key);
  } catch (_) {
    throw Exception('wrong passphrase or damaged file');
  }
  return utf8.decode(clear);
}

Future<String?> _newPassphrase(BuildContext context) async {
  final p1 = await prompter.ask('Choose a passphrase (you cannot recover it!)', secret: true);
  if (p1 == null) return null;
  if (p1.length < 6) {
    if (context.mounted) _snack(context, 'Use at least 6 characters');
    return null;
  }
  final p2 = await prompter.ask('Repeat the passphrase', secret: true);
  if (p2 != p1) {
    if (context.mounted) _snack(context, 'The passphrases do not match');
    return null;
  }
  return p1;
}

/// Backup with passwords and keys, encrypted with a passphrase (AES-256-GCM).
Future<void> exportEncrypted(BuildContext context) async {
  final pass = await _newPassphrase(context);
  if (pass == null || !context.mounted) return;
  _snack(context, 'Encrypting...');
  try {
    final enc = await encryptText(await store.exportJson(secrets: true), pass);
    final path = await FilePicker.platform.saveFile(
        dialogTitle: 'Save encrypted backup',
        fileName: 'lemonssh-backup.lsb',
        bytes: Uint8List.fromList(utf8.encode(enc)));
    if (context.mounted) _snack(context, path == null ? 'Cancelled' : 'Encrypted backup saved');
  } catch (e) {
    if (context.mounted) _snack(context, 'Backup failed: $e');
  }
}

Future<void> importEncrypted(BuildContext context) async {
  final text = await _readSource(context);
  if (text == null || !context.mounted) return;
  final pass = await prompter.ask('Passphrase of the backup', secret: true);
  if (pass == null || !context.mounted) return;
  _snack(context, 'Decrypting...');
  try {
    final r = await store.importJson(await decryptText(text, pass));
    if (context.mounted) _snack(context, 'Imported: $r');
  } catch (e) {
    if (context.mounted) _snack(context, 'Import failed: $e');
  }
}

const _encSyncFile = '.lemonssh-sync.enc';

/// Pro: like the normal sync, but passwords and keys are included. The file on
/// your server is encrypted with a passphrase that never leaves the phone.
Future<void> syncEncrypted(BuildContext context, {required bool push}) async {
  if (!await requirePro(context, 'Encrypted sync')) return;
  if (!context.mounted) return;
  final list = store.connections.where((c) => c.type == ConnType.ssh).toList();
  if (list.isEmpty) {
    _snack(context, 'Add an SSH connection first');
    return;
  }
  final c = await showModalBottomSheet<Connection>(
    context: context,
    builder: (ctx) => SafeArea(
      child: ListView(shrinkWrap: true, children: [
        const ListTile(
            title: Text('Choose your sync server', style: TextStyle(fontWeight: FontWeight.bold))),
        for (final e in list)
          ListTile(
            leading: const Icon(Icons.dns),
            title: Text(e.label),
            subtitle: Text(e.address),
            onTap: () => Navigator.pop(ctx, e),
          ),
      ]),
    ),
  );
  if (c == null || !context.mounted) return;
  final pass = push
      ? await _newPassphrase(context)
      : await prompter.ask('Passphrase of the encrypted sync file', secret: true);
  if (pass == null || !context.mounted) return;
  _snack(context, push ? 'Encrypting and uploading...' : 'Downloading and decrypting...');
  SSHClient? client;
  try {
    client = await connectSsh(c, store, prompter);
    final sftp = await client.sftp();
    if (push) {
      final enc = await encryptText(await store.exportJson(secrets: true), pass);
      final f = await sftp.open(_encSyncFile,
          mode: SftpFileOpenMode.create | SftpFileOpenMode.write | SftpFileOpenMode.truncate);
      await f.write(Stream.value(Uint8List.fromList(utf8.encode(enc))));
      await f.close();
      try {
        await client.run('chmod 600 ~/$_encSyncFile');
      } catch (_) {}
      if (context.mounted) _snack(context, 'Uploaded (encrypted) to ${c.label}');
    } else {
      final f = await sftp.open(_encSyncFile);
      final b = BytesBuilder();
      await for (final chunk in f.read()) {
        b.add(chunk);
      }
      await f.close();
      final r = await store.importJson(await decryptText(utf8.decode(b.takeBytes()), pass));
      if (context.mounted) _snack(context, 'Downloaded: $r');
    }
  } catch (e) {
    if (context.mounted) _snack(context, 'Failed: $e');
  } finally {
    client?.close();
  }
}

// ------------------------------------------------------ Snippets (Pro-free)

/// Snippets may contain {{name}} placeholders; they are asked for before running.
Future<String?> fillSnippet(String command) async {
  final re = RegExp(r'\{\{\s*([A-Za-z_][A-Za-z0-9_]*)\s*\}\}');
  final names = re.allMatches(command).map((m) => m.group(1)!).toSet();
  if (names.isEmpty) return command;
  final values = <String, String>{};
  for (final n in names) {
    final v = await prompter.ask('Value for $n');
    if (v == null) return null;
    values[n] = v;
  }
  return command.replaceAllMapped(re, (m) => values[m.group(1)!] ?? '');
}

/// Snippet list for the terminal menu. A name like "Docker/restart" puts the
/// snippet under a "Docker" heading.
List<Widget> snippetTiles(BuildContext ctx) {
  final list = [...store.snippets]
    ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  final out = <Widget>[];
  String? last;
  for (final s in list) {
    var group = '';
    var title = s.name.isEmpty ? s.command : s.name;
    final slash = s.name.indexOf('/');
    if (slash > 0) {
      group = s.name.substring(0, slash).trim();
      title = s.name.substring(slash + 1).trim();
    }
    if (group != last) {
      if (group.isNotEmpty) {
        out.add(Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Text(group, style: const TextStyle(fontWeight: FontWeight.bold, color: kBrand)),
        ));
      }
      last = group;
    }
    out.add(ListTile(
      leading: const Icon(Icons.play_arrow),
      title: Text(title),
      subtitle: Text(s.command, maxLines: 1, overflow: TextOverflow.ellipsis),
      onTap: () => Navigator.pop(ctx, s.command),
    ));
  }
  return out;
}

// ------------------------------------------------------ Key protection (Pro)

Future<void> toggleKeyLock(BuildContext context, bool on) async {
  if (on) {
    if (!await requirePro(context, 'Fingerprint for SSH keys')) return;
    if (!context.mounted) return;
    if (!await deviceAuthSupported()) {
      if (context.mounted) {
        _snack(context, 'Set up a screen lock or fingerprint in your phone settings first');
      }
      return;
    }
  }
  final ok = await authenticateUser(
      on ? 'Confirm to protect your SSH keys' : 'Confirm to turn the key protection off');
  if (!ok) return;
  store.keyLock = on;
  await store.saveSettings();
}

// ------------------------------------------------------ File preview (SFTP)

class PreviewPage extends StatelessWidget {
  final String name;
  final Uint8List bytes;
  final bool isImage;
  const PreviewPage({super.key, required this.name, required this.bytes, required this.isImage});

  @override
  Widget build(BuildContext context) {
    final Widget body;
    if (isImage) {
      body = InteractiveViewer(
        maxScale: 8,
        child: Center(
          child: Image.memory(bytes,
              errorBuilder: (c, e, s) => const Text('This image cannot be displayed')),
        ),
      );
    } else if (bytes.contains(0)) {
      body = const Center(child: Text('Binary file - download it instead'));
    } else {
      body = SingleChildScrollView(
        padding: const EdgeInsets.all(12),
        child: SelectableText(utf8.decode(bytes, allowMalformed: true),
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
      );
    }
    return Scaffold(
      appBar: AppBar(backgroundColor: kBrand, foregroundColor: Colors.white, title: Text(name)),
      body: body,
    );
  }
}

// ----------------------------------------- Notification when a command ends

final doneNotifier = DoneNotifier();

/// Shows a notification when a command that ran for 10+ seconds has produced
/// its last output and the app is in the background.
class DoneNotifier with WidgetsBindingObserver {
  final _plugin = fln.FlutterLocalNotificationsPlugin();
  bool _background = false;
  bool _ready = false;

  Future<void> init() async {
    WidgetsBinding.instance.addObserver(this);
    try {
      await _plugin.initialize(const fln.InitializationSettings(
          android: fln.AndroidInitializationSettings('@mipmap/ic_launcher'),
          iOS: fln.DarwinInitializationSettings()));
      _ready = true;
    } catch (_) {}
    Timer.periodic(const Duration(seconds: 2), (_) => _tick());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _background = state != AppLifecycleState.resumed;
  }

  void _tick() {
    final now = DateTime.now();
    for (final s in sessions.sessions) {
      final start = s.cmdStart;
      if (start == null) continue;
      if (now.difference(s.lastOut) < const Duration(seconds: 3)) continue;
      s.cmdStart = null;
      final took = s.lastOut.difference(start);
      if (took >= const Duration(seconds: 10) &&
          _ready &&
          _background &&
          store.notifyDone &&
          s.connected) {
        _show(s.title, 'Command finished or waiting for input');
      }
    }
  }

  Future<void> _show(String title, String body) async {
    try {
      await _plugin.show(
        DateTime.now().millisecondsSinceEpoch ~/ 1000 % 100000,
        title,
        body,
        const fln.NotificationDetails(
          iOS: fln.DarwinNotificationDetails(),
          android: fln.AndroidNotificationDetails(
            'lemonssh_done',
            'Command finished',
            channelDescription: 'A long command in a session has finished',
            importance: fln.Importance.high,
            priority: fln.Priority.high,
          ),
        ),
      );
    } catch (_) {}
  }
}
