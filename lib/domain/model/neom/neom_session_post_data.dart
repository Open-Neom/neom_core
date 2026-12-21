import 'dart:convert';

/// Structured, verified payload embedded in `Post.caption` for
/// `PostType.neomSession` Timeline posts shared directly from Cámara Neom.
///
/// Regular text posts cannot create `PostType.neomSession` cards; these posts
/// carry authentic telemetry (duration, frequency, musical note, binaural beat,
/// Propiarmonía OM chant count & time, coherence, breath cycles, sound layers,
/// and automatically unlocked practice achievements) alongside the practitioner's
/// personal note and post-session feeling.
class NeomSessionPostData {
  static const int currentVersion = 1;

  final int version;
  final int durationSeconds;
  final double frequencyHz;
  final double beatHz;
  final String musicalNote;
  final String neuroState;
  final int coherencePercent;
  final int omCount;
  final int ommingSeconds;
  final int ommingPercent;
  final int vocalHarmonyPercent;
  final int breathCycles;
  final int inciensoCount;
  final String symbolGlyph;
  final String visualScene;
  final int primaryColorValue;
  final int glowColorValue;
  final List<String> soundLayers;
  final List<String> achievements;
  final String note;
  final String feelingAfter;

  /// Machine-readable template restoration fields so tapping "Sintonizar sesión"
  /// on a Timeline card recreates the exact visual scene, sacred symbol, active
  /// sound layers, and auto-journey state in Cámara Neom.
  final String visualModeKey;
  final String symbolPresetId;
  final bool useCustomSymbol;
  final List<String> soundLayerKeys;
  final bool autoJourney;

  /// Optional live breathing-rate telemetry measured during practice via
  /// microphone/earbuds (`mic`) or local optical webcam motion (`webcam`).
  final double detectedBreathRpm;
  final int detectedBreathCount;
  final String breathSensorSource;

  const NeomSessionPostData({
    this.version = currentVersion,
    required this.durationSeconds,
    required this.frequencyHz,
    this.beatHz = 0.0,
    this.musicalNote = '',
    this.neuroState = 'neutral',
    this.coherencePercent = 0,
    this.omCount = 0,
    this.ommingSeconds = 0,
    this.ommingPercent = 0,
    this.vocalHarmonyPercent = 0,
    this.breathCycles = 0,
    this.inciensoCount = 0,
    this.symbolGlyph = 'ॐ',
    this.visualScene = '',
    this.primaryColorValue = 0xFF0095B6,
    this.glowColorValue = 0xFF64FFDA,
    this.soundLayers = const [],
    this.achievements = const [],
    this.note = '',
    this.feelingAfter = '',
    this.visualModeKey = '',
    this.symbolPresetId = '',
    this.useCustomSymbol = false,
    this.soundLayerKeys = const [],
    this.autoJourney = false,
    this.detectedBreathRpm = 0.0,
    this.detectedBreathCount = 0,
    this.breathSensorSource = '',
  });

  bool get hasOmming => omCount > 0 || ommingSeconds > 0;
  bool get hasBreathTelemetry => detectedBreathRpm >= 3.0;
  bool get hasFullTemplate =>
      visualModeKey.isNotEmpty ||
      symbolPresetId.isNotEmpty ||
      soundLayerKeys.isNotEmpty ||
      autoJourney;

  String get formattedDuration => _formatMmSs(durationSeconds);
  String get formattedOmmingTime => _formatMmSs(ommingSeconds);

  String get formattedFrequency => _formatHz(frequencyHz);
  String get formattedBeat => _formatHz(beatHz);

  static String _formatMmSs(int totalSeconds) {
    final safe = totalSeconds < 0 ? 0 : totalSeconds;
    final m = (safe ~/ 60).toString().padLeft(2, '0');
    final s = (safe % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  static String _formatHz(double value) {
    if (!value.isFinite) return '0';
    return value.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');
  }

  /// Derives authentic session achievements automatically from real telemetry.
  static List<String> computeAchievements({
    required int durationSeconds,
    required double frequencyHz,
    required double beatHz,
    required int coherencePercent,
    required int omCount,
    required int ommingSeconds,
    required int vocalHarmonyPercent,
    required int breathCycles,
    required List<String> soundLayers,
    double detectedBreathRpm = 0.0,
    int detectedBreathCount = 0,
  }) {
    final badges = <String>[];
    if (omCount >= 10 || ommingSeconds >= 60) {
      badges.add('om_master');
    } else if (omCount >= 1 || ommingSeconds >= 3) {
      badges.add('om_voice');
    }
    if (vocalHarmonyPercent >= 75 && (omCount > 0 || ommingSeconds > 0)) {
      badges.add('harmonic_voice');
    }
    if (durationSeconds >= 900) {
      badges.add('sacred_marathon');
    } else if (durationSeconds >= 300) {
      badges.add('deep_practice');
    }
    if (coherencePercent >= 80) {
      badges.add('deep_coherence');
    }
    if (breathCycles >= 5 ||
        detectedBreathCount >= 5 ||
        (detectedBreathRpm >= 4.0 && detectedBreathRpm <= 8.5)) {
      badges.add('conscious_breath');
    }
    if (soundLayers.length >= 2) {
      badges.add('sound_architect');
    }
    if ((frequencyHz - 432.0).abs() < 2.0 ||
        (frequencyHz - 136.1).abs() < 2.0) {
      badges.add('sacred_tuning');
    }
    if (beatHz >= 4.0 && beatHz <= 8.0) {
      badges.add('theta_gateway');
    } else if (beatHz >= 38.0) {
      badges.add('gamma_focus');
    }
    if (badges.isEmpty) {
      badges.add('first_resonance');
    }
    return badges.take(4).toList(growable: false);
  }

  static String achievementLabel(String id, {bool isEs = true}) => switch (id) {
    'om_master' => isEs ? 'Coro Sagrado · 10+ ॐ' : 'Sacred Chant · 10+ ॐ',
    'om_voice' => isEs ? 'Voz en Propiarmonía' : 'Propiarmonía Voice',
    'harmonic_voice' => isEs ? 'Armonía Vocal' : 'Vocal Harmony',
    'sacred_marathon' => isEs ? 'Templo Interior 15m+' : 'Inner Temple 15m+',
    'deep_practice' => isEs ? 'Práctica Profunda' : 'Deep Practice',
    'deep_coherence' => isEs ? 'Alta Coherencia' : 'High Coherence',
    'conscious_breath' => isEs ? 'Respiración Consciente' : 'Conscious Breath',
    'sound_architect' => isEs ? 'Arquitecto Sonoro' : 'Sound Architect',
    'sacred_tuning' => isEs ? 'Afinación Sagrada' : 'Sacred Tuning',
    'theta_gateway' => isEs ? 'Portal Theta' : 'Theta Gateway',
    'gamma_focus' => isEs ? 'Claridad Gamma' : 'Gamma Clarity',
    _ => isEs ? 'Resonancia Activa' : 'Active Resonance',
  };

  static String neuroStateLabel(String stateKey, {bool isEs = true}) =>
      switch (stateKey.toLowerCase()) {
        'sleep' => isEs ? 'Sueño · Delta' : 'Sleep · Delta',
        'calm' => isEs ? 'Calma · Theta' : 'Calm · Theta',
        'creativity' => isEs ? 'Creatividad · Alpha' : 'Creativity · Alpha',
        'focus' => isEs ? 'Enfoque · Beta' : 'Focus · Beta',
        'integration' => isEs ? 'Integración · Gamma' : 'Integration · Gamma',
        _ => isEs ? 'Resonancia Pura' : 'Pure Resonance',
      };

  NeomSessionPostData copyWith({
    String? note,
    String? feelingAfter,
  }) => NeomSessionPostData(
    version: version,
    durationSeconds: durationSeconds,
    frequencyHz: frequencyHz,
    beatHz: beatHz,
    musicalNote: musicalNote,
    neuroState: neuroState,
    coherencePercent: coherencePercent,
    omCount: omCount,
    ommingSeconds: ommingSeconds,
    ommingPercent: ommingPercent,
    vocalHarmonyPercent: vocalHarmonyPercent,
    breathCycles: breathCycles,
    inciensoCount: inciensoCount,
    symbolGlyph: symbolGlyph,
    visualScene: visualScene,
    primaryColorValue: primaryColorValue,
    glowColorValue: glowColorValue,
    soundLayers: soundLayers,
    achievements: achievements,
    note: note ?? this.note,
    feelingAfter: feelingAfter ?? this.feelingAfter,
    visualModeKey: visualModeKey,
    symbolPresetId: symbolPresetId,
    useCustomSymbol: useCustomSymbol,
    soundLayerKeys: soundLayerKeys,
    autoJourney: autoJourney,
    detectedBreathRpm: detectedBreathRpm,
    detectedBreathCount: detectedBreathCount,
    breathSensorSource: breathSensorSource,
  );

  Map<String, dynamic> toJson() => {
    'v': version,
    'durationSec': durationSeconds,
    'frequencyHz': double.parse(frequencyHz.toStringAsFixed(2)),
    'beatHz': double.parse(beatHz.toStringAsFixed(2)),
    if (musicalNote.isNotEmpty) 'musicalNote': musicalNote,
    'neuroState': neuroState,
    'coherencePct': coherencePercent,
    'omCount': omCount,
    'ommingSec': ommingSeconds,
    'ommingPct': ommingPercent,
    'vocalHarmonyPct': vocalHarmonyPercent,
    'breathCycles': breathCycles,
    'inciensoCount': inciensoCount,
    'symbolGlyph': symbolGlyph,
    if (visualScene.isNotEmpty) 'visualScene': visualScene,
    'primaryColor': primaryColorValue,
    'glowColor': glowColorValue,
    if (soundLayers.isNotEmpty) 'soundLayers': soundLayers,
    if (achievements.isNotEmpty) 'achievements': achievements,
    if (note.trim().isNotEmpty) 'note': note.trim(),
    if (feelingAfter.trim().isNotEmpty) 'feelingAfter': feelingAfter.trim(),
    if (visualModeKey.isNotEmpty) 'visualModeKey': visualModeKey,
    if (symbolPresetId.isNotEmpty) 'symbolPresetId': symbolPresetId,
    if (useCustomSymbol) 'useCustomSymbol': true,
    if (soundLayerKeys.isNotEmpty) 'soundLayerKeys': soundLayerKeys,
    if (autoJourney) 'autoJourney': true,
    if (detectedBreathRpm > 0)
      'breathRpm': double.parse(detectedBreathRpm.toStringAsFixed(1)),
    if (detectedBreathCount > 0) 'breathCount': detectedBreathCount,
    if (breathSensorSource.isNotEmpty) 'breathSensor': breathSensorSource,
  };

  String toJsonString() => jsonEncode(toJson());

  static NeomSessionPostData? tryParseMap(Map<String, dynamic> decoded) {
    if (!decoded.containsKey('frequencyHz') &&
        !decoded.containsKey('durationSec')) {
      return null;
    }
    int readInt(String key, [int fallback = 0]) {
      final v = decoded[key];
      if (v is int) return v;
      if (v is num) return v.round();
      return int.tryParse(v?.toString() ?? '') ?? fallback;
    }

    double readDouble(String key, [double fallback = 0.0]) {
      final v = decoded[key];
      if (v is num) return v.toDouble();
      return double.tryParse(v?.toString() ?? '') ?? fallback;
    }

    bool readBool(String key, [bool fallback = false]) {
      final v = decoded[key];
      if (v is bool) return v;
      if (v is num) return v != 0;
      if (v is String) {
        final low = v.trim().toLowerCase();
        if (low == 'true' || low == '1') return true;
        if (low == 'false' || low == '0') return false;
      }
      return fallback;
    }

    List<String> readStrings(String key) {
      final v = decoded[key];
      if (v is! List) return const [];
      return v
          .map((e) => e?.toString().trim() ?? '')
          .where((e) => e.isNotEmpty)
          .toList(growable: false);
    }

    return NeomSessionPostData(
      version: readInt('v', currentVersion),
      durationSeconds: readInt('durationSec'),
      frequencyHz: readDouble('frequencyHz', 432.0),
      beatHz: readDouble('beatHz'),
      musicalNote: decoded['musicalNote']?.toString() ?? '',
      neuroState: decoded['neuroState']?.toString() ?? 'neutral',
      coherencePercent: readInt('coherencePct').clamp(0, 100),
      omCount: readInt('omCount'),
      ommingSeconds: readInt('ommingSec'),
      ommingPercent: readInt('ommingPct').clamp(0, 100),
      vocalHarmonyPercent: readInt('vocalHarmonyPct').clamp(0, 100),
      breathCycles: readInt('breathCycles'),
      inciensoCount: readInt('inciensoCount'),
      symbolGlyph: decoded['symbolGlyph']?.toString().isNotEmpty == true
          ? decoded['symbolGlyph'].toString()
          : 'ॐ',
      visualScene: decoded['visualScene']?.toString() ?? '',
      primaryColorValue: readInt('primaryColor', 0xFF0095B6),
      glowColorValue: readInt('glowColor', 0xFF64FFDA),
      soundLayers: readStrings('soundLayers'),
      achievements: readStrings('achievements'),
      note: decoded['note']?.toString() ?? '',
      feelingAfter: decoded['feelingAfter']?.toString() ?? '',
      visualModeKey: decoded['visualModeKey']?.toString() ?? '',
      symbolPresetId: decoded['symbolPresetId']?.toString() ?? '',
      useCustomSymbol: readBool('useCustomSymbol'),
      soundLayerKeys: readStrings('soundLayerKeys'),
      autoJourney: readBool('autoJourney'),
      detectedBreathRpm: readDouble('breathRpm'),
      detectedBreathCount: readInt('breathCount'),
      breathSensorSource: decoded['breathSensor']?.toString() ?? '',
    );
  }

  static NeomSessionPostData? tryParse(String raw) {
    final trimmed = raw.trim();
    if (!trimmed.startsWith('{') || !trimmed.endsWith('}')) return null;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map<String, dynamic>) return null;
      return tryParseMap(decoded);
    } catch (_) {
      return null;
    }
  }
}
