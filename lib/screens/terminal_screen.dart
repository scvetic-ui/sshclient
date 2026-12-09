import 'dart:async';

import 'package:dartssh2/dartssh2.dart' show SSHClient;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import '../app_state.dart';
import '../extras.dart';
import '../models.dart';
import '../pro.dart';
import '../sessions.dart';
import '../store.dart';
import '../terminal_themes.dart';
import 'files_screen.dart';

/// Opens a saved connection (counts it for "Frequently Used").
Future<void> openSession(BuildContext context, Connection c) async {
  if (!await canOpenConnection(context, c)) return;
  if (!context.mounted) return;
  if (sessions.sessions.where((x) => !x.finished).length >= freeTabLimit &&
      !await requirePro(context, 'More than $freeTabLimit tabs')) {
    return;
  }
  if (!context.mounted) return;
  store.recordUse(c);
  openExisting(context, sessions.open(c));
}

void openExisting(BuildContext context, ActiveSession s) => Navigator.push(
    context, MaterialPageRoute(builder: (_) => TerminalScreen(session: s)));

class TerminalScreen extends StatefulWidget {
  final ActiveSession session;
  const TerminalScreen({super.key, required this.session});

  @override
  State<TerminalScreen> createState() => _TerminalScreenState();
}

class _TerminalScreenState extends State<TerminalScreen> {
  final _focus = FocusNode();
  // The session being shown; the tab strip can switch it.
  late ActiveSession _s = widget.session;
  ActiveSession get session => _s;

  // Pinch-to-zoom: tracks raw pointers, so it does not fight text selection/scrolling.
  final Map<int, Offset> _pointers = {};
  double _pinchStartDist = 0;
  double _pinchStartFont = 0;

  double _pinchDist() {
    final p = _pointers.values.toList();
    return (p[0] - p[1]).distance;
  }

  void _pointerDown(PointerDownEvent e) {
    _pointers[e.pointer] = e.position;
    if (_pointers.length == 2) {
      _pinchStartDist = _pinchDist();
      _pinchStartFont = session.fontSize;
    }
  }

  void _pointerMove(PointerMoveEvent e) {
    if (!_pointers.containsKey(e.pointer)) return;
    _pointers[e.pointer] = e.position;
    if (_pointers.length == 2 && _pinchStartDist > 0) {
      final snapped = ((_pinchStartFont * _pinchDist() / _pinchStartDist) * 2).round() / 2;
      if (snapped != session.fontSize) session.setFontSize(snapped);
    }
  }

  void _pointerUp(PointerEvent e) {
    final wasPinch = _pointers.length >= 2;
    _pointers.remove(e.pointer);
    if (wasPinch && _pointers.length < 2) {
      // remember the size for next time
      if (session.conn.fontSize != null) {
        session.conn.fontSize = session.fontSize;
        store.saveConnection(session.conn);
      } else {
        store.fontSize = session.fontSize;
        store.saveSettings();
      }
    }
  }

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_hwKey);
  }

  static const _digits = [
    LogicalKeyboardKey.digit1,
    LogicalKeyboardKey.digit2,
    LogicalKeyboardKey.digit3,
    LogicalKeyboardKey.digit4,
    LogicalKeyboardKey.digit5,
    LogicalKeyboardKey.digit6,
    LogicalKeyboardKey.digit7,
    LogicalKeyboardKey.digit8,
    LogicalKeyboardKey.digit9,
  ];

  /// Hardware keyboard: Ctrl+Shift+C/V copy/paste, +T new tab, +W close tab,
  /// +F search, Ctrl+PageUp/PageDown or Alt+1..9 to switch tabs.
  bool _hwKey(KeyEvent e) {
    if (e is! KeyDownEvent || !mounted) return false;
    if (ModalRoute.of(context)?.isCurrent != true) return false;
    final k = HardwareKeyboard.instance;
    final key = e.logicalKey;
    final list = sessions.sessions;
    if (k.isControlPressed && k.isShiftPressed) {
      if (key == LogicalKeyboardKey.keyC) {
        _copy();
        return true;
      }
      if (key == LogicalKeyboardKey.keyV) {
        _paste();
        return true;
      }
      if (key == LogicalKeyboardKey.keyT) {
        _newTab();
        return true;
      }
      if (key == LogicalKeyboardKey.keyW) {
        _closeTab(session);
        return true;
      }
      if (key == LogicalKeyboardKey.keyF) {
        searchScrollback(context, session);
        return true;
      }
    }
    if (k.isControlPressed &&
        (key == LogicalKeyboardKey.pageUp || key == LogicalKeyboardKey.pageDown) &&
        list.length > 1) {
      final i = list.indexOf(session);
      final step = key == LogicalKeyboardKey.pageDown ? 1 : -1;
      _switchTo(list[(i + step + list.length) % list.length]);
      return true;
    }
    if (k.isAltPressed && !k.isControlPressed) {
      final i = _digits.indexOf(key);
      if (i >= 0 && i < list.length) {
        _switchTo(list[i]);
        return true;
      }
    }
    return false;
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_hwKey);
    _focus.dispose();
    super.dispose();
  }

  void _msg(String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  void _copy() {
    final sel = session.controller.selection;
    if (sel == null) {
      _msg('Long-press text to select it first');
      return;
    }
    Clipboard.setData(ClipboardData(text: session.terminal.buffer.getText(sel)));
    session.controller.clearSelection();
    _msg('Copied');
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text != null && text.isNotEmpty) session.terminal.paste(text);
  }

  Future<void> _snippets() async {
    if (store.snippets.isEmpty) {
      _msg('No snippets yet — add them in Manage Connections → Snippets');
      return;
    }
    final cmd = await showModalBottomSheet<String>(
      context: context,
      builder: (c) => SafeArea(
        child: ListView(shrinkWrap: true, children: [
          for (final s in store.snippets)
            ListTile(
              leading: const Icon(Icons.play_arrow),
              title: Text(s.name.isEmpty ? s.command : s.name),
              subtitle: Text(s.command, maxLines: 1, overflow: TextOverflow.ellipsis),
              onTap: () => Navigator.pop(c, s.command),
            ),
        ]),
      ),
    );
    if (cmd != null) session.runCommand(cmd);
  }

  void _reconnect() {
    final old = session;
    final fresh = sessions.open(old.conn);
    sessions.close(old);
    setState(() => _s = fresh);
  }

  void _switchTo(ActiveSession s) => setState(() => _s = s);

  void _closeTab(ActiveSession s) {
    final list = sessions.sessions;
    final i = list.indexOf(s);
    sessions.close(s);
    if (s != session) return;
    if (list.isEmpty) {
      Navigator.pop(context);
    } else {
      setState(() => _s = list[i.clamp(0, list.length - 1)]);
    }
  }

  Future<void> _newTab() async {
    if (store.connections.isEmpty) {
      _msg('No saved connections yet');
      return;
    }
    final picked = await showModalBottomSheet<Connection>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(shrinkWrap: true, children: [
          const ListTile(
              title: Text('Open in a new tab', style: TextStyle(fontWeight: FontWeight.bold))),
          for (final conn in store.connections)
            ListTile(
              leading: Icon(conn.type == ConnType.local ? Icons.phone_android : Icons.terminal),
              title: Text(conn.label),
              subtitle: Text(connTypeLabel(conn.type)),
              onTap: () => Navigator.pop(ctx, conn),
            ),
        ]),
      ),
    );
    if (picked == null || !mounted) return;
    if (!await canOpenConnection(context, picked)) return;
    if (!mounted) return;
    if (sessions.sessions.where((x) => !x.finished).length >= freeTabLimit &&
        !await requirePro(context, 'More than $freeTabLimit tabs')) {
      return;
    }
    if (!mounted) return;
    store.recordUse(picked);
    setState(() => _s = sessions.open(picked));
  }

  Future<void> _quickForward(SSHClient? client) async {
    final text = await prompter
        .ask(r'Local forward  (port:host:port, e.g. 8080:localhost:80)');
    if (text == null || text.trim().isEmpty) return;
    final p = text.trim().split(':');
    int? bind;
    int? target;
    var host = 'localhost';
    if (p.length == 2) {
      bind = int.tryParse(p[0]);
      target = int.tryParse(p[1]);
    } else if (p.length == 3) {
      bind = int.tryParse(p[0]);
      host = p[1];
      target = int.tryParse(p[2]);
    }
    if (bind == null || target == null || host.isEmpty) {
      _msg('Use the form port:host:port');
      return;
    }
    final f = PortForward(
        id: newId(),
        connectionId: session.conn.id,
        bindPort: bind,
        targetHost: host,
        targetPort: target);
    await store.saveForward(f);
    try {
      await forwards.start(f, shared: client);
      _msg('Forwarding 127.0.0.1:$bind → $host:$target');
    } catch (e) {
      _msg('Failed: $e');
    }
  }

  Future<void> _forwardsSheet() async {
    final client = session.sshClient;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: ListenableBuilder(
          listenable: Listenable.merge([store, forwards]),
          builder: (ctx, _) {
            final mine =
                store.portForwards.where((f) => f.connectionId == session.conn.id).toList();
            return ListView(shrinkWrap: true, children: [
              const ListTile(
                  title: Text('Port forwards', style: TextStyle(fontWeight: FontWeight.bold))),
              if (mine.isEmpty)
                const ListTile(subtitle: Text('None for this connection yet.')),
              for (final f in mine)
                SwitchListTile(
                  secondary:
                      Icon(f.type == ForwardType.local ? Icons.call_received : Icons.call_made),
                  title: Text(f.name.isEmpty ? f.summary : f.name),
                  subtitle: Text(f.summary),
                  value: forwards.isRunning(f.id),
                  onChanged: (on) async {
                    try {
                      if (on) {
                        await forwards.start(f, shared: client);
                      } else {
                        await forwards.stop(f.id);
                      }
                    } catch (e) {
                      _msg('Failed: $e');
                    }
                  },
                ),
              ListTile(
                leading: const Icon(Icons.add),
                title: const Text('Quick local forward…'),
                subtitle: const Text('Opens a port on the phone, e.g. 8080:localhost:80'),
                onTap: () {
                  Navigator.pop(ctx);
                  _quickForward(client);
                },
              ),
            ]);
          },
        ),
      ),
    );
  }

  void _onMenu(String v) {
    switch (v) {
      case 'snippets':
        _snippets();
      case 'files':
        openFiles(context, session);
      case 'forwards':
        _forwardsSheet();
      case 'paste':
        _paste();
      case 'copy':
        _copy();
      case 'search':
        searchScrollback(context, session);
      case 'savelog':
        saveScrollbackLog(context, session);
      case 'status':
        serverStatus(context, session);
      case 'bigger':
        session.setFontSize(session.fontSize + 0.5);
      case 'smaller':
        session.setFontSize(session.fontSize - 0.5);
      case 'reconnect':
        _reconnect();
      case 'close':
        sessions.close(session);
        Navigator.pop(context);
    }
  }

  /// One chip per open session; tap to switch, X (or long-press) to close.
  Widget _tabStrip() {
    const bar = Color(0xFF173A45);
    const text = Color(0xFFF1EBD5);
    return Container(
      height: 38,
      color: bar,
      child: Row(children: [
        Expanded(
          child: ListView(
            scrollDirection: Axis.horizontal,
            children: [
              for (final s in sessions.sessions)
                GestureDetector(
                  onTap: () => _switchTo(s),
                  onLongPress: () => _closeTab(s),
                  child: Container(
                    margin: const EdgeInsets.fromLTRB(4, 4, 0, 4),
                    padding: const EdgeInsets.only(left: 10),
                    decoration: BoxDecoration(
                      color: s == session ? const Color(0xFF3F8EA3) : const Color(0xFF1F4552),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Row(children: [
                      Icon(Icons.circle,
                          size: 9,
                          color: s.finished
                              ? Colors.redAccent
                              : (s.connected ? Colors.greenAccent : Colors.amber)),
                      const SizedBox(width: 6),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 120),
                        child: Text(s.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: text, fontSize: 13)),
                      ),
                      InkWell(
                        onTap: () => _closeTab(s),
                        child: const Padding(
                          padding: EdgeInsets.all(7),
                          child: Icon(Icons.close, size: 14, color: Color(0xFFB8C4C8)),
                        ),
                      ),
                    ]),
                  ),
                ),
            ],
          ),
        ),
        IconButton(
          tooltip: 'New tab',
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.add, color: text),
          onPressed: _newTab,
        ),
        IconButton(
          tooltip: 'Back to menu',
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.home_outlined, color: text),
          onPressed: () => Navigator.pop(context),
        ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = themeByName(session.themeName);
    final darkBg = theme.background.computeLuminance() < 0.5;
    return ListenableBuilder(
      listenable: Listenable.merge([session, sessions]),
      builder: (context, _) => AnnotatedRegion<SystemUiOverlayStyle>(
        value: (darkBg ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark)
            .copyWith(statusBarColor: theme.background),
        child: Scaffold(
          backgroundColor: theme.background,
          body: SafeArea(
            child: Column(
              children: [
                _tabStrip(),
                if (session.finished)
                  MaterialBanner(
                    content: const Text('Session ended'),
                    actions: [
                      TextButton(onPressed: () => Navigator.pop(context), child: const Text('CLOSE')),
                      TextButton(onPressed: _reconnect, child: const Text('RECONNECT')),
                    ],
                  ),
                Expanded(
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: Listener(
                          onPointerDown: _pointerDown,
                          onPointerMove: _pointerMove,
                          onPointerUp: _pointerUp,
                          onPointerCancel: _pointerUp,
                          child: ClipRect(
                            child: TerminalView(
                              session.terminal,
                              key: ValueKey(session.id),
                              controller: session.controller,
                              focusNode: _focus,
                              autofocus: true,
                              backgroundOpacity: 1,
                              theme: theme,
                              textStyle: TerminalStyle(fontSize: session.fontSize),
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        top: 0,
                        right: 0,
                        child: Opacity(
                          opacity: 0.6,
                          child: PopupMenuButton<String>(
                            icon: Icon(Icons.more_vert, color: theme.foreground),
                            onSelected: _onMenu,
                            itemBuilder: (_) => [
                              const PopupMenuItem(value: 'snippets', child: Text('Snippets')),
                              if (session.conn.type == ConnType.ssh)
                                const PopupMenuItem(value: 'files', child: Text('Files (SFTP)')),
                              if (session.conn.type == ConnType.ssh)
                                const PopupMenuItem(value: 'forwards', child: Text('Port forwards')),
                              const PopupMenuItem(value: 'paste', child: Text('Paste')),
                              const PopupMenuItem(value: 'copy', child: Text('Copy selection')),
              const PopupMenuItem(value: 'search', child: Text('Search scrollback')),
              const PopupMenuItem(value: 'savelog', child: Text('Save session log')),
              if (session.conn.type == ConnType.ssh)
                const PopupMenuItem(value: 'status', child: Text('Server status')),
                              const PopupMenuItem(value: 'bigger', child: Text('Larger font')),
                              const PopupMenuItem(value: 'smaller', child: Text('Smaller font')),
                              if (session.finished)
                                const PopupMenuItem(value: 'reconnect', child: Text('Reconnect')),
                              const PopupMenuItem(value: 'close', child: Text('Disconnect')),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                _ExtraKeys(session: session, focus: _focus),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Two-row special key bar above the keyboard:
///   ESC  /  |  -  HOME  ↑  END  PGUP  FN
///   TAB CTRL ALT   ←   ↓   →  PGDN  ⌨
class _ExtraKeys extends StatefulWidget {
  final ActiveSession session;
  final FocusNode focus;
  const _ExtraKeys({required this.session, required this.focus});

  @override
  State<_ExtraKeys> createState() => _ExtraKeysState();
}

class _ExtraKeysState extends State<_ExtraKeys> {
  static const _barColor = Color(0xFF1F4552);
  static const _pressedColor = Color(0xFF2E6273);
  static const _activeColor = Color(0xFF3F8EA3);
  static const _textColor = Color(0xFFF1EBD5);

  Timer? _repeat;

  ActiveSession get s => widget.session;

  @override
  void dispose() {
    _repeat?.cancel();
    super.dispose();
  }

  void _toggleKeyboard() {
    final visible = MediaQuery.of(context).viewInsets.bottom > 0;
    if (visible) {
      SystemChannels.textInput.invokeMethod('TextInput.hide');
    } else {
      widget.focus.requestFocus();
      SystemChannels.textInput.invokeMethod('TextInput.show');
    }
  }

  Widget _cell({
    required int flex,
    String? label,
    IconData? icon,
    required VoidCallback onTap,
    bool active = false,
    bool repeat = false,
  }) {
    final content = SizedBox(
      height: 46,
      child: Center(
        child: icon != null
            ? Icon(icon, color: const Color(0xFFB8C4C8), size: 30)
            : Text(label!,
                textAlign: TextAlign.center,
                maxLines: 2,
                softWrap: true,
                overflow: TextOverflow.clip,
                textScaler: TextScaler.noScaling,
                style: const TextStyle(
                    color: _textColor, fontSize: 19, height: 1.05, fontWeight: FontWeight.w500)),
      ),
    );

    Widget key = Material(
      color: active ? _activeColor : _barColor,
      child: InkWell(
        canRequestFocus: false,
        highlightColor: _pressedColor,
        splashColor: _pressedColor,
        onTap: () {
          HapticFeedback.selectionClick();
          onTap();
        },
        child: content,
      ),
    );

    if (repeat) {
      key = GestureDetector(
        onLongPressStart: (_) {
          _repeat?.cancel();
          _repeat = Timer.periodic(const Duration(milliseconds: 70), (_) => onTap());
        },
        onLongPressEnd: (_) => _repeat?.cancel(),
        onLongPressCancel: () => _repeat?.cancel(),
        child: key,
      );
    }
    return Expanded(
      flex: flex,
      child: Padding(padding: const EdgeInsets.all(0.5), child: key),
    );
  }

  void _customKey(String t) {
    final u = t.toUpperCase();
    if (u == 'ESC') {
      s.sendKey(TerminalKey.escape);
    } else if (u == 'TAB') {
      s.sendKey(TerminalKey.tab);
    } else if (u == 'ENTER') {
      s.sendText('\r');
    } else if (t.length == 2 && t.startsWith('^') && u.codeUnitAt(1) >= 64 && u.codeUnitAt(1) <= 95) {
      s.sendText(String.fromCharCode(u.codeUnitAt(1) - 64));
    } else {
      s.sendText(t);
    }
  }

  /// The user's own keys (Settings → Custom key row), scrolls sideways.
  Widget _customRow() {
    final keys = store.customKeys.trim().split(RegExp(r'\s+'));
    return SizedBox(
      height: 46,
      child: ListView(
        scrollDirection: Axis.horizontal,
        children: [
          for (final k in keys)
            SizedBox(
              width: 64,
              child: Padding(
                padding: const EdgeInsets.all(0.5),
                child: Material(
                  color: _barColor,
                  child: InkWell(
                    canRequestFocus: false,
                    highlightColor: _pressedColor,
                    splashColor: _pressedColor,
                    onTap: () {
                      HapticFeedback.selectionClick();
                      _customKey(k);
                    },
                    child: Center(
                      child: Text(k,
                          textScaler: TextScaler.noScaling,
                          style: const TextStyle(
                              color: _textColor, fontSize: 19, fontWeight: FontWeight.w500)),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Flex units: row 1 has 9 keys of 3 units; the first 3 keys of row 2
    // are 4 units wide so both rows line up from HOME/← onwards.
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) => Container(
      color: const Color(0xFF173A45),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (store.customKeys.trim().isNotEmpty) _customRow(),
          Row(children: [
            _cell(flex: 3, label: 'ESC', onTap: () => s.sendKey(TerminalKey.escape)),
            _cell(flex: 3, label: '/', onTap: () => s.sendText('/')),
            _cell(flex: 3, label: '|', onTap: () => s.sendText('|')),
            _cell(flex: 3, label: '-', onTap: () => s.sendText('-')),
            _cell(flex: 3, label: 'HOME', onTap: () => s.sendKey(TerminalKey.home)),
            _cell(flex: 3, label: '↑', repeat: true, onTap: () => s.sendKey(TerminalKey.arrowUp)),
            _cell(flex: 3, label: 'END', onTap: () => s.sendKey(TerminalKey.end)),
            _cell(flex: 3, label: 'PGUP', onTap: () => s.sendKey(TerminalKey.pageUp)),
            _cell(flex: 3, label: 'FN', active: s.fn, onTap: s.toggleFn),
          ]),
          Row(children: [
            _cell(flex: 4, label: 'TAB', onTap: () => s.sendKey(TerminalKey.tab)),
            _cell(flex: 4, label: 'CTRL', active: s.ctrl, onTap: s.toggleCtrl),
            _cell(flex: 4, label: 'ALT', active: s.alt, onTap: s.toggleAlt),
            _cell(flex: 3, label: '←', repeat: true, onTap: () => s.sendKey(TerminalKey.arrowLeft)),
            _cell(flex: 3, label: '↓', repeat: true, onTap: () => s.sendKey(TerminalKey.arrowDown)),
            _cell(flex: 3, label: '→', repeat: true, onTap: () => s.sendKey(TerminalKey.arrowRight)),
            _cell(flex: 3, label: 'PGDN', onTap: () => s.sendKey(TerminalKey.pageDown)),
            _cell(flex: 3, icon: Icons.keyboard, onTap: _toggleKeyboard),
          ]),
        ],
      ),
    ),
    );
  }
}
