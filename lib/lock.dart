import 'package:flutter/material.dart';
import 'package:local_auth/local_auth.dart';

import 'app_state.dart';

final _auth = LocalAuthentication();

/// True if the phone has a fingerprint, face or screen lock we can use.
Future<bool> deviceAuthSupported() async {
  try {
    return await _auth.isDeviceSupported();
  } catch (_) {
    return false;
  }
}

/// Asks for fingerprint / face / screen-lock PIN. Returns true on success.
Future<bool> authenticateUser(String reason) async {
  try {
    return await _auth.authenticate(
      localizedReason: reason,
      options: const AuthenticationOptions(stickyAuth: true),
    );
  } catch (_) {
    return false;
  }
}

/// Covers the whole app with a lock screen when the lock is enabled:
/// at start, and after the app has been in the background for 30 seconds.
/// Sessions keep running underneath.
class LockGate extends StatefulWidget {
  final Widget child;
  const LockGate({super.key, required this.child});

  @override
  State<LockGate> createState() => _LockGateState();
}

class _LockGateState extends State<LockGate> with WidgetsBindingObserver {
  static const _grace = Duration(seconds: 30);

  late bool _locked = store.lockEnabled;
  bool _asking = false;
  DateTime? _leftAt;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (_locked) WidgetsBinding.instance.addPostFrameCallback((_) => _unlock());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      if (!_asking) _leftAt ??= DateTime.now();
    } else if (state == AppLifecycleState.resumed) {
      final left = _leftAt;
      _leftAt = null;
      if (_asking || left == null || !store.lockEnabled) return;
      if (DateTime.now().difference(left) >= _grace) {
        setState(() => _locked = true);
        _unlock();
      }
    }
  }

  Future<void> _unlock() async {
    if (_asking) return;
    _asking = true;
    final ok = await authenticateUser('Unlock $appName');
    _asking = false;
    _leftAt = null;
    if (ok && mounted) setState(() => _locked = false);
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        widget.child,
        if (_locked && store.lockEnabled)
          Positioned.fill(
            child: Material(
              color: kBrand,
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.lock_outline, size: 72, color: Colors.white),
                    const SizedBox(height: 16),
                    const Text(appName,
                        style: TextStyle(
                            fontSize: 28, fontWeight: FontWeight.bold, color: Colors.white)),
                    const SizedBox(height: 24),
                    FilledButton.icon(
                      style: FilledButton.styleFrom(
                          backgroundColor: Colors.white, foregroundColor: kBrand),
                      onPressed: _unlock,
                      icon: const Icon(Icons.fingerprint),
                      label: const Padding(
                          padding: EdgeInsets.symmetric(vertical: 10), child: Text('Unlock')),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}
