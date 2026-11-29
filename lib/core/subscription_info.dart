/// Core-independent subscription metadata, adapted from main's
/// lib/models/profile.dart (SubscriptionInfo.formHString).
class SubscriptionInfo {
  const SubscriptionInfo({
    this.upload = 0,
    this.download = 0,
    this.total = 0,
    this.expire = 0,
  });
  final int upload, download, total, expire;
  bool get hasQuota => total > 0;
  int get used => upload + download;
  DateTime? get expireDate => expire > 0
      ? DateTime.fromMillisecondsSinceEpoch(expire * 1000).toLocal()
      : null;

  static int _count(Object? value, {int max = 9007199254740991}) {
    final n = value is num ? value : num.tryParse('$value');
    return n != null && n.isFinite && n >= 0 && n <= max ? n.truncate() : 0;
  }

  factory SubscriptionInfo.fromHeader(String? header) {
    final values = <String, Object?>{};
    for (final field in (header ?? '').split(';')) {
      final at = field.indexOf('=');
      if (at > 0) {
        values[field.substring(0, at).trim().toLowerCase()] = field
            .substring(at + 1)
            .trim();
      }
    }
    return SubscriptionInfo.fromJson(values);
  }

  factory SubscriptionInfo.fromJson(Map<String, dynamic> value) =>
      SubscriptionInfo(
        upload: _count(value['upload']),
        download: _count(value['download']),
        total: _count(value['total']),
        expire: _count(value['expire'], max: 253402300799),
      );

  Map<String, int> toJson() => {
    'upload': upload,
    'download': download,
    'total': total,
    'expire': expire,
  };
}

class SubscriptionDownload {
  const SubscriptionDownload(this.text, this.info);
  final String text;
  final SubscriptionInfo info;
}
