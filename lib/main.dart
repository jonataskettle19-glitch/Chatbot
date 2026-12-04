import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'screens/chatbot_home_screen.dart';
import 'theme/chatbot_tokens.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
      systemNavigationBarColor: ChatbotColors.background,
      systemNavigationBarIconBrightness: Brightness.light,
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
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: ChatbotColors.background,
        colorScheme: const ColorScheme.dark(
          primary: ChatbotColors.pillWhite,
          onPrimary: ChatbotColors.pillInk,
          surface: ChatbotColors.surface,
          onSurface: ChatbotColors.label,
        ),
        fontFamily: 'Inter',
        useMaterial3: true,
      ),
      home: home ?? const ChatbotHomeScreen(),
    );
  }
}
