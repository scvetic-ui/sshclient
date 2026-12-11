import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:xterm/xterm.dart';

import 'app_state.dart';
import 'backends.dart';
import 'models.dart';
import 'pro.dart';
import 'store.dart';

/// One open terminal. Stays alive when you leave the terminal screen,
/// so you can switch between several sessions (like JuiceSSH).
class ActiveSession extends ChangeNotifier {
  final String id = newId();
  final Connection conn;
  Backend backend;
  bool userClosed = false;
  DateTime? cmdStart; // when the last Enter was pressed
  DateTime lastOut = DateTime.now(); // last time the terminal changed
  final Terminal terminal = Terminal(maxLines: 10000);
  final TerminalController controller = TerminalController();

  bool connected = false;
  bool finished = false;
  bool ctrl = false;
  bool alt = false;
  bool fn = false;
  late double fontSize = conn.fontSize ?? store.fontSize;

  ActiveSession(this.conn, this.backend) {
    terminal.onOutput = handleInput;
    terminal.addListener(() => lastOut = DateTime.now());
    terminal.onResize = (w, h, pw, ph) => backend.resize(w, h);
  }

  String get title => conn.label;

  /// Colour scheme: the connection's own, or the global one.
  String get themeName => conn.themeName ?? store.themeName;

  /// The live SSH connection, or null for Telnet/local sessions or while connecting.
  SSHClient? get sshClient {
    final b = backend;
    return b is SshBackend && connected && !finished ? b.client : null;
  }

  void toggleCtrl() {
    ctrl = !ctrl;
    notifyListeners();
  }

  void toggleFn() {
    fn = !fn;
    notifyListeners();
  }

  void toggleAlt() {
    alt = !alt;
    notifyListeners();
  }

  /// All keyboard input goes through here so the on-screen CTRL/ALT work.
  void handleInput(String data) {
    if (data.contains('\r')) cmdStart = DateTime.now();
    // FN + 1..0 - = gives F1..F12 (like JuiceSSH)
    if (fn && data.length == 1) {
      fn = false;
      notifyListeners();
      final i = '1234567890-='.indexOf(data);
      if (i >= 0) {
        terminal.keyInput(TerminalKey.values.byName('f${i + 1}'));
        return;
      }
    }
    if (ctrl && data.length == 1) {
      final c = data.toUpperCase().codeUnitAt(0);
      if (c >= 64 && c <= 95) {
        data = String.fromCharCode(c - 64);
      } else if (data == ' ') {
        data = '\x00';
      }
      ctrl = false;
      notifyListeners();
    }
    if (alt) {
      data = '\x1b$data';
      alt = false;
      notifyListeners();
    }
    backend.write(data);
  }

  void sendKey(TerminalKey key) {
    final c = ctrl, a = alt;
    ctrl = false;
    alt = false;
    fn = false;
    notifyListeners();
    terminal.keyInput(key, ctrl: c, alt: a);
  }

  void sendText(String text) => handleInput(text);

  void runCommand(String command) => backend.write('$command\r');

  void setFontSize(double size) {
    fontSize = size.clamp(6, 32).toDouble();
    notifyListeners();
  }

  void markChanged() => notifyListeners();
}

class SessionManager extends ChangeNotifier {
  final List<ActiveSession> sessions = [];

  void _syncBackground() {
    final live = sessions.where((s) => !s.finished).toList();
    final text = live.isEmpty ? '' : live.map((s) => s.title).join(', ');
    background.sync(live.length, text);
  }

  Backend _makeBackend(Connection c) => switch (c.type) {
        ConnType.ssh => SshBackend(c, store, prompter),
        ConnType.telnet => TelnetBackend(c),
        ConnType.local => LocalBackend(),
        ConnType.mosh => MoshBackend(c, store, prompter),
      };

  ActiveSession open(Connection c) {
    final s = ActiveSession(c, _makeBackend(c));
    sessions.add(s);
    notifyListeners();
    _syncBackground();
    _run(s);
    return s;
  }

  Future<void> _run(ActiveSession s) async {
    var everConnected = false;
    var attempt = 0;
    while (true) {
      try {
        await s.backend.start(s.terminal);
        s.connected = true;
        everConnected = true;
        attempt = 0;
        _changed(s);
        if (pro.isPro) {
          final mux = switch (s.conn.multiplexer) {
            'tmux' => 'tmux new-session -A -s lemonssh',
            'screen' => 'screen -d -R lemonssh',
            _ => '',
          };
          if (mux.isNotEmpty) s.runCommand(mux);
        }
        final snippet = store.snippet(s.conn.startupSnippetId);
        if (snippet != null) s.runCommand(snippet.command);
        await s.backend.done;
      } catch (e) {
        s.terminal.write('\r\n\x1b[31mError: $e\x1b[0m\r\n');
      }
      s.connected = false;
      final retry = s.conn.autoReconnect &&
          everConnected &&
          !s.userClosed &&
          sessions.contains(s) &&
          attempt < 5;
      if (!retry) break;
      attempt++;
      s.terminal.write(
          '\r\n\x1b[33m[Connection lost - reconnecting ($attempt/5) in 3 s]\x1b[0m\r\n');
      _changed(s);
      await Future<void>.delayed(const Duration(seconds: 3));
      if (s.userClosed || !sessions.contains(s)) break;
      try {
        await s.backend.close();
      } catch (_) {}
      s.backend = _makeBackend(s.conn);
    }
    s.connected = false;
    s.finished = true;
    s.terminal.write('\r\n\x1b[33m[Disconnected]\x1b[0m\r\n');
    _changed(s);
  }

  void _changed(ActiveSession s) {
    s.markChanged();
    notifyListeners();
    _syncBackground();
  }

  Future<void> close(ActiveSession s) async {
    s.userClosed = true;
    sessions.remove(s);
    notifyListeners();
    _syncBackground();
    await s.backend.close();
  }
}
