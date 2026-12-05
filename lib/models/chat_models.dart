import 'dart:convert';
import 'dart:typed_data';

import 'package:shared_preferences/shared_preferences.dart';

const String kDefaultChatbotUrl = String.fromEnvironment(
  'CHATBOT_SERVER_URL',
  defaultValue: 'https://chatbot-008g.onrender.com',
);

enum ChatMode { fast, thinking }

class ChatAttachment {
  const ChatAttachment({
    this.imageBytes,
    this.imageMime = 'image/jpeg',
    this.fileName,
    this.fileText,
  });

  final Uint8List? imageBytes;
  final String imageMime;
  final String? fileName;
  final String? fileText;

  bool get isEmpty => imageBytes == null && (fileText == null || fileText!.isEmpty);
}

class ChatMessage {
  ChatMessage({
    required this.id,
    required this.isUser,
    required this.text,
    this.thinking = '',
    this.thinkingMs = 0,
    this.statusText = '',
    this.isStreaming = false,
    this.imageBytes,
    this.fileName,
  });

  final String id;
  final bool isUser;
  String text;
  String thinking;
  int thinkingMs;
  String statusText;
  bool isStreaming;
  final Uint8List? imageBytes;
  final String? fileName;

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'isUser': isUser,
        'text': text,
        'thinking': thinking,
        'thinkingMs': thinkingMs,
        if (fileName != null) 'fileName': fileName,
      };

  factory ChatMessage.fromJson(Map<String, dynamic> j) => ChatMessage(
        id: '${j['id'] ?? ''}',
        isUser: j['isUser'] == true,
        text: '${j['text'] ?? ''}',
        thinking: '${j['thinking'] ?? ''}',
        thinkingMs: (j['thinkingMs'] as num?)?.toInt() ?? 0,
        fileName: j['fileName'] as String?,
      );
}

class ChatConversation {
  ChatConversation({
    required this.id,
    required this.title,
    required this.updatedAt,
    required this.messages,
  });

  final String id;
  String title;
  DateTime updatedAt;
  final List<ChatMessage> messages;

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'title': title,
        'updatedAt': updatedAt.toIso8601String(),
        'messages': messages.map((m) => m.toJson()).toList(),
      };

  factory ChatConversation.fromJson(Map<String, dynamic> j) {
    final List<dynamic> rawMsgs = (j['messages'] as List<dynamic>?) ?? const <dynamic>[];
    return ChatConversation(
      id: '${j['id'] ?? ''}',
      title: '${j['title'] ?? 'Nova conversa'}',
      updatedAt: DateTime.tryParse('${j['updatedAt'] ?? ''}') ?? DateTime.now(),
      messages: rawMsgs.whereType<Map<String, dynamic>>().map(ChatMessage.fromJson).toList(),
    );
  }
}

class ChatbotSettings {
  const ChatbotSettings({
    required this.serverUrl,
    required this.voice,
    required this.mode,
    this.controlToken = '',
    this.kaggleUsername = '',
    this.kaggleKey = '',
    this.kaggleKernelSlug = '',
  });

  static const ChatbotSettings defaults = ChatbotSettings(
    serverUrl: kDefaultChatbotUrl,
    voice: 'fem',
    mode: ChatMode.fast,
  );

  final String serverUrl;
  final String voice; // 'fem' (Clara) ou 'male' (Lucas) — sempre fixa durante a sessão
  final ChatMode mode;
  final String controlToken;
  final String kaggleUsername;
  final String kaggleKey;
  final String kaggleKernelSlug;

  ChatbotSettings copyWith({
    String? serverUrl,
    String? voice,
    ChatMode? mode,
    String? controlToken,
    String? kaggleUsername,
    String? kaggleKey,
    String? kaggleKernelSlug,
  }) =>
      ChatbotSettings(
        serverUrl: serverUrl ?? this.serverUrl,
        voice: voice ?? this.voice,
        mode: mode ?? this.mode,
        controlToken: controlToken ?? this.controlToken,
        kaggleUsername: kaggleUsername ?? this.kaggleUsername,
        kaggleKey: kaggleKey ?? this.kaggleKey,
        kaggleKernelSlug: kaggleKernelSlug ?? this.kaggleKernelSlug,
      );

  static Future<ChatbotSettings> load() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String rawUrl = (prefs.getString('chatbot_server_url') ?? '').trim();
    // Nuvem em primeiro lugar: descarta endpoints legados da Modal ou localhost em celulares.
    final bool isLegacyInvalid = rawUrl.isEmpty ||
        rawUrl.contains('modal.run') ||
        rawUrl.contains('localhost') ||
        rawUrl.contains('127.0.0.1');
    final String effectiveUrl = isLegacyInvalid ? kDefaultChatbotUrl : rawUrl;
    final String voice = prefs.getString('chatbot_voice') == 'male' ? 'male' : 'fem';
    final ChatMode mode =
        prefs.getString('chatbot_mode') == 'thinking' ? ChatMode.thinking : ChatMode.fast;
    return ChatbotSettings(
      serverUrl: effectiveUrl,
      voice: voice,
      mode: mode,
      controlToken: (prefs.getString('chatbot_gpu_control_token') ?? '').trim(),
      kaggleUsername: (prefs.getString('chatbot_kaggle_username') ?? '').trim(),
      kaggleKey: (prefs.getString('chatbot_kaggle_key') ?? '').trim(),
      kaggleKernelSlug: (prefs.getString('chatbot_kaggle_slug') ?? '').trim(),
    );
  }

  Future<void> save() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString('chatbot_server_url', serverUrl.trim());
    await prefs.setString('chatbot_voice', voice);
    await prefs.setString('chatbot_mode', mode == ChatMode.thinking ? 'thinking' : 'fast');
    await prefs.setString('chatbot_gpu_control_token', controlToken.trim());
    await prefs.setString('chatbot_kaggle_username', kaggleUsername.trim());
    await prefs.setString('chatbot_kaggle_key', kaggleKey.trim());
    await prefs.setString('chatbot_kaggle_slug', kaggleKernelSlug.trim());
  }

  static Future<List<ChatConversation>> loadHistory() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String? raw = prefs.getString('chatbot_history_v1');
    if (raw == null || raw.isEmpty) return <ChatConversation>[];
    try {
      final List<dynamic> list = jsonDecode(raw) as List<dynamic>;
      return list.whereType<Map<String, dynamic>>().map(ChatConversation.fromJson).toList();
    } catch (_) {
      return <ChatConversation>[];
    }
  }

  static Future<void> saveHistory(List<ChatConversation> history) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String encoded = jsonEncode(history.take(30).map((c) => c.toJson()).toList());
    await prefs.setString('chatbot_history_v1', encoded);
  }
}
