import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'src/state/app_state.dart';
import 'src/ui/theme.dart';
import 'src/ui/home_screen.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // 沉浸式系统栏仅移动端有意义；桌面上这些调用无效果，直接跳过。
  final isDesktop = Platform.isWindows || Platform.isMacOS || Platform.isLinux;
  if (!isDesktop) {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarDividerColor: Colors.transparent,
    ));
  }
  runApp(const MostaronApp());
}

class MostaronApp extends StatefulWidget {
  const MostaronApp({super.key});

  @override
  State<MostaronApp> createState() => _MostaronAppState();
}

class _MostaronAppState extends State<MostaronApp> {
  Timer? _clock;

  @override
  void initState() {
    super.initState();
    // "夜间自动切暗色"原来只在别的状态变化触发重建时才判断，
    // 一直开着 App 到 22:00 也不会自动变暗。这里每分钟催一次重建。
    _clock = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _clock?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ChangeNotifierProvider(
      create: (_) => AppState()..init(),
      child: Consumer<AppState>(
        builder: (context, state, _) {
          final accent = state.settings.themeAccent;
          return MaterialApp(
            title: 'mostaron',
            debugShowCheckedModeBanner: false,
            theme: AppTheme.light(accent),
            darkTheme: AppTheme.dark(accent),
            themeMode: _themeMode(state),
            home: const HomeScreen(),
          );
        },
      ),
    );
  }

  ThemeMode _themeMode(state) {
    final s = state.settings;
    // 夜间自动切暗色
    if (s.nightAutoDark && _isNight(s.nightStartHour, s.nightEndHour)) {
      return ThemeMode.dark;
    }
    if (s.themeMode == 'light') return ThemeMode.light;
    if (s.themeMode == 'dark') return ThemeMode.dark;
    return ThemeMode.system;
  }

  bool _isNight(int startHour, int endHour) {
    final h = DateTime.now().hour;
    if (startHour < endHour) return h >= startHour && h < endHour;
    // 跨天（如 22:00 -> 06:00）
    return h >= startHour || h < endHour;
  }
}
