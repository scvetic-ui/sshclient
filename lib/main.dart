import 'dart:io' show Platform;
import 'package:flutter/material.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';

import 'app_state.dart';
import 'extras2.dart';
import 'lock.dart';
import 'pro.dart';
import 'prompter.dart';
import 'screens/home_screen.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!Platform.isIOS) FlutterForegroundTask.initCommunicationPort();
  background.init();
  await store.load();
  pro.init();
  doneNotifier.init();
  runApp(const KonzolaApp());
}

class KonzolaApp extends StatelessWidget {
  const KonzolaApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: appName,
      navigatorKey: navigatorKey,
      debugShowCheckedModeBanner: false,
      builder: (context, child) => LockGate(child: child ?? const SizedBox.shrink()),
      theme: ThemeData(
        useMaterial3: true,
        colorSchemeSeed: kBrand,
        brightness: Brightness.light,
      ),
      home: const HomeScreen(),
    );
  }
}
