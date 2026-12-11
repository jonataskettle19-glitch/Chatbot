import 'dart:convert';
import 'dart:typed_data';

import 'package:shared_preferences/shared_preferences.dart';

/// URL oficial do servidor na nuvem do Chatbot (Render / Contabo VPS).
const String kDefaultChatbotUrl = String.fromEnvironment(
  'CHATBOT_SERVER_URL',
  defaultValue: 'https://chatbot-008g.onrender.com',
);

enum ChatMode { fast, thinking }

class WebSource {
  const WebSource({
    required this.title,
    required this.url,
    required this.domain,
    this.snippet = '',
    this.status = 'found',
    this.official = false,
  });

  final String title;
  final String url;
  final String domain;
  final String snippet;
  final String status; // 'found' | 'reading' | 'read'
  final bool official;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'title': title,
        'url': url,
        'domain': domain,
        'snippet': snippet,
        'status': status,
        'official': official,
      };

  factory WebSource.fromJson(Map<String, dynamic> json) => WebSource(
        title: '${json['title'] ?? ''}'.trim(),
        url: '${json['url'] ?? ''}'.trim(),
        domain: '${json['domain'] ?? 'web'}'.trim(),
        snippet: '${json['snippet'] ?? ''}'.trim(),
        status: '${json['status'] ?? 'found'}'.trim(),
        official: json['official'] == true,
      );
}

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
    List<WebSource>? sources,
    DateTime? createdAt,
  })  : sources = sources ?? <WebSource>[],
        createdAt = createdAt ?? DateTime.now();

  final String id;
  final bool isUser;
  String text;
  String thinking;
  int thinkingMs;
  String statusText;
  bool isStreaming;
  final Uint8List? imageBytes;
  final String? fileName;
  List<WebSource> sources;
  final DateTime createdAt;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'isUser': isUser,
        'text': text,
        'thinking': thinking,
        'thinkingMs': thinkingMs,
        'fileName': fileName,
        if (sources.isNotEmpty)
          'sources': sources.map((WebSource s) => s.toJson()).toList(),
        'createdAt': createdAt.toIso8601String(),
      };

  factory ChatMessage.fromJson(Map<String, dynamic> json) {
    final List<dynamic> rawSources = (json['sources'] as List<dynamic>?) ?? <dynamic>[];
    return ChatMessage(
      id: '${json['id'] ?? ''}',
      isUser: json['isUser'] == true,
      text: '${json['text'] ?? ''}',
      thinking: '${json['thinking'] ?? ''}',
      thinkingMs: (json['thinkingMs'] as num?)?.toInt() ?? 0,
      fileName: json['fileName'] as String?,
      sources: rawSources
          .whereType<Map<String, dynamic>>()
          .map(WebSource.fromJson)
          .where((WebSource s) => s.url.isNotEmpty)
          .toList(),
      createdAt: DateTime.tryParse('${json['createdAt'] ?? ''}') ?? DateTime.now(),
    );
  }
}

class ChatConversation {
  ChatConversation({
    required this.id,
    required this.title,
    required this.messages,
    DateTime? updatedAt,
  }) : updatedAt = updatedAt ?? DateTime.now();

  final String id;
  String title;
  final List<ChatMessage> messages;
  DateTime updatedAt;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'title': title,
        'updatedAt': updatedAt.toIso8601String(),
        'messages': messages.map((ChatMessage m) => m.toJson()).toList(),
      };

  factory ChatConversation.fromJson(Map<String, dynamic> json) {
    final List<dynamic> rawMsgs = (json['messages'] as List<dynamic>?) ?? <dynamic>[];
    return ChatConversation(
      id: '${json['id'] ?? ''}',
      title: '${json['title'] ?? 'Nova conversa'}',
      updatedAt: DateTime.tryParse('${json['updatedAt'] ?? ''}') ?? DateTime.now(),
      messages: rawMsgs
          .whereType<Map<String, dynamic>>()
          .map(ChatMessage.fromJson)
          .toList(),
    );
  }
}

class ChatbotSettings {
  const ChatbotSettings({
    required this.serverUrl,
    required this.voice,
    required this.mode,
    this.webSearchEnabled = false,
    this.autoSpeakVoiceReplies = true,
    this.customSystemPrompt = '',
  });

  static const ChatbotSettings defaults = ChatbotSettings(
    serverUrl: kDefaultChatbotUrl,
    voice: 'fem',
    mode: ChatMode.fast,
    webSearchEnabled: false,
    autoSpeakVoiceReplies: true,
    customSystemPrompt: '',
  );

  final String serverUrl;
  final String voice; // 'fem' (Clara) ou 'male' (Lucas)
  final ChatMode mode;
  final bool webSearchEnabled;
  final bool autoSpeakVoiceReplies;
  final String customSystemPrompt;

  ChatbotSettings copyWith({
    String? serverUrl,
    String? voice,
    ChatMode? mode,
    bool? webSearchEnabled,
    bool? autoSpeakVoiceReplies,
    String? customSystemPrompt,
  }) =>
      ChatbotSettings(
        serverUrl: serverUrl ?? this.serverUrl,
        voice: voice ?? this.voice,
        mode: mode ?? this.mode,
        webSearchEnabled: webSearchEnabled ?? this.webSearchEnabled,
        autoSpeakVoiceReplies: autoSpeakVoiceReplies ?? this.autoSpeakVoiceReplies,
        customSystemPrompt: customSystemPrompt ?? this.customSystemPrompt,
      );

  static Future<ChatbotSettings> load() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String rawUrl = (prefs.getString('chatbot_server_url') ?? '').trim();
    final bool isLocalInvalid =
        rawUrl.isEmpty || rawUrl.contains('localhost') || rawUrl.contains('127.0.0.1');
    final String effectiveUrl = isLocalInvalid ? kDefaultChatbotUrl : rawUrl;
    final String voice = prefs.getString('chatbot_voice') == 'male' ? 'male' : 'fem';
    final ChatMode mode =
        prefs.getString('chatbot_mode') == 'thinking' ? ChatMode.thinking : ChatMode.fast;
    return ChatbotSettings(
      serverUrl: effectiveUrl,
      voice: voice,
      mode: mode,
      webSearchEnabled: prefs.getBool('chatbot_web_search_enabled') ?? false,
      autoSpeakVoiceReplies: prefs.getBool('chatbot_auto_speak_voice') ?? true,
      customSystemPrompt: (prefs.getString('chatbot_custom_system_prompt') ?? '').trim(),
    );
  }

  Future<void> save() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString('chatbot_server_url', serverUrl.trim());
    await prefs.setString('chatbot_voice', voice);
    await prefs.setString('chatbot_mode', mode == ChatMode.thinking ? 'thinking' : 'fast');
    await prefs.setBool('chatbot_web_search_enabled', webSearchEnabled);
    await prefs.setBool('chatbot_auto_speak_voice', autoSpeakVoiceReplies);
    await prefs.setString('chatbot_custom_system_prompt', customSystemPrompt.trim());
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

  static Future<void> savePendingRun({
    required String runId,
    required String conversationId,
    required String messageId,
    required int lastSeq,
  }) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'chatbot_pending_run_v1',
      jsonEncode(<String, Object?>{
        'runId': runId,
        'conversationId': conversationId,
        'messageId': messageId,
        'lastSeq': lastSeq,
        'savedAt': DateTime.now().millisecondsSinceEpoch,
      }),
    );
  }

  static Future<Map<String, dynamic>?> loadPendingRun() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String? raw = prefs.getString('chatbot_pending_run_v1');
    if (raw == null || raw.isEmpty) return null;
    try {
      final Object? parsed = jsonDecode(raw);
      if (parsed is Map) {
        final Map<String, dynamic> map = parsed.cast<String, dynamic>();
        final int savedAt = (map['savedAt'] as num?)?.toInt() ?? 0;
        // Expira após 25 minutos
        if (DateTime.now().millisecondsSinceEpoch - savedAt > 25 * 60 * 1000) {
          await prefs.remove('chatbot_pending_run_v1');
          return null;
        }
        return map;
      }
    } catch (_) {}
    return null;
  }

  static Future<void> clearPendingRun() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.remove('chatbot_pending_run_v1');
  }
}
