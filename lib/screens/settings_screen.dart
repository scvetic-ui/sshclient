import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import '../app_state.dart';
import '../extras.dart';
import '../extras2.dart';
import '../lock.dart';
import '../pro.dart';
import '../terminal_themes.dart';
import 'tabs.dart' show snack;

Future<void> _export(BuildContext context, bool secrets) async {
  if (secrets) {
    final ok = await prompter.confirm(
      'Include passwords and keys?',
      'The backup will contain your saved passwords and private keys in plain text. '
          'Paste it only somewhere private (e.g. a password manager) and clear the '
          'keyboard clipboard history afterwards.',
      ok: 'Copy',
    );
    if (!ok) return;
  }
  final text = await store.exportJson(secrets: secrets);
  await Clipboard.setData(ClipboardData(text: text));
  if (context.mounted) snack(context, 'Backup copied — paste it into a safe place (Notes, email to yourself…)');
}

Future<void> _import(BuildContext context) async {
  final data = await Clipboard.getData(Clipboard.kTextPlain);
  final text = data?.text?.trim() ?? '';
  if (text.isEmpty) {
    snack(context, 'Clipboard is empty — copy the backup text first');
    return;
  }
  try {
    final r = await store.importJson(text);
    if (context.mounted) snack(context, 'Imported: $r');
  } catch (e) {
    if (context.mounted) snack(context, 'Import failed: $e');
  }
}

Future<void> _editCustomKeys() async {
  final text = await prompter.ask(
      r'Custom key row, keys separated by spaces. Special: ^C ^D ^Z, ESC, TAB, ENTER. '
      r'Example: ~ $ ; & ^C ^D',
      initial: store.customKeys);
  if (text == null) return;
  store.customKeys = text.trim();
  await store.saveSettings();
}

Future<void> _toggleLock(BuildContext context, bool on) async {
  if (on && !await requirePro(context, 'App lock')) return;
  if (!context.mounted) return;
  if (on && !await deviceAuthSupported()) {
    if (context.mounted) {
      snack(context, 'Set up a screen lock or fingerprint in your phone settings first');
    }
    return;
  }
  final ok = await authenticateUser(
      on ? 'Confirm to turn the app lock on' : 'Confirm to turn the app lock off');
  if (!ok) return;
  store.lockEnabled = on;
  await store.saveSettings();
}

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: kBrand,
        foregroundColor: Colors.white,
        title: const Text('Settings'),
      ),
      body: ListenableBuilder(
        listenable: store,
        builder: (context, _) => ListView(
          children: [
            ListTile(
              leading: const Icon(Icons.workspace_premium, color: kBrand),
              title: Text(pro.isPro ? 'LemonSSH Pro - active' : 'Get LemonSSH Pro',
                  style: const TextStyle(fontWeight: FontWeight.bold)),
              subtitle: Text(pro.isPro
                  ? 'Thank you for your support!'
                  : 'One-time purchase: Mosh, jump host, app lock, groups, SFTP edit, unlimited tabs'),
              onTap: () => showProDialog(context),
            ),
            const Divider(),
            const ListTile(title: Text('Font size', style: TextStyle(fontWeight: FontWeight.bold))),
            Row(children: [
              Expanded(
                child: Slider(
                  value: store.fontSize,
                  min: 6,
                  max: 24,
                  divisions: 36,
                  label: store.fontSize.toStringAsFixed(1),
                  onChanged: (v) {
                    store.fontSize = v;
                    store.saveSettings();
                  },
                ),
              ),
              SizedBox(width: 48, child: Text(store.fontSize.toStringAsFixed(1))),
            ]),
            const Divider(),
            const ListTile(
                title: Text('Colour scheme', style: TextStyle(fontWeight: FontWeight.bold))),
            for (final e in terminalThemes.entries)
              ListTile(
                title: Text(e.key),
                leading: _Preview(e.value),
                trailing: store.themeName == e.key ? const Icon(Icons.check, color: kBrand) : null,
                onTap: () async {
                  if (proThemes.contains(e.key) && !await requirePro(context, 'More colour schemes')) return;
                  store.themeName = e.key;
                  store.saveSettings();
                },
              ),
            const Divider(),
            const ListTile(
                title: Text('Extra keys', style: TextStyle(fontWeight: FontWeight.bold))),
            ListTile(
              leading: const Icon(Icons.keyboard),
              title: const Text('Custom key row'),
              subtitle: Text(store.customKeys.trim().isEmpty
                  ? 'Off — tap to add your own keys above the keyboard'
                  : store.customKeys),
              onTap: _editCustomKeys,
            ),
            const Divider(),
            const ListTile(title: Text('Security', style: TextStyle(fontWeight: FontWeight.bold))),
            SwitchListTile(
              secondary: const Icon(Icons.fingerprint),
              title: const Text('Lock app'),
              subtitle: const Text('Ask for fingerprint, face or screen lock when opening the app'),
              value: store.lockEnabled,
              onChanged: (on) => _toggleLock(context, on),
            ),
            SwitchListTile(
              secondary: const Icon(Icons.vpn_key),
              title: const Text('Fingerprint for SSH keys (Pro)'),
              subtitle: const Text('Ask before a private key is used to connect'),
              value: store.keyLock,
              onChanged: (on) => toggleKeyLock(context, on),
            ),
            SwitchListTile(
              secondary: const Icon(Icons.notifications_active),
              title: const Text('Notify when a long command ends'),
              subtitle: const Text('When the app is in the background and a command ran 10+ seconds'),
              value: store.notifyDone,
              onChanged: (on) {
                store.notifyDone = on;
                store.saveSettings();
              },
            ),
            const Divider(),
            const ListTile(title: Text('Backup', style: TextStyle(fontWeight: FontWeight.bold))),
            ListTile(
              leading: const Icon(Icons.upload),
              title: const Text('Export (no passwords)'),
              subtitle: const Text('Connections, snippets, forwards → clipboard'),
              onTap: () => _export(context, false),
            ),
            ListTile(
              leading: const Icon(Icons.upload_file),
              title: const Text('Export with passwords and keys'),
              subtitle: const Text('Plain text — keep it private'),
              onTap: () => _export(context, true),
            ),
            ListTile(
              leading: const Icon(Icons.download),
              title: const Text('Import from clipboard'),
              subtitle: const Text('Copy the backup text first, then tap here'),
              onTap: () => _import(context),
            ),
            ListTile(
              leading: const Icon(Icons.dns),
              title: const Text('Import from another app'),
              subtitle: const Text('Termius, ConnectBot, PuTTY (.reg), CSV, JSON, ~/.ssh/config - from a file or the clipboard'),
              onTap: () => importAny(context),
            ),
            ListTile(
              leading: const Icon(Icons.lock),
              title: const Text('Encrypted backup (with passwords and keys)'),
              subtitle: const Text('Protected with a passphrase you choose'),
              onTap: () => exportEncrypted(context),
            ),
            ListTile(
              leading: const Icon(Icons.lock_open),
              title: const Text('Restore encrypted backup'),
              onTap: () => importEncrypted(context),
            ),
            const Divider(),
            const ListTile(
                title: Text('Sync via your own server (Pro)',
                    style: TextStyle(fontWeight: FontWeight.bold))),
            ListTile(
              leading: const Icon(Icons.cloud_upload),
              title: const Text('Upload to my server'),
              subtitle: const Text(
                  'Connections, snippets, forwards -> ~/.lemonssh-sync.json over SFTP. Passwords and keys are not uploaded.'),
              onTap: () => syncServer(context, push: true),
            ),
            ListTile(
              leading: const Icon(Icons.cloud_download),
              title: const Text('Download from my server'),
              subtitle: const Text('Merges the synced file into this phone'),
              onTap: () => syncServer(context, push: false),
            ),
            ListTile(
              leading: const Icon(Icons.enhanced_encryption),
              title: const Text('Upload encrypted, with passwords and keys'),
              subtitle: const Text('Needs a passphrase; the server only sees encrypted data'),
              onTap: () => syncEncrypted(context, push: true),
            ),
            ListTile(
              leading: const Icon(Icons.no_encryption),
              title: const Text('Download encrypted sync file'),
              onTap: () => syncEncrypted(context, push: false),
            ),
          ],
        ),
      ),
    );
  }
}

class _Preview extends StatelessWidget {
  final TerminalTheme t;
  const _Preview(this.t);

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 64,
      height: 36,
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: t.background,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: Colors.black26),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          for (final c in [t.foreground, t.red, t.green, t.blue, t.yellow])
            Container(width: 7, height: 18, color: c),
        ],
      ),
    );
  }
}
