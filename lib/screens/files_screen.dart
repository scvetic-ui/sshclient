import 'dart:async';
import 'dart:convert';
import '../extras2.dart';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../app_state.dart';
import '../pro.dart';
import '../sessions.dart';

/// Opens the file browser for an SSH session (SFTP over the same connection).
void openFiles(BuildContext context, ActiveSession session) {
  final client = session.sshClient;
  if (client == null) {
    ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('File transfer needs a connected SSH session')));
    return;
  }
  Navigator.push(
      context, MaterialPageRoute(builder: (_) => FilesScreen(session: session, client: client)));
}

String _fmtSize(int? b) {
  if (b == null) return '';
  if (b < 1024) return '$b B';
  if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
  if (b < 1024 * 1024 * 1024) return '${(b / 1024 / 1024).toStringAsFixed(1)} MB';
  return '${(b / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
}

String _join(String dir, String name) => dir == '/' ? '/$name' : '$dir/$name';

String _parent(String dir) {
  if (dir == '/' || dir.isEmpty) return '/';
  final i = dir.lastIndexOf('/');
  return i <= 0 ? '/' : dir.substring(0, i);
}

enum _Sort { name, size, date }

String _fmtDate(int? secs) {
  if (secs == null) return '';
  final d = DateTime.fromMillisecondsSinceEpoch(secs * 1000);
  String two(int n) => n.toString().padLeft(2, '0');
  return '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
}

class FilesScreen extends StatefulWidget {
  final ActiveSession session;
  final SSHClient client;
  const FilesScreen({super.key, required this.session, required this.client});

  @override
  State<FilesScreen> createState() => _FilesScreenState();
}

class _FilesScreenState extends State<FilesScreen> {
  SftpClient? _sftp;
  String _path = '/';
  List<SftpName> _items = [];
  bool _loading = true;
  String? _error;

  // Transfer progress (null = idle).
  String? _busyLabel;
  double? _progress;
  bool _cancel = false;

  // Search and sort.
  bool _searching = false;
  String _query = '';
  _Sort _sort = _Sort.name;

  List<SftpName> get _visible {
    var l = _items;
    if (_query.isNotEmpty) {
      final q = _query.toLowerCase();
      l = l.where((e) => e.filename.toLowerCase().contains(q)).toList();
    }
    return [...l]..sort((a, b) {
        if (a.attr.isDirectory != b.attr.isDirectory) return a.attr.isDirectory ? -1 : 1;
        return switch (_sort) {
          _Sort.size => (b.attr.size ?? 0).compareTo(a.attr.size ?? 0),
          _Sort.date => (b.attr.modifyTime ?? 0).compareTo(a.attr.modifyTime ?? 0),
          _Sort.name => a.filename.toLowerCase().compareTo(b.filename.toLowerCase()),
        };
      });
  }

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    try {
      final sftp = await widget.client.sftp();
      _sftp = sftp;
      final home = await sftp.absolute('.');
      await _load(home);
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = 'Could not start SFTP: $e';
        });
      }
    }
  }

  @override
  void dispose() {
    _sftp?.close();
    super.dispose();
  }

  void _msg(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _load(String path) async {
    final sftp = _sftp;
    if (sftp == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await sftp.listdir(path);
      final items = list.where((e) => e.filename != '.' && e.filename != '..').toList();
      if (!mounted) return;
      setState(() {
        _path = path;
        _items = items;
        _query = '';
        _searching = false;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'Cannot open $path: $e';
      });
    }
  }

  Future<void> _upload() async {
    final sftp = _sftp;
    if (sftp == null) return;
    final result = await FilePicker.platform.pickFiles(allowMultiple: true, withReadStream: true);
    if (result == null) return;
    var done = 0;
    _cancel = false;
    for (final f in result.files) {
      if (_cancel) break;
      final stream = f.readStream;
      if (stream == null) continue;
      final total = f.size;
      final label = 'Uploading ${f.name} (${done + 1}/${result.files.length})';
      setState(() {
        _busyLabel = label;
        _progress = 0;
      });
      final target = _join(_path, f.name);
      try {
        final remote = await sftp.open(target,
            mode: SftpFileOpenMode.create | SftpFileOpenMode.write | SftpFileOpenMode.truncate);
        await remote.write(
          stream.takeWhile((_) => !_cancel).map((c) => Uint8List.fromList(c)),
          onProgress: (sent) {
            if (mounted && total > 0) {
              setState(() {
                _progress = sent / total;
                _busyLabel = '$label  ${_fmtSize(sent)} / ${_fmtSize(total)}';
              });
            }
          },
        );
        await remote.close();
        if (_cancel) {
          try {
            await sftp.remove(target); // do not leave a half-uploaded file
          } catch (_) {}
        } else {
          done++;
        }
      } catch (e) {
        _msg('Upload of ${f.name} failed: $e');
      }
    }
    final cancelled = _cancel;
    _cancel = false;
    if (mounted) setState(() => _busyLabel = null);
    if (cancelled) _msg('Upload cancelled');
    if (done > 0) _msg('Uploaded $done file${done == 1 ? '' : 's'}');
    await _load(_path);
  }

  Future<void> _download(SftpName item) async {
    final sftp = _sftp;
    if (sftp == null) return;
    final size = item.attr.size ?? 0;
    if (size > 200 * 1024 * 1024) {
      final ok = await prompter.confirm(
          'Large file', 'This file is ${_fmtSize(size)}. It is held in memory while downloading '
              'and may fail on low-memory phones. Continue?');
      if (!ok) return;
    }
    _cancel = false;
    setState(() {
      _busyLabel = 'Downloading ${item.filename}';
      _progress = 0;
    });
    try {
      final remote = await sftp.open(_join(_path, item.filename));
      final buffer = BytesBuilder(copy: false);
      var got = 0;
      await for (final chunk in remote.read()) {
        if (_cancel) break;
        buffer.add(chunk);
        got += chunk.length;
        if (mounted && size > 0) {
          setState(() {
            _progress = got / size;
            _busyLabel = 'Downloading ${item.filename}  ${_fmtSize(got)} / ${_fmtSize(size)}';
          });
        }
      }
      await remote.close();
      if (_cancel) {
        _cancel = false;
        _msg('Download cancelled');
        return;
      }
      if (mounted) setState(() => _busyLabel = null);
      final saved = await FilePicker.platform
          .saveFile(fileName: item.filename, bytes: buffer.takeBytes());
      if (saved != null) _msg('Saved ${item.filename}');
    } catch (e) {
      _msg('Download failed: $e');
    } finally {
      if (mounted) setState(() => _busyLabel = null);
    }
  }

  Future<void> _preview(SftpName item) async {
    final sftp = _sftp;
    if (sftp == null) return;
    final size = item.attr.size ?? 0;
    final isImg = RegExp(r'\.(png|jpe?g|gif|webp|bmp)$').hasMatch(item.filename.toLowerCase());
    if (size > (isImg ? 15 : 2) * 1024 * 1024) {
      _msg('File is too large to preview - download it instead');
      return;
    }
    setState(() {
      _busyLabel = 'Opening ${item.filename}';
      _progress = null;
    });
    try {
      final remote = await sftp.open(_join(_path, item.filename));
      final b = BytesBuilder(copy: false);
      await for (final c in remote.read()) {
        b.add(c);
      }
      await remote.close();
      if (!mounted) return;
      setState(() => _busyLabel = null);
      await Navigator.push(
          context,
          MaterialPageRoute(
              builder: (_) =>
                  PreviewPage(name: item.filename, bytes: b.takeBytes(), isImage: isImg)));
    } catch (e) {
      _msg('Preview failed: $e');
    } finally {
      if (mounted) setState(() => _busyLabel = null);
    }
  }

  Future<void> _delete(SftpName item) async {
    final sftp = _sftp;
    if (sftp == null) return;
    final ok = await prompter.confirm(
        'Delete', 'Delete ${item.attr.isDirectory ? 'folder' : 'file'} "${item.filename}"?'
            '${item.attr.isDirectory ? '\n\nThe folder must be empty.' : ''}',
        ok: 'Delete');
    if (!ok) return;
    try {
      final p = _join(_path, item.filename);
      if (item.attr.isDirectory) {
        await sftp.rmdir(p);
      } else {
        await sftp.remove(p);
      }
      await _load(_path);
    } catch (e) {
      _msg('Delete failed: $e');
    }
  }

  Future<void> _rename(SftpName item) async {
    final sftp = _sftp;
    if (sftp == null) return;
    final name = await prompter.ask('Rename', initial: item.filename);
    if (name == null || name.isEmpty || name == item.filename) return;
    try {
      await sftp.rename(_join(_path, item.filename), _join(_path, name));
      await _load(_path);
    } catch (e) {
      _msg('Rename failed: $e');
    }
  }

  String _sh(String s) => "'${s.replaceAll("'", r"'\''")}'";

  Future<void> _copyOrMove(SftpName item, bool move) async {
    final src = _join(_path, item.filename);
    final dest = await prompter.ask(move ? 'Move to (full path)' : 'Copy to (full path)',
        initial: src);
    if (dest == null || dest.isEmpty || dest == src) return;
    try {
      final cmd = move ? 'mv -- ${_sh(src)} ${_sh(dest)}' : 'cp -r -- ${_sh(src)} ${_sh(dest)}';
      final out = utf8.decode(await widget.client.run(cmd), allowMalformed: true).trim();
      _msg(out.isEmpty ? (move ? 'Moved' : 'Copied') : out);
      await _load(_path);
    } catch (e) {
      _msg('Failed: $e');
    }
  }

  Future<void> _copyTo(SftpName item) => _copyOrMove(item, false);

  Future<void> _moveTo(SftpName item) => _copyOrMove(item, true);

  Future<void> _chmod(SftpName item) async {
    if (!await requirePro(context, 'File permissions')) return;
    final sftp = _sftp;
    if (sftp == null) return;
    final m = item.attr.mode;
    int digit(bool r, bool w, bool x) => (r ? 4 : 0) + (w ? 2 : 0) + (x ? 1 : 0);
    final cur = m == null
        ? ''
        : '${digit(m.userRead, m.userWrite, m.userExecute)}'
            '${digit(m.groupRead, m.groupWrite, m.groupExecute)}'
            '${digit(m.otherRead, m.otherWrite, m.otherExecute)}';
    final text = await prompter.ask('Permissions (octal, e.g. 644 or 755)', initial: cur);
    if (text == null) return;
    final v = int.tryParse(text.trim(), radix: 8);
    if (v == null || v < 0 || v > 511 || text.trim().length > 3) {
      _msg('Enter three octal digits, like 644 or 755');
      return;
    }
    try {
      final mode = SftpFileMode(
        userRead: v & 256 != 0,
        userWrite: v & 128 != 0,
        userExecute: v & 64 != 0,
        groupRead: v & 32 != 0,
        groupWrite: v & 16 != 0,
        groupExecute: v & 8 != 0,
        otherRead: v & 4 != 0,
        otherWrite: v & 2 != 0,
        otherExecute: v & 1 != 0,
      );
      await sftp.setStat(_join(_path, item.filename), SftpFileAttrs(mode: mode));
      _msg('Permissions changed');
      await _load(_path);
    } catch (e) {
      _msg('Could not change permissions: $e');
    }
  }

  Future<void> _edit(SftpName item) async {
    if (!await requirePro(context, 'Edit files')) return;
    final sftp = _sftp;
    if (sftp == null) return;
    if ((item.attr.size ?? 0) > 1024 * 1024) {
      _msg('Files over 1 MB cannot be edited here');
      return;
    }
    final path = _join(_path, item.filename);
    String text;
    try {
      final f = await sftp.open(path);
      final b = BytesBuilder(copy: false);
      await for (final c in f.read()) {
        b.add(c);
      }
      await f.close();
      text = utf8.decode(b.takeBytes());
    } on FormatException {
      _msg('This is not a text file');
      return;
    } catch (e) {
      _msg('Could not open the file: $e');
      return;
    }
    if (!mounted) return;
    final result = await Navigator.push<String>(context,
        MaterialPageRoute(builder: (_) => _TextEditPage(name: item.filename, text: text)));
    if (result == null || result == text) return;
    try {
      final f = await sftp.open(path,
          mode: SftpFileOpenMode.create | SftpFileOpenMode.write | SftpFileOpenMode.truncate);
      await f.write(Stream.value(Uint8List.fromList(utf8.encode(result))));
      await f.close();
      _msg('Saved ${item.filename}');
      await _load(_path);
    } catch (e) {
      _msg('Save failed: $e');
    }
  }

  Future<void> _goTo() async {
    final p = await prompter.ask('Go to folder', initial: _path);
    if (p == null || p.trim().isEmpty) return;
    await _load(p.trim());
  }

  Future<void> _newFolder() async {
    final sftp = _sftp;
    if (sftp == null) return;
    final name = await prompter.ask('New folder');
    if (name == null || name.isEmpty) return;
    try {
      await sftp.mkdir(_join(_path, name));
      await _load(_path);
    } catch (e) {
      _msg('Could not create folder: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final busy = _busyLabel != null;
    return PopScope(
      canPop: _path == '/' || _loading || _error != null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _load(_parent(_path));
      },
      child: Scaffold(
        appBar: AppBar(
          title: _searching
              ? TextField(
                  autofocus: true,
                  style: const TextStyle(fontSize: 16),
                  decoration: const InputDecoration(hintText: 'Search in this folder', border: InputBorder.none),
                  onChanged: (v) => setState(() => _query = v.trim()),
                )
              : GestureDetector(
                  onTap: _loading || busy ? null : _goTo,
                  child: Text(_path, style: const TextStyle(fontSize: 16)),
                ),
          actions: [
            IconButton(
                tooltip: _searching ? 'Close search' : 'Search',
                icon: Icon(_searching ? Icons.search_off : Icons.search),
                onPressed: () => setState(() {
                      _searching = !_searching;
                      _query = '';
                    })),
            PopupMenuButton<_Sort>(
              tooltip: 'Sort',
              icon: const Icon(Icons.sort),
              initialValue: _sort,
              onSelected: (v) => setState(() => _sort = v),
              itemBuilder: (_) => const [
                PopupMenuItem(value: _Sort.name, child: Text('Sort by name')),
                PopupMenuItem(value: _Sort.size, child: Text('Sort by size (largest first)')),
                PopupMenuItem(value: _Sort.date, child: Text('Sort by date (newest first)')),
              ],
            ),
            IconButton(
                tooltip: 'Parent folder',
                icon: const Icon(Icons.arrow_upward),
                onPressed: _loading || _path == '/' ? null : () => _load(_parent(_path))),
            IconButton(
                tooltip: 'New folder',
                icon: const Icon(Icons.create_new_folder_outlined),
                onPressed: _loading || busy ? null : _newFolder),
            IconButton(
                tooltip: 'Refresh',
                icon: const Icon(Icons.refresh),
                onPressed: _loading || busy ? null : () => _load(_path)),
          ],
          bottom: busy
              ? PreferredSize(
                  preferredSize: const Size.fromHeight(4),
                  child: LinearProgressIndicator(value: _progress))
              : null,
        ),
        floatingActionButton: _sftp == null || busy
            ? null
            : FloatingActionButton.extended(
                onPressed: _upload,
                icon: const Icon(Icons.upload_file),
                label: const Text('Upload')),
        body: Column(children: [
          if (busy)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
              child: Row(children: [
                Expanded(child: Text(_busyLabel!, maxLines: 2, overflow: TextOverflow.ellipsis)),
                TextButton(onPressed: () => setState(() => _cancel = true), child: const Text('CANCEL')),
              ]),
            ),
          Expanded(child: _body()),
        ]),
      ),
    );
  }

  Widget _body() {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_error != null) {
      return Center(
          child: Padding(padding: const EdgeInsets.all(24), child: Text(_error!)));
    }
    if (_items.isEmpty) return const Center(child: Text('Empty folder'));
    final items = _visible;
    if (items.isEmpty) return const Center(child: Text('Nothing matches your search'));
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 88),
      itemCount: items.length,
      itemBuilder: (context, i) {
        final it = items[i];
        final dir = it.attr.isDirectory;
        return ListTile(
          leading: Icon(dir ? Icons.folder : Icons.insert_drive_file_outlined),
          title: Text(it.filename, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(dir
              ? _fmtDate(it.attr.modifyTime)
              : '${_fmtSize(it.attr.size)}   ${_fmtDate(it.attr.modifyTime)}'),
          onTap: dir
              ? () => _load(_join(_path, it.filename))
              : () => _download(it),
          trailing: PopupMenuButton<String>(
            onSelected: (v) {
              switch (v) {
                case 'download':
                  _download(it);
                case 'preview':
                  _preview(it);
                case 'edit':
                  _edit(it);
                case 'chmod':
                  _chmod(it);
                case 'rename':
                  _rename(it);
                case 'copy':
                  _copyTo(it);
                case 'move':
                  _moveTo(it);
                case 'delete':
                  _delete(it);
              }
            },
            itemBuilder: (_) => [
              if (!dir) const PopupMenuItem(value: 'preview', child: Text('Open / preview')),
              if (!dir) const PopupMenuItem(value: 'download', child: Text('Download')),
              if (!dir) const PopupMenuItem(value: 'edit', child: Text('Edit (Pro)')),
              const PopupMenuItem(value: 'chmod', child: Text('Permissions (Pro)')),
              const PopupMenuItem(value: 'rename', child: Text('Rename')),
              const PopupMenuItem(value: 'copy', child: Text('Copy to...')),
              const PopupMenuItem(value: 'move', child: Text('Move to...')),
              const PopupMenuItem(value: 'delete', child: Text('Delete')),
            ],
          ),
        );
      },
    );
  }
}


/// Simple full-screen text editor for remote files (Pro).
class _TextEditPage extends StatefulWidget {
  final String name;
  final String text;
  const _TextEditPage({required this.name, required this.text});

  @override
  State<_TextEditPage> createState() => _TextEditPageState();
}

class _TextEditPageState extends State<_TextEditPage> {
  late final _c = TextEditingController(text: widget.text);

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.name),
        actions: [
          TextButton.icon(
            onPressed: () => Navigator.pop(context, _c.text),
            icon: const Icon(Icons.check),
            label: const Text('SAVE'),
          ),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(8),
        child: TextField(
          controller: _c,
          maxLines: null,
          expands: true,
          textAlignVertical: TextAlignVertical.top,
          keyboardType: TextInputType.multiline,
          autocorrect: false,
          enableSuggestions: false,
          style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
          decoration: const InputDecoration(border: OutlineInputBorder()),
        ),
      ),
    );
  }
}
