import 'dart:convert';
import 'dart:typed_data';

import 'package:shared_preferences/shared_preferences.dart';

const String kDefaultChatbotUrl = String.fromEnvironment(
  'CHATBOT_SERVER_URL',
  defaultValue: 'https://chatbot-008g.onrender.com',
);

enum ChatMode { fast, thinking }

/// Trilha pedagógica ativa: conversa livre, ENEM (INEP C1–C5) ou Concursos Públicos.
enum StudyTrack {
  general('general', 'Livre'),
  enem('enem', 'ENEM'),
  concurso('concurso', 'Concurso');

  const StudyTrack(this.apiValue, this.label);

  final String apiValue;
  final String label;

  static StudyTrack fromApi(String? raw) {
    switch ((raw ?? '').trim().toLowerCase()) {
      case 'enem':
        return StudyTrack.enem;
      case 'concurso':
        return StudyTrack.concurso;
      default:
        return StudyTrack.general;
    }
  }
}

/// Destaque visual normalizado na grade 0..1000 (`[ymin, xmin, ymax, xmax]`).
class VisualHighlightBox {
  const VisualHighlightBox({
    required this.ymin,
    required this.xmin,
    required this.ymax,
    required this.xmax,
    this.status = 'warn',
    this.label = '',
  });

  final int ymin;
  final int xmin;
  final int ymax;
  final int xmax;
  final String status; // 'ok' | 'warn' | 'error'
  final String label;

  Map<String, Object?> toJson() => <String, Object?>{
        'box': <int>[ymin, xmin, ymax, xmax],
        'status': status,
        'label': label,
      };

  static VisualHighlightBox? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? b = raw['box'];
    if (b is! List || b.length != 4) return null;
    final int? y0 = (b[0] as num?)?.round();
    final int? x0 = (b[1] as num?)?.round();
    final int? y1 = (b[2] as num?)?.round();
    final int? x1 = (b[3] as num?)?.round();
    if (y0 == null || x0 == null || y1 == null || x1 == null) return null;
    final int top = (y0 < y1 ? y0 : y1).clamp(0, 1000);
    final int bottom = (y0 < y1 ? y1 : y0).clamp(0, 1000);
    final int left = (x0 < x1 ? x0 : x1).clamp(0, 1000);
    final int right = (x0 < x1 ? x1 : x0).clamp(0, 1000);
    if (bottom - top < 8 || right - left < 8) return null;
    final String st = '${raw['status'] ?? 'warn'}'.trim().toLowerCase();
    return VisualHighlightBox(
      ymin: top,
      xmin: left,
      ymax: bottom,
      xmax: right,
      status: (st == 'ok' || st == 'error' || st == 'warn') ? st : 'warn',
      label: '${raw['label'] ?? ''}'.trim(),
    );
  }
}

class FsrsIntervalPreview {
  const FsrsIntervalPreview({
    required this.rating,
    required this.label,
    required this.days,
    required this.display,
  });

  final int rating;
  final String label;
  final double days;
  final String display;

  factory FsrsIntervalPreview.fromJson(Map<String, dynamic> j) => FsrsIntervalPreview(
        rating: (j['rating'] as num?)?.toInt() ?? 3,
        label: '${j['label'] ?? ''}',
        days: (j['days'] as num?)?.toDouble() ?? 0.0,
        display: '${j['display'] ?? ''}',
      );
}

class FsrsKcItem {
  const FsrsKcItem({
    required this.kcId,
    required this.track,
    required this.area,
    required this.title,
    this.description = '',
    this.prerequisites = const <String>[],
    this.blockingPrerequisites = const <String>[],
    this.unlocked = true,
    this.isDue = false,
    this.masteryProb = 0.15,
    this.retrievability = 0.0,
    this.stability = 0.0,
    this.stabilityFast = 0.0,
    this.difficulty = 5.0,
    this.reps = 0,
    this.lapses = 0,
    this.recommendationReason = '',
    this.strictInterleavingApplied = false,
    this.previews = const <int, FsrsIntervalPreview>{},
  });

  final String kcId;
  final String track;
  final String area;
  final String title;
  final String description;
  final List<String> prerequisites;
  final List<String> blockingPrerequisites;
  final bool unlocked;
  final bool isDue;
  final double masteryProb;
  final double retrievability;
  final double stability;
  final double stabilityFast;
  final double difficulty;
  final int reps;
  final int lapses;
  final String recommendationReason;
  final bool strictInterleavingApplied;
  final Map<int, FsrsIntervalPreview> previews;

  factory FsrsKcItem.fromJson(Map<String, dynamic> j) {
    final Map<int, FsrsIntervalPreview> prevMap = <int, FsrsIntervalPreview>{};
    final Object? rawPrev = j['previews'];
    if (rawPrev is Map) {
      rawPrev.forEach((Object? k, Object? v) {
        final int? keyInt = int.tryParse('$k');
        if (keyInt != null && v is Map) {
          prevMap[keyInt] = FsrsIntervalPreview.fromJson(v.cast<String, dynamic>());
        }
      });
    }
    return FsrsKcItem(
      kcId: '${j['kc_id'] ?? ''}',
      track: '${j['track'] ?? 'enem'}',
      area: '${j['area'] ?? 'Geral'}',
      title: '${j['title'] ?? ''}',
      description: '${j['description'] ?? ''}',
      prerequisites: ((j['prerequisites'] as List?) ?? const <dynamic>[]).map((e) => '$e').toList(),
      blockingPrerequisites:
          ((j['blocking_prerequisites'] as List?) ?? const <dynamic>[]).map((e) => '$e').toList(),
      unlocked: j['unlocked'] != false,
      isDue: j['is_due'] == true,
      masteryProb: (j['mastery_prob'] as num?)?.toDouble() ?? 0.15,
      retrievability: (j['retrievability'] as num?)?.toDouble() ?? 0.0,
      stability: (j['stability'] as num?)?.toDouble() ?? 0.0,
      stabilityFast: (j['stability_fast'] as num?)?.toDouble() ?? 0.0,
      difficulty: (j['difficulty'] as num?)?.toDouble() ?? 5.0,
      reps: (j['reps'] as num?)?.toInt() ?? 0,
      lapses: (j['lapses'] as num?)?.toInt() ?? 0,
      recommendationReason: '${j['recommendation_reason'] ?? ''}',
      strictInterleavingApplied: j['strict_interleaving_applied'] == true,
      previews: prevMap,
    );
  }
}

class FsrsDashboardData {
  const FsrsDashboardData({
    required this.algorithm,
    required this.track,
    required this.totalKcs,
    required this.unlockedKcs,
    required this.masteredKcs,
    required this.dueReviews,
    required this.avgMastery,
    this.nextKc,
    this.items = const <FsrsKcItem>[],
  });

  final String algorithm;
  final String track;
  final int totalKcs;
  final int unlockedKcs;
  final int masteredKcs;
  final int dueReviews;
  final double avgMastery;
  final FsrsKcItem? nextKc;
  final List<FsrsKcItem> items;

  factory FsrsDashboardData.fromJson(Map<String, dynamic> j) {
    final Map<String, dynamic> sum = (j['summary'] is Map)
        ? (j['summary'] as Map).cast<String, dynamic>()
        : const <String, dynamic>{};
    final List<FsrsKcItem> list = ((j['items'] as List?) ?? const <dynamic>[])
        .whereType<Map>()
        .map((m) => FsrsKcItem.fromJson(m.cast<String, dynamic>()))
        .toList();
    return FsrsDashboardData(
      algorithm: '${j['algorithm'] ?? 'FSRS-7 (34 params) + BKT/Graph-KT'}',
      track: '${j['track'] ?? 'enem'}',
      totalKcs: (sum['total_kcs'] as num?)?.toInt() ?? list.length,
      unlockedKcs: (sum['unlocked_kcs'] as num?)?.toInt() ?? 0,
      masteredKcs: (sum['mastered_kcs'] as num?)?.toInt() ?? 0,
      dueReviews: (sum['due_reviews'] as num?)?.toInt() ?? 0,
      avgMastery: (sum['avg_mastery'] as num?)?.toDouble() ?? 0.15,
      nextKc: (j['next_kc'] is Map)
          ? FsrsKcItem.fromJson((j['next_kc'] as Map).cast<String, dynamic>())
          : null,
      items: list,
    );
  }
}

class ChatAttachment {
  const ChatAttachment({
    this.imageBytes,
    this.imageMime = 'image/jpeg',
    this.fileName,
    this.fileText,
    this.useChandraOcr = false,
  });

  final Uint8List? imageBytes;
  final String imageMime;
  final String? fileName;
  final String? fileText;
  final bool useChandraOcr;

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
    this.ocrText = '',
    this.ocrEngine = '',
    this.highlights = const <VisualHighlightBox>[],
    this.kcId,
    this.ratedValue,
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
  String ocrText;
  String ocrEngine;
  List<VisualHighlightBox> highlights;
  String? kcId;
  int? ratedValue;

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'isUser': isUser,
        'text': text,
        'thinking': thinking,
        'thinkingMs': thinkingMs,
        if (fileName != null) 'fileName': fileName,
        if (ocrText.isNotEmpty) 'ocrText': ocrText,
        if (ocrEngine.isNotEmpty) 'ocrEngine': ocrEngine,
        if (highlights.isNotEmpty) 'highlights': highlights.map((h) => h.toJson()).toList(),
        if (kcId != null) 'kcId': kcId,
        if (ratedValue != null) 'ratedValue': ratedValue,
      };

  factory ChatMessage.fromJson(Map<String, dynamic> j) => ChatMessage(
        id: '${j['id'] ?? ''}',
        isUser: j['isUser'] == true,
        text: '${j['text'] ?? ''}',
        thinking: '${j['thinking'] ?? ''}',
        thinkingMs: (j['thinkingMs'] as num?)?.toInt() ?? 0,
        fileName: j['fileName'] as String?,
        ocrText: '${j['ocrText'] ?? ''}',
        ocrEngine: '${j['ocrEngine'] ?? ''}',
        highlights: ((j['highlights'] as List?) ?? const <dynamic>[])
            .map(VisualHighlightBox.fromJson)
            .whereType<VisualHighlightBox>()
            .toList(),
        kcId: j['kcId'] as String?,
        ratedValue: (j['ratedValue'] as num?)?.toInt(),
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

class InstantPoolPreset {
  const InstantPoolPreset({
    required this.id,
    required this.shortLabel,
    required this.label,
    required this.apiBase,
    required this.model,
    required this.signupUrl,
    required this.costHint,
    this.isFree = false,
    this.isUncensored = false,
  });

  final String id;
  final String shortLabel;
  final String label;
  final String apiBase;
  final String model;
  final String signupUrl;
  final String costHint;
  final bool isFree;
  final bool isUncensored;
}

const List<InstantPoolPreset> kInstantPoolPresets = <InstantPoolPreset>[
  InstantPoolPreset(
    id: 'chutes',
    shortLabel: 'Chutes Heretic',
    label: 'Chutes.ai · Sem Censura TEE (1M + Visão)',
    apiBase: 'https://llm.chutes.ai/v1',
    model: 'dealignai/DeepSeek-V4.1-Flash-1017-UNCENSORED-TEE',
    signupUrl: 'chutes.ai',
    costHint: 'Bittensor SN64 · Sem censura + Visão + 1M ctx · \$0 parado · <1s',
    isUncensored: true,
  ),
  InstantPoolPreset(
    id: 'nvidia',
    shortLabel: 'NVIDIA \$0',
    label: 'NVIDIA NIM Grátis (\$0 · 40 RPM)',
    apiBase: 'https://integrate.api.nvidia.com/v1',
    model: 'google/gemma-4-31b',
    signupUrl: 'build.nvidia.com',
    costHint: '100% Grátis (\$0) · Sem cartão · 40 req/min · <1s',
    isFree: true,
  ),
  InstantPoolPreset(
    id: 'gemini',
    shortLabel: 'Google \$0',
    label: 'Google AI Studio Grátis (\$0)',
    apiBase: 'https://generativelanguage.googleapis.com/v1beta/openai',
    model: 'gemma-4-31b-it',
    signupUrl: 'aistudio.google.com/apikey',
    costHint: '100% Grátis (\$0) · Sem cartão · 256K ctx · <1s',
    isFree: true,
  ),
  InstantPoolPreset(
    id: 'openrouter',
    shortLabel: 'OpenRouter \$0',
    label: 'OpenRouter Grátis (\$0)',
    apiBase: 'https://openrouter.ai/api/v1',
    model: 'google/gemma-4-31b-it:free',
    signupUrl: 'openrouter.ai/keys',
    costHint: '100% Grátis (\$0) · 262K ctx · <1s',
    isFree: true,
  ),
  InstantPoolPreset(
    id: 'modal',
    shortLabel: 'Modal L40S',
    label: 'Modal Serverless GPU (Privada)',
    apiBase: '',
    model: 'HauhauCS/Gemma4-31B-QAT-Uncensored-HauhauCS-Balanced-MTP',
    signupUrl: 'modal.com',
    costHint: 'GPU dedicada L40S · cold start ~36s · desliga em 8s',
    isUncensored: true,
  ),
];

InstantPoolPreset? findInstantPoolPreset(String id) {
  final String clean = id.trim().toLowerCase();
  for (final InstantPoolPreset p in kInstantPoolPresets) {
    if (p.id == clean) return p;
  }
  return null;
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
    this.studyTrack = StudyTrack.general,
    this.useChandraOcr = true,
    this.tripodAutoCapture = false,
    this.saveMediaToR2 = false,
    this.autoSpeakVoiceReplies = true,
    this.llmProvider = '',
    this.llmApiKey = '',
    this.llmApiBase = '',
    this.llmModel = '',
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
  final StudyTrack studyTrack;
  final bool useChandraOcr;
  final bool tripodAutoCapture;
  final bool saveMediaToR2;
  final bool autoSpeakVoiceReplies;
  final String llmProvider; // '' (auto) | 'chutes' | 'nvidia' | 'gemini' | 'openrouter' | 'nanogpt' | 'custom' | 'modal'
  final String llmApiKey;
  final String llmApiBase;
  final String llmModel;

  bool get hasInstantPoolKey =>
      llmApiKey.trim().isNotEmpty &&
      llmProvider.trim().toLowerCase() != 'modal' &&
      llmProvider.trim().toLowerCase() != 'kaggle';

  ChatbotSettings copyWith({
    String? serverUrl,
    String? voice,
    ChatMode? mode,
    String? controlToken,
    String? kaggleUsername,
    String? kaggleKey,
    String? kaggleKernelSlug,
    StudyTrack? studyTrack,
    bool? useChandraOcr,
    bool? tripodAutoCapture,
    bool? saveMediaToR2,
    bool? autoSpeakVoiceReplies,
    String? llmProvider,
    String? llmApiKey,
    String? llmApiBase,
    String? llmModel,
  }) =>
      ChatbotSettings(
        serverUrl: serverUrl ?? this.serverUrl,
        voice: voice ?? this.voice,
        mode: mode ?? this.mode,
        controlToken: controlToken ?? this.controlToken,
        kaggleUsername: kaggleUsername ?? this.kaggleUsername,
        kaggleKey: kaggleKey ?? this.kaggleKey,
        kaggleKernelSlug: kaggleKernelSlug ?? this.kaggleKernelSlug,
        studyTrack: studyTrack ?? this.studyTrack,
        useChandraOcr: useChandraOcr ?? this.useChandraOcr,
        tripodAutoCapture: tripodAutoCapture ?? this.tripodAutoCapture,
        saveMediaToR2: saveMediaToR2 ?? this.saveMediaToR2,
        autoSpeakVoiceReplies: autoSpeakVoiceReplies ?? this.autoSpeakVoiceReplies,
        llmProvider: llmProvider ?? this.llmProvider,
        llmApiKey: llmApiKey ?? this.llmApiKey,
        llmApiBase: llmApiBase ?? this.llmApiBase,
        llmModel: llmModel ?? this.llmModel,
      );

  static Future<ChatbotSettings> load() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String rawUrl = (prefs.getString('chatbot_server_url') ?? '').trim();
    // Nuvem em primeiro lugar: descarta localhost/127.0.0.1 em celulares.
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
      controlToken: (prefs.getString('chatbot_gpu_control_token') ?? '').trim(),
      kaggleUsername: (prefs.getString('chatbot_kaggle_username') ?? '').trim(),
      kaggleKey: (prefs.getString('chatbot_kaggle_key') ?? '').trim(),
      kaggleKernelSlug: (prefs.getString('chatbot_kaggle_slug') ?? '').trim(),
      studyTrack: StudyTrack.fromApi(prefs.getString('chatbot_study_track')),
      useChandraOcr: prefs.getBool('chatbot_use_chandra_ocr') ?? true,
      tripodAutoCapture: prefs.getBool('chatbot_tripod_auto') ?? false,
      saveMediaToR2: prefs.getBool('chatbot_save_r2') ?? false,
      autoSpeakVoiceReplies: prefs.getBool('chatbot_auto_speak_voice') ?? true,
      llmProvider: (prefs.getString('chatbot_llm_provider') ?? '').trim(),
      llmApiKey: (prefs.getString('chatbot_llm_api_key') ?? '').trim(),
      llmApiBase: (prefs.getString('chatbot_llm_api_base') ?? '').trim(),
      llmModel: (prefs.getString('chatbot_llm_model') ?? '').trim(),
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
    await prefs.setString('chatbot_study_track', studyTrack.apiValue);
    await prefs.setBool('chatbot_use_chandra_ocr', useChandraOcr);
    await prefs.setBool('chatbot_tripod_auto', tripodAutoCapture);
    await prefs.setBool('chatbot_save_r2', saveMediaToR2);
    await prefs.setBool('chatbot_auto_speak_voice', autoSpeakVoiceReplies);
    await prefs.setString('chatbot_llm_provider', llmProvider.trim());
    await prefs.setString('chatbot_llm_api_key', llmApiKey.trim());
    await prefs.setString('chatbot_llm_api_base', llmApiBase.trim());
    await prefs.setString('chatbot_llm_model', llmModel.trim());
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
