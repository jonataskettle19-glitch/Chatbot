import 'package:flutter/material.dart';

/// Tokens visuais do aplicativo Chatbot — Apple HIG Dark Mode + Liquid Glass contido.
/// Hierarquia OLED pura (#000000) com superfícies elevadas semânticas (iOS UIKit/SwiftUI),
/// separadores de 0.5 pt e brilho especular sutil apenas na camada de controles.
@immutable
class ChatbotColors {
  static const Color background = Color(0xFF000000);
  static const Color surface = Color(0xFF141416);
  static const Color surfaceElevated = Color(0xFF1C1C1E); // secondarySystemGroupedBackground
  static const Color surfaceTertiary = Color(0xFF2C2C2E); // tertiarySystemBackground
  static const Color surfaceHighlight = Color(0xFF3A3A3C); // quaternarySystemFill elevated
  static const Color glassFill = Color(0xCC1C1C1E); // Liquid Glass dark chrome (80%)
  static const Color glassComposer = Color(0xFF1C1C1E); // Apple HIG secondarySystemGroupedBackground
  static const Color hairline = Color(0x1FFFFFFF); // ~0.12 alpha (iOS dark separator)
  static const Color specular = Color(0x24FFFFFF); // ~0.14 alpha (borda sutil Apple HIG)
  static const Color label = Color(0xFFFFFFFF);
  static const Color body = Color(0xEBFFFFFF); // 92% contraste confortável em OLED
  static const Color secondary = Color(0x99FFFFFF); // 60% (secondaryLabel)
  static const Color tertiary = Color(0x5CFFFFFF); // 36% (tertiaryLabel)
  static const Color pillWhite = Color(0xFFFFFFFF);
  static const Color pillInk = Color(0xFF000000);
  static const Color userBubble = Color(0xFF2C2C2E);
  static const Color systemBlue = Color(0xFF0A84FF); // iOS dark systemBlue
  static const Color thinkingAccent = Color(0xFF64D2FF); // iOS dark systemCyan
  static const Color activeGreen = Color(0xFF30D158); // iOS dark systemGreen
  static const Color warningAmber = Color(0xFFFF9F0A); // iOS dark systemOrange
  static const Color danger = Color(0xFFFF453A); // iOS dark systemRed
  static const Color codeSurface = Color(0xFF111113);
}

/// Escala tipográfica alinhada à Apple HIG (Dynamic Type, tracking óptico negativo em Display/Text
/// e tamanho mínimo legível >= 11 pt).
class ChatbotType {
  static const TextStyle largeTitle = TextStyle(
    fontFamily: 'InterDisplay',
    fontSize: 27,
    height: 1.18,
    fontWeight: FontWeight.w600,
    letterSpacing: -0.6,
    color: ChatbotColors.label,
  );

  static const TextStyle display = TextStyle(
    fontFamily: 'InterDisplay',
    fontSize: 21,
    height: 1.22,
    fontWeight: FontWeight.w600,
    letterSpacing: -0.42,
    color: ChatbotColors.label,
  );

  static const TextStyle title = TextStyle(
    fontFamily: 'InterDisplay',
    fontSize: 17,
    height: 1.28,
    fontWeight: FontWeight.w600,
    letterSpacing: -0.32,
    color: ChatbotColors.label,
  );

  static const TextStyle body = TextStyle(
    fontFamily: 'Inter',
    fontSize: 16.5,
    height: 1.48,
    fontWeight: FontWeight.w400,
    letterSpacing: -0.22,
    color: ChatbotColors.body,
  );

  static const TextStyle subhead = TextStyle(
    fontFamily: 'Inter',
    fontSize: 14.5,
    height: 1.35,
    fontWeight: FontWeight.w500,
    letterSpacing: -0.14,
    color: ChatbotColors.label,
  );

  static const TextStyle footnote = TextStyle(
    fontFamily: 'Inter',
    fontSize: 13,
    height: 1.32,
    fontWeight: FontWeight.w400,
    letterSpacing: -0.06,
    color: ChatbotColors.secondary,
  );

  static const TextStyle caption = TextStyle(
    fontFamily: 'Inter',
    fontSize: 12,
    height: 1.3,
    fontWeight: FontWeight.w400,
    letterSpacing: 0.0,
    color: ChatbotColors.secondary,
  );

  static const TextStyle sectionHeader = TextStyle(
    fontFamily: 'Inter',
    fontSize: 11.5,
    height: 1.2,
    fontWeight: FontWeight.w600,
    letterSpacing: 0.55,
    color: ChatbotColors.secondary,
  );

  static const TextStyle mono = TextStyle(
    fontFamily: 'monospace',
    fontSize: 13.5,
    height: 1.48,
    fontWeight: FontWeight.w400,
    color: ChatbotColors.body,
  );
}

/// Curvatura contínua simétrica Apple HIG (sem distorção de canto em containers compactos).
ShapeBorder higSquircle(double radius, {BorderSide side = BorderSide.none}) {
  return RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(radius),
    side: side,
  );
}

/// Área mínima de toque obrigatória pela Apple HIG (iOS/iPadOS): 44×44 pt.
const double kMinTouchTarget = 44.0;

/// Grabber padrão da Apple HIG para sheets arrastáveis (36×5 pt).
class HigSheetGrabber extends StatelessWidget {
  const HigSheetGrabber({super.key});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Container(
        width: 36,
        height: 5,
        margin: const EdgeInsets.only(top: 8, bottom: 10),
        decoration: BoxDecoration(
          color: ChatbotColors.tertiary,
          borderRadius: BorderRadius.circular(2.5),
        ),
      ),
    );
  }
}
