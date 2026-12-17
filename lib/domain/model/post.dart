import 'dart:convert';
import 'dart:math' show min;

import 'package:enum_to_string/enum_to_string.dart';
import 'package:geolocator/geolocator.dart';

import '../../utils/position_parser.dart';
import '../../utils/enums/post_type.dart';
import '../../utils/enums/verification_level.dart';
import 'post_comment.dart';

class Post {
  String id;
  String ownerId;
  String profileName;
  String profileImgUrl;
  String caption;

  PostType type;
  String mediaUrl;
  List<String> galleryImgUrls;
  String thumbnailUrl;
  String externalUrl;
  int createdTime;
  int modifiedTime;
  Position? position;
  String location;

  List<String> likedProfiles;
  List<String> sharedProfiles;
  List<String> savedByProfiles; // Profiles that bookmarked/saved this post
  List<String> mentionedProfiles;

  List<String> hashtags;

  String mediaOwner; //For future copyright references
  String referenceId;

  bool isCommentEnabled;
  bool isPrivate;
  bool isDraft;
  bool isHidden;

  List<String> commentIds;
  List<PostComment> comments;
  int lastInteraction;

  VerificationLevel? verificationLevel;
  double aspectRatio;
  String textStyleId; // For caption posts with custom backgrounds

  // Repost fields
  String? originalPostId; // Reference to the original post (for reposts)
  String? originalOwnerId; // Original post author (for reposts)

  // Scheduled post fields
  int? scheduledTime; // Timestamp for scheduled publication
  bool isScheduled; // Whether this post is scheduled for later

  // Edit tracking
  bool isEdited;

  // Live broadcast tracking
  bool isLive;

  String slug;

  static String generateSlug(String caption) {
    final truncated = caption.substring(0, min(50, caption.length));
    return truncated
        .toLowerCase()
        .replaceAll(RegExp(r'\s+'), '-')
        .replaceAll(RegExp(r'[^a-z0-9\-áéíóúñü]'), '');
  }

  Post({
    this.id = '',
    this.ownerId = '',
    this.profileName = '',
    this.profileImgUrl = '',
    this.caption = '',
    this.type = PostType.caption,
    this.mediaUrl = '',
    this.galleryImgUrls = const [],
    this.thumbnailUrl = '',
    this.externalUrl = '',
    this.createdTime = 0,
    this.modifiedTime = 0,
    this.position,
    this.location = '',
    this.likedProfiles = const [],
    this.sharedProfiles = const [],
    this.savedByProfiles = const [],
    this.commentIds = const [],
    this.comments = const [],
    this.hashtags = const [],
    this.mentionedProfiles = const [],
    this.isCommentEnabled = true,
    this.isPrivate = false,
    this.isDraft = false,
    this.isHidden = false,
    this.verificationLevel,
    this.referenceId = '',
    this.mediaOwner = '',
    this.lastInteraction = 0,
    this.aspectRatio = 1,
    this.textStyleId = '',
    this.originalPostId,
    this.originalOwnerId,
    this.scheduledTime,
    this.isScheduled = false,
    this.isEdited = false,
    this.isLive = false,
    this.slug = '',
  });

  /// Whether this post is an active live stream broadcast.
  bool get isLiveStream =>
      isLive ||
      hashtags.any(
        (h) => h.toLowerCase() == 'live' || h.toLowerCase() == 'envivo',
      );

  /// Whether this post is safe to expose through public/guest feeds.
  ///
  /// Scheduled posts stay private until the publishing flow explicitly
  /// clears [isScheduled]. This is deliberately stricter than comparing
  /// [scheduledTime] with the client clock: a browser must never publish a
  /// draft merely because its local clock says the date has passed.
  bool get isPubliclyVisible =>
      !isPrivate && !isDraft && !isHidden && !isScheduled;

  /// Effective ordered media URLs for single-image posts and multi-photo albums.
  List<String> get effectiveMediaUrls {
    final cleaned = galleryImgUrls
        .map((url) => url.trim())
        .where((url) => url.isNotEmpty)
        .toList();
    if (cleaned.isNotEmpty) return cleaned;
    final cover = mediaUrl.trim();
    return cover.isNotEmpty ? <String>[cover] : const <String>[];
  }

  /// Whether this post contains multiple gallery images.
  bool get isAlbum => effectiveMediaUrls.length > 1;

  @override
  String toString() {
    return 'Post{id: $id, ownerId: $ownerId, profileName: $profileName, profileImgUrl: $profileImgUrl, caption: $caption, type: $type, mediaUrl: $mediaUrl, galleryImgUrls: $galleryImgUrls, thumbnailUrl: $thumbnailUrl, createdTime: $createdTime, modifiedTime: $modifiedTime, position: $position, location: $location, likedProfiles: $likedProfiles, sharedProfiles: $sharedProfiles, mentionedProfiles: $mentionedProfiles, hashtags: $hashtags, mediaOwner: $mediaOwner, referenceId: $referenceId, isCommentEnabled: $isCommentEnabled, isPrivate: $isPrivate, isDraft: $isDraft, isHidden: $isHidden, verificationLevel: $verificationLevel, commentIds: $commentIds, comments: $comments, lastInteraction: $lastInteraction}';
  }

  Post.fromJSON(dynamic data)
    : id = data["id"] ?? "",
      ownerId = data["ownerId"] ?? "",
      profileName = data["profileName"] ?? "",
      profileImgUrl = data["profileImgUrl"] ?? "",
      caption = data["caption"] ?? "",
      type =
          EnumToString.fromString(
            PostType.values,
            data["type"] ?? PostType.caption.name,
          ) ??
          PostType.caption,
      mediaUrl = data["mediaUrl"] ?? "",
      galleryImgUrls = (data["galleryImgUrls"] is List)
          ? (data["galleryImgUrls"] as List)
              .map((item) => item?.toString().trim() ?? '')
              .where((url) => url.isNotEmpty)
              .toList()
          : <String>[],
      thumbnailUrl = data["thumbnailUrl"] ?? "",
      externalUrl = data["externalUrl"] ?? "",
      createdTime = data["createdTime"] ?? 0,
      modifiedTime = data["modifiedTime"] ?? 0,
      position = PositionParser.JSONtoPosition(data["position"]),
      location = data["location"] ?? "",
      likedProfiles = List.from(data["likedProfiles"] ?? []),
      sharedProfiles = List.from(data["sharedProfiles"] ?? []),
      savedByProfiles = List.from(data["savedByProfiles"] ?? []),
      mentionedProfiles = List.from(data["mentionedProfiles"] ?? []),
      commentIds = List.from(data["commentIds"] ?? []),
      comments = [],
      hashtags = List.from(data["hashtags"] ?? []),
      isCommentEnabled = data["isCommentEnabled"] ?? true,
      isPrivate = data["isPrivate"] ?? false,
      isDraft = data["isDraft"] ?? false,
      isHidden = data["isHidden"] ?? false,
      verificationLevel =
          EnumToString.fromString(
            VerificationLevel.values,
            data["verificationLevel"] ?? VerificationLevel.none.name,
          ) ??
          VerificationLevel.none,
      mediaOwner = data["mediaOwner"] ?? "",
      referenceId = data["referenceId"] ?? "",
      lastInteraction = data["lastInteraction"] ?? 0,
      aspectRatio = (data["aspectRatio"] as num?)?.toDouble() ?? 1.0,
      textStyleId = data["textStyleId"] ?? '',
      originalPostId = data["originalPostId"],
      originalOwnerId = data["originalOwnerId"],
      scheduledTime = data["scheduledTime"],
      isScheduled = data["isScheduled"] ?? false,
      isEdited = data["isEdited"] ?? false,
      isLive = data["isLive"] ?? false,
      slug = data["slug"] ?? "";

  Map<String, dynamic> toJSON() => {
    //'id': id, //generated by firebase
    'ownerId': ownerId,
    'profileName': profileName,
    'profileImgUrl': profileImgUrl,
    'caption': caption,
    'type': type.name,
    'mediaUrl': mediaUrl,
    if (galleryImgUrls.isNotEmpty) 'galleryImgUrls': galleryImgUrls,
    'thumbnailUrl': thumbnailUrl,
    'externalUrl': externalUrl,
    'createdTime': createdTime,
    'modifiedTime': modifiedTime,
    'position': jsonEncode(position),
    'location': location,
    'likedProfiles': likedProfiles,
    'sharedProfiles': sharedProfiles,
    'savedByProfiles': savedByProfiles,
    'mentionedProfiles': mentionedProfiles,
    'commentIds': commentIds,
    'hashtags': hashtags,
    'isCommentEnabled': isCommentEnabled,
    'isPrivate': isPrivate,
    'isDraft': isDraft,
    'isHidden': isHidden,
    'verificationLevel': verificationLevel?.name,
    'mediaOwner': mediaOwner,
    'referenceId': referenceId,
    'lastInteraction': lastInteraction,
    'aspectRatio': aspectRatio,
    'textStyleId': textStyleId,
    'originalPostId': originalPostId,
    'originalOwnerId': originalOwnerId,
    'scheduledTime': scheduledTime,
    'isScheduled': isScheduled,
    'isEdited': isEdited,
    'isLive': isLive,
    'slug': slug,
  };

  Post.createClone(Post post)
    : id = post.id,
      ownerId = post.ownerId,
      profileName = post.profileName,
      profileImgUrl = post.profileImgUrl,
      caption = post.caption,
      type = post.type,
      mediaUrl = post.mediaUrl,
      galleryImgUrls = List<String>.from(post.galleryImgUrls),
      thumbnailUrl = post.thumbnailUrl,
      externalUrl = post.externalUrl,
      createdTime = post.createdTime,
      modifiedTime = post.modifiedTime,
      position = post.position,
      location = post.location,
      likedProfiles = post.likedProfiles,
      sharedProfiles = post.sharedProfiles,
      savedByProfiles = post.savedByProfiles,
      mentionedProfiles = post.mentionedProfiles,
      commentIds = post.commentIds,
      comments = post.comments,
      hashtags = post.hashtags,
      isCommentEnabled = post.isCommentEnabled,
      isPrivate = post.isPrivate,
      isDraft = post.isDraft,
      isHidden = post.isHidden,
      verificationLevel = post.verificationLevel,
      mediaOwner = post.mediaOwner,
      referenceId = post.referenceId,
      lastInteraction = post.lastInteraction,
      aspectRatio = post.aspectRatio,
      textStyleId = post.textStyleId,
      originalPostId = post.originalPostId,
      originalOwnerId = post.originalOwnerId,
      scheduledTime = post.scheduledTime,
      isScheduled = post.isScheduled,
      isEdited = post.isEdited,
      isLive = post.isLive,
      slug = post.slug;
}
