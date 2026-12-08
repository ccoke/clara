enum ShareStatus {
  active('生效中'),
  expired('已过期'),
  revoked('已撤销');

  const ShareStatus(this.label);
  final String label;
}

class ShareCapsule {
  const ShareCapsule({
    required this.id,
    required this.title,
    required this.timelineId,
    required this.timelineName,
    this.eventDate,
    this.mediaIds = const [],
  });

  factory ShareCapsule.fromJson(Map<String, dynamic> json) => ShareCapsule(
    id: json['id'] as String,
    title: json['title'] as String? ?? '未命名胶囊',
    timelineId: json['timelineId'] as String,
    timelineName: json['timelineName'] as String? ?? '未命名时间线',
    eventDate: DateTime.tryParse(json['eventDate'] as String? ?? ''),
    mediaIds: (json['mediaIds'] as List?)?.whereType<String>().toList(),
  );

  final String id;
  final String title;
  final String timelineId;
  final String timelineName;
  final DateTime? eventDate;
  final List<String>? mediaIds;
}

class ShareCollection {
  const ShareCollection({
    required this.id,
    required this.name,
    required this.status,
    this.url,
    this.originScope = 'unconfigured',
    this.expiresAt,
    this.sourceTimelineNames = const [],
    this.capsuleIds = const {},
    this.capsules = const [],
    this.capsuleCount = 0,
    this.mediaSelections = const {},
  });

  factory ShareCollection.fromJson(Map<String, dynamic> json) {
    final capsules = (json['capsules'] as List? ?? [])
        .whereType<Map<String, dynamic>>()
        .map(ShareCapsule.fromJson)
        .toList();
    final expiresAt = json['expiresAt'] as num?;
    return ShareCollection(
      id: json['id'] as String,
      name: json['name'] as String? ?? '未命名分享合集',
      status: switch (json['status']) {
        'expired' => ShareStatus.expired,
        'revoked' => ShareStatus.revoked,
        _ => ShareStatus.active,
      },
      url: Uri.tryParse(json['url'] as String? ?? ''),
      originScope: json['originScope'] as String? ?? 'unconfigured',
      expiresAt: expiresAt == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(expiresAt.toInt()),
      sourceTimelineNames: (json['sourceTimelines'] as List? ?? [])
          .whereType<Map<String, dynamic>>()
          .map((timeline) => timeline['name'])
          .whereType<String>()
          .toList(),
      capsuleIds: (json['capsuleIds'] as Iterable? ?? capsules.map((c) => c.id))
          .whereType<String>()
          .toSet(),
      capsules: capsules,
      capsuleCount: (json['capsuleCount'] as num?)?.toInt() ?? capsules.length,
      mediaSelections: {
        for (final entry
            in (json['mediaSelections'] as Map? ?? const {}).entries)
          if (entry.key is String && entry.value is List)
            entry.key as String: (entry.value as List)
                .whereType<String>()
                .toList(),
      },
    );
  }

  final String id;
  final String name;
  final ShareStatus status;
  final Uri? url;
  final String originScope;
  final DateTime? expiresAt;
  final List<String> sourceTimelineNames;
  final Set<String> capsuleIds;
  final List<ShareCapsule> capsules;
  final int capsuleCount;
  final Map<String, List<String>> mediaSelections;

  bool get hasLink =>
      url != null &&
      url!.host.isNotEmpty &&
      {'http', 'https'}.contains(url!.scheme);
}

class SharedCapsuleMedia {
  const SharedCapsuleMedia({
    required this.id,
    required this.name,
    required this.mediaIds,
    required this.canManage,
  });

  factory SharedCapsuleMedia.fromJson(Map<String, dynamic> json) =>
      SharedCapsuleMedia(
        id: json['id'] as String,
        name: json['name'] as String? ?? '分享合集',
        mediaIds: (json['mediaIds'] as List? ?? const [])
            .whereType<String>()
            .toSet(),
        canManage: json['canManage'] != false,
      );

  final String id;
  final String name;
  final Set<String> mediaIds;
  final bool canManage;
}
