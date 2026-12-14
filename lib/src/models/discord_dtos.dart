class DiscordChannelDto {
  const DiscordChannelDto({
    required this.id,
    required this.type,
    required this.name,
    this.guildId = '',
  });

  final String id;
  final int type;
  final String name;
  final String guildId;

  factory DiscordChannelDto.fromJson(Map<String, dynamic> json) {
    return DiscordChannelDto(
      id: json['id']?.toString() ?? '',
      type: (json['type'] as num?)?.toInt() ?? -1,
      name: json['name']?.toString() ?? '',
      guildId: json['guild_id']?.toString() ?? '',
    );
  }
}

class DiscordMessageDto {
  const DiscordMessageDto({
    required this.id,
    required this.content,
    required this.authorIsBot,
    required this.attachments,
    this.editedTimestamp,
  });

  final String id;
  final String content;
  final String? editedTimestamp;
  final bool authorIsBot;
  final List<DiscordAttachmentDto> attachments;

  factory DiscordMessageDto.fromJson(Map<String, dynamic> json) {
    final author = json['author'];
    return DiscordMessageDto(
      id: json['id']?.toString() ?? '',
      content: json['content']?.toString() ?? '',
      editedTimestamp: json['edited_timestamp']?.toString(),
      authorIsBot: author is Map && author['bot'] == true,
      attachments: ((json['attachments'] as List?) ?? const [])
          .whereType<Map>()
          .map(
            (item) => DiscordAttachmentDto.fromJson(
              item.map((key, value) => MapEntry(key.toString(), value)),
            ),
          )
          .toList(),
    );
  }
}

class DiscordAttachmentDto {
  const DiscordAttachmentDto({
    required this.id,
    required this.fileName,
    required this.url,
    required this.proxyUrl,
    required this.size,
    this.hasReportedSize = true,
  });

  final String id;
  final String fileName;
  final String url;
  final String proxyUrl;
  final int size;

  /// True when Discord explicitly reported an integer byte count.
  final bool hasReportedSize;

  factory DiscordAttachmentDto.fromJson(Map<String, dynamic> json) {
    return DiscordAttachmentDto(
      id: json['id']?.toString() ?? '',
      fileName: json['filename']?.toString() ?? '',
      url: json['url']?.toString() ?? '',
      proxyUrl: json['proxy_url']?.toString() ?? '',
      size: (json['size'] as num?)?.toInt() ?? 0,
      hasReportedSize: json['size'] is int,
    );
  }
}
