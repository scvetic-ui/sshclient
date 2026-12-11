import 'dart:io' show Platform;
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:in_app_purchase/in_app_purchase.dart';

import 'app_state.dart';
import 'models.dart';

const proProductId = 'lemonssh_pro';
const freeTabLimit = 3;
final storeName = Platform.isIOS ? 'App Store' : 'Google Play';

/// LemonSSH Pro: a one-time in-app purchase (no subscription).
class ProState extends ChangeNotifier {
  final InAppPurchase _iap = InAppPurchase.instance;
  StreamSubscription<List<PurchaseDetails>>? _sub;

  bool storeAvailable = false;
  ProductDetails? product;
  String? message;
  bool busy = false;

  bool get isPro => store.proCached;

  Future<void> init() async {
    try {
      _sub ??= _iap.purchaseStream.listen(_onPurchases, onError: (e) {
        message = '$e';
        busy = false;
        notifyListeners();
      });
      storeAvailable = await _iap.isAvailable();
      if (!storeAvailable) return;
      final r = await _iap.queryProductDetails({proProductId});
      if (r.productDetails.isNotEmpty) product = r.productDetails.first;
      notifyListeners();
      // Silently pick up an earlier purchase (new phone, reinstall).
      if (!isPro) await _iap.restorePurchases();
    } catch (e) {
      debugPrint('Billing init failed: $e');
    }
  }

  Future<void> _onPurchases(List<PurchaseDetails> list) async {
    for (final p in list) {
      if (p.productID != proProductId) continue;
      switch (p.status) {
        case PurchaseStatus.purchased:
        case PurchaseStatus.restored:
          if (!store.proCached) {
            store.proCached = true;
            await store.saveSettings();
          }
          busy = false;
          message = 'LemonSSH Pro is active. Thank you!';
        case PurchaseStatus.error:
          busy = false;
          message = p.error?.message ?? 'Purchase failed';
        case PurchaseStatus.canceled:
          busy = false;
        case PurchaseStatus.pending:
          busy = true;
          message = 'Payment pending…';
      }
      if (p.pendingCompletePurchase) {
        try {
          await _iap.completePurchase(p);
        } catch (_) {}
      }
    }
    notifyListeners();
  }

  Future<void> buy() async {
    final d = product;
    if (d == null) {
      message = storeAvailable
          ? 'Pro is not available yet. Try again later.'
          : 'The $storeName is not available on this device.';
      notifyListeners();
      return;
    }
    busy = true;
    message = null;
    notifyListeners();
    try {
      await _iap.buyNonConsumable(purchaseParam: PurchaseParam(productDetails: d));
    } catch (e) {
      busy = false;
      message = '$e';
      notifyListeners();
    }
  }

  Future<void> restore() async {
    message = null;
    try {
      await _iap.restorePurchases();
      Future.delayed(const Duration(seconds: 3), () {
        if (!isPro && message == null) {
          message = 'No earlier purchase found for this $storeName account.';
          notifyListeners();
        }
      });
    } catch (e) {
      message = '$e';
      notifyListeners();
    }
  }
}

final pro = ProState();

const proFeatures = <(IconData, String)>[
  (Icons.cell_tower, 'Mosh connections'),
  (Icons.route, 'Jump host / bastion'),
  (Icons.fingerprint, 'App lock with fingerprint'),
  (Icons.folder_special, 'Groups of hosts'),
  (Icons.edit_document, 'SFTP: edit files and change permissions'),
  (Icons.tab, 'More than 3 terminal tabs'),
  (Icons.dynamic_feed, 'Run a command on many servers'),
  (Icons.splitscreen, 'tmux / screen auto-attach'),
  (Icons.cloud_sync, 'Sync connections via your own server'),
  (Icons.vpn_key, 'Fingerprint required to use SSH keys'),
  (Icons.palette, 'More colour schemes'),
];

/// Returns true if Pro is active; otherwise shows the paywall and returns false.
Future<bool> requirePro(BuildContext context, String feature) async {
  if (pro.isPro) return true;
  await showProDialog(context, feature: feature);
  return pro.isPro;
}

/// Whether a saved connection may be opened (Mosh and jump host are Pro).
Future<bool> canOpenConnection(BuildContext context, Connection c) async {
  if (c.type == ConnType.mosh) return requirePro(context, 'Mosh');
  if (c.jumpId != null && c.jumpId!.isNotEmpty) return requirePro(context, 'Jump host');
  return true;
}

Future<void> showProDialog(BuildContext context, {String? feature}) => showDialog(
      context: context,
      builder: (_) => const _ProDialog(),
    );

class _ProDialog extends StatelessWidget {
  const _ProDialog();

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: pro,
      builder: (context, _) {
        if (pro.isPro) {
          return AlertDialog(
            title: const Text('LemonSSH Pro'),
            content: const Text('Pro is active. Thank you for supporting LemonSSH!'),
            actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('OK'))],
          );
        }
        final price = pro.product?.price;
        return AlertDialog(
          title: const Text('LemonSSH Pro'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('One-time purchase, no subscription. Unlocks:'),
                const SizedBox(height: 8),
                for (final f in proFeatures)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Row(children: [
                      Icon(f.$1, size: 20, color: kBrand),
                      const SizedBox(width: 10),
                      Expanded(child: Text(f.$2)),
                    ]),
                  ),
                const SizedBox(height: 8),
                const Text('SSH, Telnet, keys, SFTP, port forwarding, snippets and themes stay free.',
                    style: TextStyle(fontSize: 12)),
                if (pro.message != null) ...[
                  const SizedBox(height: 10),
                  Text(pro.message!, style: const TextStyle(fontWeight: FontWeight.bold)),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: pro.busy ? null : pro.restore, child: const Text('Restore')),
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('Not now')),
            FilledButton(
              onPressed: pro.busy ? null : pro.buy,
              child: Text(price == null ? 'Get Pro' : 'Get Pro  $price'),
            ),
          ],
        );
      },
    );
  }
}
