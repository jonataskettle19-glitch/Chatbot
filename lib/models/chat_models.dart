import 'dart:convert';
import 'dart:typed_data';

import 'package:shared_preferences/shared_preferences.dart';

const String kDefaultChatbotUrl = String.fromEnvironment(
  'CHATBOT_SERVER_URL',
  defaultValue: 'https://jonataskettle19--chatbot-heretic-chatbotservice-web.us-east.modal.run',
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
  });

  static const ChatbotSettings defaults = ChatbotSettings(
    serverUrl: kDefaultChatbotUrl,
    voice: 'fem',
    mode: ChatMode.fast,
  );

  final String serverUrl;
  final String voice; // 'fem' (Clara) ou 'male' (Lucas) — sempre fixa durante a sessão
  final ChatMode mode;

  ChatbotSettings copyWith({String? serverUrl, String? voice, ChatMode? mode}) => ChatbotSettings(
        serverUrl: serverUrl ?? this.serverUrl,
        voice: voice ?? this.voice,
        mode: mode ?? this.mode,
      );

  static Future<ChatbotSettings> load() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String rawUrl = (prefs.getString('chatbot_server_url') ?? '').trim();
    final String voice = prefs.getString('chatbot_voice') == 'male' ? 'male' : 'fem';
    final ChatMode mode = prefs.getString('chatbot_mode') == 'thinking' ? ChatMode.thinking : ChatMode.fast;
    return ChatbotSettings(
      serverUrl: rawUrl.isNotEmpty ? rawUrl : kDefaultChatbotUrl,
      voice: voice,
      mode: mode,
    );
  }

  Future<void> save() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString('chatbot_server_url', serverUrl.trim());
    await prefs.setString('chatbot_voice', voice);
    await prefs.setString('chatbot_mode', mode == ChatMode.thinking ? 'thinking' : 'fast');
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
