class TgFile {
  final String id;
  final String name;
  final int size;
  final String path; // Virtual directory path, e.g., "/" or "/Documents"
  final String mimeType;
  final DateTime uploadedAt;
  final bool isChunked;
  final int totalChunks;
  final List<int> chunkMessageIds; // Telegram message IDs for chunks
  final List<String> chunkFileIds; // Telegram file IDs for chunks
  final String? fileId; // Single file ID for Telegram Bot API if not chunked
  final String? iv; // Base64 Initialization Vector (IV) if encrypted
  final List<String>? chunkIvs; // Base64 Initialization Vectors (IVs) for chunks

  TgFile({
    required this.id,
    required this.name,
    required this.size,
    required this.path,
    required this.mimeType,
    required this.uploadedAt,
    required this.isChunked,
    required this.totalChunks,
    required this.chunkMessageIds,
    required this.chunkFileIds,
    this.fileId,
    this.iv,
    this.chunkIvs,
  });

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'name': name,
      'size': size,
      'path': path,
      'mimeType': mimeType,
      'uploadedAt': uploadedAt.toIso8601String(),
      'isChunked': isChunked,
      'totalChunks': totalChunks,
      'chunkMessageIds': chunkMessageIds,
      'chunkFileIds': chunkFileIds,
      'fileId': fileId,
      'iv': iv,
      'chunkIvs': chunkIvs,
    };
  }

  factory TgFile.fromJson(Map<String, dynamic> json) {
    return TgFile(
      id: json['id'] as String,
      name: json['name'] as String,
      size: json['size'] as int,
      path: json['path'] as String? ?? '/',
      mimeType: json['mimeType'] as String? ?? 'application/octet-stream',
      uploadedAt: DateTime.parse(json['uploadedAt'] as String),
      isChunked: json['isChunked'] as bool? ?? false,
      totalChunks: json['totalChunks'] as int? ?? 1,
      chunkMessageIds: List<int>.from(json['chunkMessageIds'] ?? []),
      chunkFileIds: List<String>.from(json['chunkFileIds'] ?? []),
      fileId: json['fileId'] as String?,
      iv: json['iv'] as String?,
      chunkIvs: json['chunkIvs'] != null ? List<String>.from(json['chunkIvs']) : null,
    );
  }

  // Helper to extract extension
  String get extension => name.contains('.') ? name.split('.').last.toLowerCase() : '';

  // Helper to verify if file is an image, video, audio, pdf, or text
  bool get isImage => ['png', 'jpg', 'jpeg', 'gif', 'webp', 'bmp'].contains(extension);
  bool get isVideo => ['mp4', 'mkv', 'mov', 'avi', 'webm'].contains(extension);
  bool get isAudio => ['mp3', 'wav', 'm4a', 'aac', 'ogg', 'flac'].contains(extension);
  bool get isPdf => extension == 'pdf';
  bool get isText => [
        'txt', 'md', 'json', 'csv', 'xml', 'html', 'css', 'js', 'ts', 'dart',
        'py', 'java', 'c', 'cpp', 'h', 'hpp', 'cs', 'sh', 'bat', 'yaml', 'yml',
        'ini', 'conf', 'properties', 'gradle', 'sql', 'php', 'log', 'env',
        'toml', 'lock', 'jsonld', 'rst', 'cmd', 'bash'
      ].contains(extension) || mimeType.startsWith('text/');

  // Format file size helper
  String get formattedSize {
    if (size < 1024) return '$size B';
    if (size < 1024 * 1024) return '${(size / 1024).toStringAsFixed(1)} KB';
    if (size < 1024 * 1024 * 1024) return '${(size / (1024 * 1024)).toStringAsFixed(1)} MB';
    return '${(size / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
  }
}

class TgFolder {
  final String name;
  final String path; // Full virtual path, e.g., "/Documents"

  TgFolder({
    required this.name,
    required this.path,
  });
}
