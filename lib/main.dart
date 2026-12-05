import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'screens/chatbot_home_screen.dart';
import 'theme/chatbot_motion.dart';
import 'theme/chatbot_tokens.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
      statusBarBrightness: Brightness.dark,
      systemNavigationBarColor: ChatbotColors.background,
      systemNavigationBarIconBrightness: Brightness.light,
      systemNavigationBarDividerColor: Colors.transparent,
    ),
  );
  runApp(const ChatbotApp());
}

class ChatbotApp extends StatelessWidget {
  const ChatbotApp({super.key, this.home});

  final Widget? home;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Chatbot',
      debugShowCheckedModeBanner: false,
      scrollBehavior: const ChatbotScrollBehavior(),
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: ChatbotColors.background,
        splashFactory: NoSplash.splashFactory,
        highlightColor: Colors.white.withAlpha(14),
        hoverColor: Colors.white.withAlpha(10),
        dividerColor: ChatbotColors.hairline,
        colorScheme: const ColorScheme.dark(
          primary: ChatbotColors.pillWhite,
          onPrimary: ChatbotColors.pillInk,
          secondary: ChatbotColors.thinkingAccent,
          onSecondary: ChatbotColors.pillInk,
          surface: ChatbotColors.surfaceElevated,
          onSurface: ChatbotColors.label,
          error: ChatbotColors.danger,
        ),
        pageTransitionsTheme: const PageTransitionsTheme(
          builders: <TargetPlatform, PageTransitionsBuilder>{
            TargetPlatform.android: CupertinoPageTransitionsBuilder(),
            TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
            TargetPlatform.macOS: CupertinoPageTransitionsBuilder(),
            TargetPlatform.windows: CupertinoPageTransitionsBuilder(),
            TargetPlatform.linux: CupertinoPageTransitionsBuilder(),
          },
        ),
        fontFamily: 'Inter',
        useMaterial3: true,
      ),
      home: home ?? const ChatbotHomeScreen(),
    );
  }
}
