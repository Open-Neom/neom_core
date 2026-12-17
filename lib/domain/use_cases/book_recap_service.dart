/// Decoupled contract for spoiler-free AI book recaps ("¿Dónde me quedé?").
///
/// Implemented by `neom_ia` (Gemini / SAIA) and optionally registered in host
/// apps via `Sint`. When absent or offline, `neom_books` falls back to a local
/// extractive recap strictly bounded to pages `1..currentPage`.
class BookCharacterNote {
  final String name;
  final String role;
  final String lastSeenContext;

  const BookCharacterNote({
    required this.name,
    this.role = '',
    this.lastSeenContext = '',
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
    'name': name,
    'role': role,
    'lastSeenContext': lastSeenContext,
  };

  factory BookCharacterNote.fromJson(Map<String, dynamic> json) =>
      BookCharacterNote(
        name: json['name']?.toString() ?? '',
        role: json['role']?.toString() ?? '',
        lastSeenContext: json['lastSeenContext']?.toString() ?? '',
      );
}

class BookRecapResult {
  final String bookId;
  final int upToPage;
  final int totalPages;
  final String summary;
  final List<String> keyEvents;
  final List<BookCharacterNote> characters;
  final List<String> openThreads;
  final bool generatedByAi;
  final DateTime generatedAt;

  const BookRecapResult({
    required this.bookId,
    required this.upToPage,
    required this.totalPages,
    required this.summary,
    this.keyEvents = const <String>[],
    this.characters = const <BookCharacterNote>[],
    this.openThreads = const <String>[],
    this.generatedByAi = false,
    required this.generatedAt,
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
    'bookId': bookId,
    'upToPage': upToPage,
    'totalPages': totalPages,
    'summary': summary,
    'keyEvents': keyEvents,
    'characters': characters.map((c) => c.toJson()).toList(growable: false),
    'openThreads': openThreads,
    'generatedByAi': generatedByAi,
    'generatedAt': generatedAt.millisecondsSinceEpoch,
  };

  factory BookRecapResult.fromJson(Map<String, dynamic> json) {
    final rawEvents = json['keyEvents'];
    final rawChars = json['characters'];
    final rawThreads = json['openThreads'];
    return BookRecapResult(
      bookId: json['bookId']?.toString() ?? '',
      upToPage: (json['upToPage'] as num?)?.toInt() ?? 1,
      totalPages: (json['totalPages'] as num?)?.toInt() ?? 0,
      summary: json['summary']?.toString() ?? '',
      keyEvents: rawEvents is List
          ? rawEvents.map((e) => e.toString()).toList(growable: false)
          : const <String>[],
      characters: rawChars is List
          ? rawChars
              .whereType<Map>()
              .map(
                (e) => BookCharacterNote.fromJson(Map<String, dynamic>.from(e)),
              )
              .toList(growable: false)
          : const <BookCharacterNote>[],
      openThreads: rawThreads is List
          ? rawThreads.map((e) => e.toString()).toList(growable: false)
          : const <String>[],
      generatedByAi: json['generatedByAi'] == true,
      generatedAt: DateTime.fromMillisecondsSinceEpoch(
        (json['generatedAt'] as num?)?.toInt() ??
            DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }
}

abstract class BookRecapService {
  bool get isAvailable;

  /// Generates a strictly spoiler-free recap using ONLY [excerptUpToCurrentPage]
  /// (already bounded to pages `1..currentPage`).
  Future<BookRecapResult?> generateSpoilerFreeRecap({
    required String bookId,
    required String bookTitle,
    required String authorName,
    required int currentPage,
    required int totalPages,
    required String excerptUpToCurrentPage,
    String language = 'es',
  });
}
