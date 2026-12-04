import 'package:flutter/material.dart';

/// Tokens visuais do aplicativo Chatbot (Grok OLED Dark + rigor geométrico Apple HIG).
@immutable
class ChatbotColors {
  static const Color background = Color(0xFF000000);
  static const Color surface = Color(0xFF141416);
  static const Color surfaceElevated = Color(0xFF1C1C1E);
  static const Color surfaceHighlight = Color(0xFF26262A);
  static const Color hairline = Color(0x29FFFFFF);
  static const Color label = Color(0xFFFFFFFF);
  static const Color body = Color(0xE0FFFFFF);
  static const Color secondary = Color(0x99FFFFFF);
  static const Color tertiary = Color(0x66FFFFFF);
  static const Color pillWhite = Color(0xFFFFFFFF);
  static const Color pillInk = Color(0xFF000000);
  static const Color userBubble = Color(0xFF232327);
  static const Color thinkingAccent = Color(0xFF64D2FF);
  static const Color activeGreen = Color(0xFF30D158);
  static const Color danger = Color(0xFFFF453A);
}

class ChatbotType {
  static const TextStyle display = TextStyle(
    fontFamily: 'InterDisplay',
    fontSize: 22,
    fontWeight: FontWeight.w700,
    letterSpacing: -0.4,
    color: ChatbotColors.label,
  );

  static const TextStyle title = TextStyle(
    fontFamily: 'InterDisplay',
    fontSize: 17,
    fontWeight: FontWeight.w600,
    letterSpacing: -0.25,
    color: ChatbotColors.label,
  );

  static const TextStyle body = TextStyle(
    fontFamily: 'Inter',
    fontSize: 16,
    height: 1.45,
    fontWeight: FontWeight.w400,
    color: ChatbotColors.body,
  );

  static const TextStyle subhead = TextStyle(
    fontFamily: 'Inter',
    fontSize: 14,
    height: 1.35,
    fontWeight: FontWeight.w500,
    color: ChatbotColors.label,
  );

  static const TextStyle caption = TextStyle(
    fontFamily: 'Inter',
    fontSize: 12.5,
    height: 1.3,
    fontWeight: FontWeight.w400,
    color: ChatbotColors.secondary,
  );
}

const double kMinTouchTarget = 44.0;
